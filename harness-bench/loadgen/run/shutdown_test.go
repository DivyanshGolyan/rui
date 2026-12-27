package run

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"harnessbench/loadgen/clock"
	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
	"harnessbench/loadgen/users"
)

func shutdownDriver(t *testing.T, levels bool) *driver {
	t.Helper()
	dir := t.TempDir()
	plan := writePlan(t, dir, 3, 1, 0)
	if levels {
		writeJSON(t, filepath.Join(plan, "plan.json"), map[string]any{
			"version": 2, "profile": "fake", "agents": 3, "mode": "levels", "levels": []int{2, 3},
			"settle_ns": 0, "window_ns": 1e9, "min_calls": 0, "max_window_ns": 1e9,
			"turn_timeout_ns": 5e9, "drain_ns": 1e9, "cutoff_reply_bytes": 1, "reply_line": "test",
			"trailer": "immediate", "history_turns_parallel": 1,
		})
		var rows []map[string]any
		for i := range 3 {
			rows = append(rows, map[string]any{"agent": i, "turn": 0, "call": 0, "offset_ns": 0,
				"prompt": fmt.Sprintf("p%d", i), "first_ns": 0, "finish_ns": 0, "reply_bytes": 5, "action": nil})
		}
		if err := writeNDJSON(filepath.Join(plan, "steps.ndjson"), rows); err != nil {
			t.Fatal(err)
		}
	}
	profile := writeProfile(t, dir, map[string]any{"transport": map[string]any{"tls": false, "http2": false, "max_streams": 10}})
	d, err := newDriver(plan, profile, filepath.Join(dir, "out"), "", 2, &bytes.Buffer{}, &bytes.Buffer{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.shutdown)
	return d
}

func TestFailedRunKeepsCompletedWrites(t *testing.T) {
	for _, order := range []string{"before rejection", "after rejection", "after abort"} {
		t.Run(order, func(t *testing.T) {
			d := shutdownDriver(t, true)
			d.phase = "running"
			now := clock.Now()
			d.mach.Step(core.Start{Now: now})
			d.mach.Step(core.Opened{Now: now})
			d.mach.Step(core.Due{Agent: 0, Now: now})
			d.mach.Step(core.Accepted{Agent: 0, Now: now})
			d.mach.Step(core.Due{Agent: 1, Now: now})
			d.lv.level = 0
			d.lv.window = startSampler(2)

			body := strings.NewReader(`{"input":[{"role":"user","content":"p0"}]}`)
			r := httptest.NewRequest(http.MethodPost, d.url, body)
			w := &flakyFlusher{header: make(http.Header)}
			served := make(chan struct{})
			go func() { d.serveCall(w, r); close(served) }()
			d.handle(<-d.events)
			<-served
			reply := (<-d.events).(replyDone)
			trailer := (<-d.events).(trailerDone)
			d.handle(core.Tick{Now: now + 2e9})
			window := (<-d.events).(windowEvent)
			if reply.t.SentNs == 0 || trailer.t.DoneOutcome != "flushed" || window.err != nil {
				t.Fatalf("producer results %+v %+v %v", reply, trailer, window.err)
			}
			failure := core.Rejected{Agent: 1, Reason: "declined"}
			phase := "submit"
			switch order {
			case "after rejection":
				d.post(failure)
			case "after abort":
				phase = "runner"
				d.post(ctlMsg{Type: "abort", Reason: "declined"})
				d.post(ctlMsg{Type: "next"})
			}
			d.post(reply)
			d.post(trailer)
			d.post(window)
			if order == "before rejection" {
				d.post(failure)
			}
			if code := d.loop(); code != 1 {
				t.Fatalf("exit %d, control %s", code, d.stdout)
			}
			calls := readRows[callOut](t, filepath.Join(d.out, "calls.ndjson"))
			if len(calls) != 1 || calls[0].SentNs != reply.t.SentNs || calls[0].DoneOutcome != "flushed" || calls[0].DoneFlushedNs != trailer.t.DoneFlushedNs {
				t.Errorf("saved calls %+v, want send %d and trailer %d", calls, reply.t.SentNs, trailer.t.DoneFlushedNs)
			}
			run := readRun(t, d.out)
			if run.Failure == nil || run.Failure.Phase != phase || !strings.Contains(run.Failure.Reason, "declined") || len(run.Levels) != 1 || run.Levels[0].Rows != "levels/0-0.ndjson" {
				t.Errorf("failure %+v and levels %+v", run.Failure, run.Levels)
			}
			control := fmt.Sprint(d.stdout)
			if strings.Count(control, `"type":"failed"`) != 1 || strings.Contains(control, `"type":"level"`) || strings.Contains(control, `"type":"measured"`) != (order == "before rejection") {
				t.Errorf("unexpected control output %s", control)
			}
		})
	}
}

func checkTrailerDrain(t *testing.T, d *driver, phase string) (runOut, callOut) {
	t.Helper()
	code := d.loop()
	run := readRun(t, d.out)
	drained := strings.Contains(fmt.Sprint(d.stdout), `"type":"drained"`)
	if phase == "" {
		if code != 0 || run.Status != "ok" || !drained {
			t.Errorf("exit %d, control %s", code, d.stdout)
		}
	} else if code != 1 || run.Failure == nil || run.Failure.Phase != phase || drained {
		t.Errorf("exit %d, want %s failure, control %s", code, phase, d.stdout)
	}
	calls := readRows[callOut](t, filepath.Join(d.out, "calls.ndjson"))
	if len(calls) != 1 {
		t.Fatalf("calls %+v, want one", calls)
	}
	return run, calls[0]
}

type pacingContext struct {
	context.Context
	waiting chan struct{}
}

func (c pacingContext) Done() <-chan struct{} {
	select {
	case c.waiting <- struct{}{}:
	default:
	}
	return c.Context.Done()
}

func TestStopDuringHistoryTrailer(t *testing.T) {
	for _, tc := range []struct {
		name, phase, outcome string
		pace                 bool
		shortenErr           error
		stall, failFlush     bool
	}{
		{name: "paced history", pace: true, outcome: "skipped"},
		{name: "shortening succeeds", outcome: "flushed"},
		{name: "shortening refused", shortenErr: errors.New("shortening refused"), phase: "serve", outcome: "flushed"},
		{name: "stalled flush", stall: true, failFlush: true, phase: "drain", outcome: "failed"},
		{name: "flushed during shutdown", stall: true, phase: "drain", outcome: "flushed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := shutdownDriver(t, true)
			d.phase = "running"
			d.sampler = startSampler(2)
			d.plan.Header.TurnTimeoutNs = int64(10 * time.Minute)
			history := core.Step{Prompt: "past", History: true, HasFinish: true, ReplyBytes: 3}
			stream := d.codec.Stream(codec.Reply{ResponseID: "r1", Text: "abc"})
			waiting := make(chan struct{}, 1)
			ctx := t.Context()
			recv := clock.Now()
			if tc.pace {
				history.HasFinish, history.EventsPerS = false, 0.01
				recv -= int64(stream.End()) * 100e9
				ctx = pacingContext{ctx, waiting}
			}
			d.plan.Agents[0] = []core.Step{history, {Turn: 1, Prompt: "next", HasFinish: true}}
			d.mach = core.NewMachine(d.plan, d.prof)
			d.mach.Step(core.Start{Now: recv})
			d.mach.Step(core.Opened{Now: recv})
			d.mach.Step(core.Accepted{Now: recv})
			answer := make(chan core.Reply, 1)
			d.handle(requestEvent{parts: []core.Part{{Text: history.Prompt}}, now: recv, answer: answer})
			rep := <-answer

			var shortened time.Time
			release := make(chan struct{})
			w := &flakyFlusher{}
			w.setDeadline = func(at time.Time) error {
				if at.IsZero() || w.deadline.IsZero() {
					return nil
				}
				shortened = at
				if !tc.stall {
					close(release)
				}
				return tc.shortenErr
			}
			w.failFlush = func(p []byte, _ int) bool {
				if !bytes.Contains(p, []byte("[DONE]")) {
					return false
				}
				waiting <- struct{}{}
				select {
				case <-release:
				case <-d.stop:
				}
				return tc.failFlush
			}
			result := timing{ReceivedNs: recv}
			go func() {
				d.stream(ctx, w, rep.ResponseID, stream, recv, rep.Step, &result, 0)
				d.post(ctlMsg{Type: "seal"})
			}()
			sent := (<-d.events).(replyDone)
			d.handle(sent)
			<-waiting
			d.mach.Step(core.Settled{Now: clock.Now()})
			d.handle(core.Tick{Now: clock.Now() + 2e9})
			d.handle(<-d.events)
			d.post(ctlMsg{Type: "stop"})
			if tc.stall {
				d.post(core.Tick{Now: clock.Now() + 10e9})
				d.post(ctlMsg{Type: "abort", Reason: "missed deadline"})
			}
			go d.tick()
			run, c := checkTrailerDrain(t, d, tc.phase)
			if tc.shortenErr != nil && (run.Failure == nil || !strings.Contains(run.Failure.Reason, tc.shortenErr.Error())) {
				t.Errorf("missing shortening error in %+v", run.Failure)
			}
			if tc.pace {
				if bytes.Contains(w.body.Bytes(), []byte("[DONE]")) || result.DoneDueNs <= run.EndNs+d.plan.Header.DrainNs {
					t.Errorf("sent or in-budget trailer %+v", result)
				}
			} else if !shortened.Equal(clock.At(run.EndNs + d.plan.Header.DrainNs)) {
				t.Errorf("shortened to %v, stop %d", shortened, run.EndNs)
			}
			if !c.History || sent.t.SentNs == 0 || c.SentNs != sent.t.SentNs || c.DoneOutcome != tc.outcome ||
				c.DoneFlushedNs != result.DoneFlushedNs || (c.DoneFlushedNs != 0) != (tc.outcome == "flushed") {
				t.Errorf("saved call %+v, send %d, trailer %+v", c, sent.t.SentNs, result)
			}
		})
	}
}

func TestTrailerRequestBoundsDrain(t *testing.T) {
	for _, tc := range []struct {
		name, block string
		after       int64
	}{
		{"blocked past request", "flush", 1},
		{"reset past request", "reset", 1},
		{"flushed at request deadline", "", 0},
		{"flushed after request deadline", "", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := shutdownDriver(t, false)
			d.plan.Header.Agents = 1
			d.plan.Agents = [][]core.Step{{{Prompt: "p", HasFinish: true, ReplyBytes: 3}}}
			d.mach = core.NewMachine(d.plan, d.prof)
			d.sampler = startSampler(2)
			d.phase = "running"
			now := clock.Now()
			d.mach.Step(core.Start{Now: now})
			d.mach.Step(core.Due{Now: now})
			d.mach.Step(core.Accepted{Now: now})
			blocked := make(chan struct{})
			w := &flakyFlusher{header: http.Header{}}
			w.failFlush = func(p []byte, _ int) bool {
				if tc.block != "flush" || !bytes.Contains(p, []byte("[DONE]")) {
					return false
				}
				close(blocked)
				<-d.stop
				return true
			}
			w.setDeadline = func(at time.Time) error {
				if tc.block == "reset" && at.IsZero() {
					close(blocked)
					<-d.stop
				}
				return nil
			}
			body := strings.NewReader(`{"input":[{"role":"user","content":"p"}]}`)
			go d.serveCall(w, httptest.NewRequest(http.MethodPost, d.url, body))
			d.handle(<-d.events)
			sent := (<-d.events).(replyDone)
			d.handle(sent)
			at := sent.t.ReceivedNs + d.plan.Header.TurnTimeoutNs + tc.after
			if tc.block != "" {
				<-blocked
				d.post(core.Tick{Now: at})
				d.post(ctlMsg{Type: "abort", Reason: "missed request deadline"})
			} else {
				trailer := (<-d.events).(trailerDone)
				trailer.t.DoneFlushedNs = at
				d.post(trailer)
				d.post(ctlMsg{Type: "seal"})
			}
			phase := ""
			if tc.after > 0 {
				phase = "drain"
			}
			_, c := checkTrailerDrain(t, d, phase)
			if sent.t.SentNs == 0 || c.SentNs != sent.t.SentNs {
				t.Fatalf("call %+v, want send %d", c, sent.t.SentNs)
			}
			if tc.block == "flush" {
				if c.DoneOutcome != "failed" || c.DoneFlushedNs != 0 {
					t.Errorf("failed trailer %+v", c)
				}
			} else if c.DoneOutcome != "flushed" || c.DoneFlushedNs < c.SentNs || tc.block == "" && c.DoneFlushedNs != at {
				t.Errorf("flushed trailer %+v", c)
			}
		})
	}
}

func TestTrailerResetFailurePreservesBothFlushes(t *testing.T) {
	d := shutdownDriver(t, true)
	d.phase = "running"
	now := clock.Now()
	d.mach.Step(core.Start{Now: now})
	d.mach.Step(core.Opened{Now: now})
	d.mach.Step(core.Due{Now: now})
	body := strings.NewReader(`{"input":[{"role":"user","content":"p0"}]}`)
	w := &flakyFlusher{header: make(http.Header), setDeadline: func(at time.Time) error {
		if at.IsZero() {
			return errors.New("reset rejected")
		}
		return nil
	}}
	go d.serveCall(w, httptest.NewRequest(http.MethodPost, d.url, body))
	d.handle(<-d.events)
	reply := (<-d.events).(replyDone)
	trailer := (<-d.events).(trailerDone)
	d.post(reply)
	d.post(trailer)
	d.post(ctlMsg{Type: "abort", Reason: "missing reset error"})
	if code := d.loop(); code != 1 {
		t.Fatalf("exit %d, control %s", code, d.stdout)
	}
	run := readRun(t, d.out)
	var msg failedOut
	if err := json.Unmarshal(d.stdout.(*bytes.Buffer).Bytes(), &msg); err != nil || msg.Type != "failed" || msg.ResponseID != reply.id {
		t.Errorf("control %s, error %v", d.stdout, err)
	}
	if f := run.Failure; f == nil || f.Phase != "serve" || !strings.Contains(f.Reason, "reset rejected") {
		t.Errorf("failure %+v, control %s", f, d.stdout)
	}
	calls := readRows[callOut](t, filepath.Join(d.out, "calls.ndjson"))
	if len(calls) != 1 || reply.t.SentNs == 0 || calls[0].SentNs != reply.t.SentNs ||
		calls[0].DoneOutcome != "flushed" || calls[0].DoneFlushedNs < reply.t.SentNs || calls[0].DoneFlushedNs != trailer.t.DoneFlushedNs {
		t.Errorf("calls %+v after reply %+v and trailer %+v", calls, reply, trailer)
	}
}

type openingClient struct {
	users.Client
	open   func() error
	closed int
}

func (c *openingClient) Open(int, int) error { return c.open() }

func (c *openingClient) Close() error {
	c.closed++
	return errors.New("close failed")
}

func TestAttachmentClosesAcquiredClientOnce(t *testing.T) {
	for _, tc := range []struct {
		when     string
		capacity int
	}{
		{"queued", 2}, {"queued", 8}, {"dialing", 0}, {"dialing", 8},
		{"opening", 0}, {"opening", 8}, {"opening with error", 0}, {"open failed", 8},
	} {
		when := tc.when
		t.Run(fmt.Sprintf("%s/cap=%d", when, tc.capacity), func(t *testing.T) {
			d := shutdownDriver(t, false)
			d.events = make(chan any, tc.capacity)
			abort := ctlMsg{Type: "abort", Reason: "cancelled"}
			c := &openingClient{open: func() error {
				if strings.HasPrefix(when, "opening") {
					d.post(abort)
					<-d.stop
				}
				if when == "opening with error" || when == "open failed" {
					return errors.New("open failed")
				}
				return nil
			}}
			dial := func() (users.Client, error) {
				if when == "dialing" {
					d.post(abort)
					<-d.stop
				}
				return c, nil
			}
			d.attach(dial)
			if when == "queued" {
				acquired := <-d.events
				d.post(abort)
				d.post(acquired)
			}
			code := d.loop()
			phase, reason := "runner", "cancelled"
			if when == "open failed" {
				phase, reason = "attach", "open failed"
			}
			var msg failedOut
			if err := json.Unmarshal([]byte(fmt.Sprint(d.stdout)), &msg); err != nil || code != 1 || msg.Type != "failed" || msg.Phase != phase || msg.Reason != reason {
				t.Errorf("exit %d, control %s", code, d.stdout)
			}
			stderr := fmt.Sprint(d.stderr)
			if c.closed != 1 || strings.Count(stderr, "close failed") != 1 || when == "opening with error" && !strings.Contains(stderr, "open failed") {
				t.Errorf("closed %d, stderr %q", c.closed, stderr)
			}
		})
	}
}

func TestAbortInterruptsRuiOpen(t *testing.T) {
	dir := t.TempDir()
	socket := filepath.Join(dir, "host.sock")
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	profile := writeProfile(t, dir, map[string]any{"users": "rui"})
	s := startSession(t, "--plan", writePlan(t, dir, 1, 1, 0), "--harness", profile, "--out", filepath.Join(dir, "out"), "--cpus", "2")
	s.expect("listening")
	s.send(map[string]any{"type": "attach", "users": users.RuiConfig{Socket: socket, WireVersion: "7"}})
	conn, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	req, err := http.ReadRequest(bufio.NewReader(conn))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(io.Discard, req.Body); err != nil || req.URL.Path != "/v1/configure" {
		t.Fatalf("unexpected request %s, error %v", req.URL.Path, err)
	}
	s.send(map[string]any{"type": "abort", "reason": "cancelled"})
	failure := s.expect("failed")
	if code := s.end(); code != 1 || failure["reason"] != "cancelled" || !strings.Contains(s.stderr.String(), "configure agent 0") {
		t.Fatalf("exit %d, control %v, stderr %s", code, failure, s.stderr)
	}
	if _, err := conn.Read(make([]byte, 1)); err != io.EOF {
		t.Errorf("Host connection error %v, want EOF", err)
	}
}

type closingClient struct {
	users.Client
	done []func(users.Outcome)
}

func (c *closingClient) Submit(_, _ int, _ string, done func(users.Outcome)) {
	c.done = append(c.done, done)
}

func (c *closingClient) Close() error {
	for i, done := range c.done {
		done(users.Outcome{Agent: i, ReadyNs: 10, SubmittedNs: 20, AcceptedNs: 30})
	}
	return errors.New("close failed")
}

func TestAbortCollectsCallbacksWhileClosing(t *testing.T) {
	d := shutdownDriver(t, true)
	d.events = make(chan any, 3)
	d.client = &closingClient{}
	d.apply([]core.Effect{core.Submit{Agent: 0}, core.Submit{Agent: 1}}, nil)
	d.post(ctlMsg{Type: "abort", Reason: "cancelled"})
	d.post(settledEvent{s: users.Settlement{Agent: 0, At: 40}})
	d.post(settledEvent{s: users.Settlement{Agent: 1, At: 41, Err: "turn lost"}})
	code := d.loop()
	failure := readRun(t, d.out).Failure
	if code != 1 || failure == nil || failure.Reason != "cancelled" {
		t.Fatalf("exit %d, control %s", code, d.stdout)
	}
	rows := readRows[userOut](t, filepath.Join(d.out, "users.ndjson"))
	if len(rows) != 2 || rows[0].SettledNs != 40 || rows[1].SettledNs != 0 {
		t.Errorf("settlements %+v", rows)
	}
	for _, row := range rows {
		if row.ReadyNs != 10 || row.SubmittedNs != 20 || row.AcceptedNs != 30 {
			t.Errorf("submission %+v", row)
		}
	}
	for _, want := range []string{"turn lost", "close failed"} {
		if strings.Count(fmt.Sprint(d.stderr), want) != 1 {
			t.Errorf("stderr %q, want one %q", d.stderr, want)
		}
	}
}

func TestAbortWaitsForLastFlush(t *testing.T) {
	for _, tc := range []struct {
		name             string
		cause            error
		flushError, lost bool
		trailer          string
	}{
		{"success", nil, false, false, "skipped"},
		{"flush error", nil, true, true, "skipped"},
		{"client cancelled", context.Canceled, true, false, "cancelled"},
		{"server forced closed", http.ErrServerClosed, true, true, "skipped"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := shutdownDriver(t, true)
			d.events = make(chan any, 1)
			now := clock.Now()
			d.mach.Step(core.Start{Now: now})
			d.mach.Step(core.Opened{Now: now})
			d.mach.Step(core.Due{Agent: 0, Now: now})
			ctx, cancel := context.WithCancelCause(context.Background())
			defer cancel(nil)
			r := httptest.NewRequestWithContext(ctx, http.MethodPost, d.url, strings.NewReader(`{"input":[{"role":"user","content":"p0"}]}`))
			w := &flakyFlusher{header: make(http.Header), failFlush: func(_ []byte, _ int) bool {
				d.post(ctlMsg{Type: "abort", Reason: "cancelled"})
				<-d.stop
				if tc.cause != nil {
					cancel(tc.cause)
				}
				return tc.flushError
			}}
			served := make(chan struct{})
			go func() { d.serveCall(w, r); close(served) }()
			code := d.loop()
			<-served
			calls := readRows[callOut](t, filepath.Join(d.out, "calls.ndjson"))
			if code != 1 || len(calls) != 1 || (calls[0].SentNs == 0) != tc.lost || calls[0].DoneOutcome != tc.trailer || calls[0].DoneFlushedNs != 0 {
				t.Errorf("exit %d, calls %+v", code, calls)
			}
			if tc.lost != strings.Contains(fmt.Sprint(d.stderr), errFlush.Error()) {
				t.Errorf("lost=%t, flush diagnostic %q", tc.lost, d.stderr)
			}
		})
	}
}

func TestRejectedLineTiming(t *testing.T) {
	for _, abortFirst := range []bool{false, true} {
		t.Run(fmt.Sprintf("abortFirst=%t", abortFirst), func(t *testing.T) {
			d := shutdownDriver(t, false)
			host := startFakeHost(t, t.TempDir(), d.url, "", "reject")
			client, err := users.DialLine(host.sock, nil)
			if err != nil {
				t.Fatal(err)
			}
			d.client = client
			if err := client.Open(0, 2); err != nil {
				t.Fatal(err)
			}
			now := clock.Now()
			d.mach.Step(core.Start{Now: now})
			d.handle(core.Due{Agent: 1, Now: now})
			if abortFirst {
				answer := <-d.events
				d.post(ctlMsg{Type: "abort", Reason: "cancelled"})
				d.post(answer)
			}
			if code := d.loop(); code != 1 || !strings.Contains(fmt.Sprint(d.stdout, d.stderr), "busy") {
				t.Fatalf("exit %d, control %s, stderr %s", code, d.stdout, d.stderr)
			}
			rows := readRows[userOut](t, filepath.Join(d.out, "users.ndjson"))
			if len(rows) != 1 || rows[0].Agent != 1 || rows[0].ReadyNs == 0 || rows[0].SubmittedNs < rows[0].ReadyNs || rows[0].AcceptedNs != 0 {
				t.Errorf("rejected submission %+v", rows)
			}
		})
	}
}

func readAcrossSeal(t *testing.T, d *driver, body string, sealFirst bool) *httptest.ResponseRecorder {
	t.Helper()
	d.phase = "drained"
	d.sampler = startSampler(2)
	d.sampler.finish()
	reader, writer := io.Pipe()
	r := httptest.NewRequest(http.MethodPost, d.url, reader)
	w := httptest.NewRecorder()
	served := make(chan struct{})
	go func() { d.serveCall(w, r); close(served) }()
	if _, err := io.WriteString(writer, body[:1]); err != nil {
		t.Fatal(err)
	}
	if sealFirst {
		d.control(ctlMsg{Type: "seal"})
	}
	if _, err := io.WriteString(writer, body[1:]); err != nil {
		t.Fatal(err)
	}
	writer.Close()
	<-served
	if !sealFirst {
		d.post(ctlMsg{Type: "seal"})
	}
	return w
}

func TestSealCountsAdmittedAuxiliaryCalls(t *testing.T) {
	const body = `{"model":"small"}`
	for _, sealFirst := range []bool{false, true} {
		for _, count := range []int{3, 4} {
			t.Run(fmt.Sprintf("sealFirst=%t/calls=%d", sealFirst, count), func(t *testing.T) {
				d := shutdownDriver(t, false)
				d.prof.Aux = []core.Aux{{
					Name: "title", Match: core.AuxMatch{Path: "/responses", Model: "small"},
					MaxPerAgent: 1, ReplyText: "Test title",
				}}
				for range count - 1 {
					d.serveCall(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, d.url, strings.NewReader(body)))
				}
				w := readAcrossSeal(t, d, body, sealFirst)
				code := d.loop()
				run := readRun(t, d.out)
				rows := readRows[auxRow](t, filepath.Join(d.out, "aux.ndjson"))
				if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "Test title") {
					t.Errorf("response %d %q", w.Code, w.Body.String())
				}
				if run.Calls != 0 || run.AuxCalls != count || len(rows) != count || rows[count-1].RequestBytes != len(body) {
					t.Errorf("calls %d, aux %d, rows %+v", run.Calls, run.AuxCalls, rows)
				}
				if count > 3 {
					if code != 1 || run.Failure == nil || !strings.Contains(run.Failure.Reason, `aux "title" called more than 3 times`) {
						t.Errorf("expected quota failure, exit %d, control %s", code, d.stdout)
					}
				} else if code != 0 || run.Status != "ok" {
					t.Errorf("exit %d, control %s", code, d.stdout)
				}
			})
		}
	}
}

func TestSealKeepsAdmittedRequestFailures(t *testing.T) {
	for _, body := range []string{`{!`, `{"input":[{"role":"user","content":"unknown"}]}`} {
		d := shutdownDriver(t, false)
		readAcrossSeal(t, d, body, true)
		code := d.loop()
		run := readRun(t, d.out)
		if code != 1 || run.Failure == nil || run.Failure.Phase != "request" || run.Calls != 0 || !strings.Contains(run.Failure.Reason, "body sha256=") {
			t.Errorf("body %q, exit %d, control %s", body, code, d.stdout)
		}
	}
}

func TestSealRefusesNewRequests(t *testing.T) {
	d := shutdownDriver(t, false)
	d.phase = "drained"
	d.sampler = startSampler(2)
	d.sampler.finish()
	d.control(ctlMsg{Type: "seal"})
	w := httptest.NewRecorder()
	d.serveCall(w, httptest.NewRequest(http.MethodPost, d.url, strings.NewReader(`{!`)))
	if code := d.loop(); code != 0 || w.Code != http.StatusServiceUnavailable {
		t.Errorf("exit %d, response %d, control %s", code, w.Code, d.stdout)
	}
}
