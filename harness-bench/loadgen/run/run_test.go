package run

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"harnessbench/loadgen/core"
	"harnessbench/loadgen/users"
)

const testSleep = 10 * time.Millisecond

func TestDueAt(t *testing.T) {
	cases := []struct {
		name      string
		step      core.Step
		n         int
		immediate bool
		want      []int64
	}{
		{"finish", core.Step{FirstNs: 10, FinishNs: 30, HasFinish: true}, 3, false, []int64{110, 120, 130}},
		{"single event", core.Step{FirstNs: 10, FinishNs: 30, HasFinish: true}, 1, false, []int64{130}},
		{"events per second", core.Step{FirstNs: 10, EventsPerS: 1000}, 3, false, []int64{110, 1000110, 2000110}},
		{"first only", core.Step{FirstNs: 10}, 2, false, []int64{110, 110}},
		{"immediate trailer", core.Step{FirstNs: 10, FinishNs: 30, HasFinish: true}, 4, true, []int64{110, 120, 130, 130}},
		{"immediate cutoff", core.Step{HasFinish: true}, 4, true, []int64{100, 100, 100, 100}},
		{"immediate without finish", core.Step{FirstNs: 10, EventsPerS: 1000}, 3, true, []int64{110, 1000110, 2000110}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := make([]int64, tc.n)
			for k := range got {
				at, of := k, tc.n-1
				if tc.immediate {
					at, of = min(k, tc.n-2), tc.n-2
				}
				got[k] = dueAt(100, tc.step, k, at, of)
			}
			if !slices.Equal(got, tc.want) {
				t.Fatalf("dueAt = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestRunFixedPlan(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 3, 2, testSleep)
	prof := writeProfile(t, dir)
	out := filepath.Join(dir, "out")
	s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
	host := handshake(t, s, dir, "", 3)
	s.expect("drained")
	s.send(map[string]any{"type": "seal"})
	fin := s.expect("finished")
	if fin["status"] != "ok" || fin["calls"] != float64(12) {
		t.Fatalf("finished = %v", fin)
	}
	if code := s.end(); code != 0 {
		t.Fatalf("exit %d; stderr: %s", code, s.stderr.String())
	}
	host.mu.Lock()
	for _, e := range host.errs {
		t.Errorf("fake harness: %s", e)
	}
	host.mu.Unlock()

	calls := readRows[callOut](t, filepath.Join(out, "calls.ndjson"))
	users := readRows[userOut](t, filepath.Join(out, "users.ndjson"))
	if len(calls) != 12 || len(users) != 6 {
		t.Fatalf("got %d call rows and %d user rows, want 12 and 6", len(calls), len(users))
	}
	for _, c := range calls {
		if c.DoneOutcome != "flushed" || c.DoneFlushedNs < c.SentNs || c.DoneFlushedNs < c.DoneDueNs || c.DueNs >= c.DoneDueNs {
			t.Errorf("wrong terminal events %+v", c)
		}
		if c.SentNs < c.DueNs {
			t.Errorf("agent %d turn %d call %d: sent_ns %d before due_ns %d", c.Agent, c.Turn, c.Call, c.SentNs, c.DueNs)
		}
		switch {
		case c.Kind != nil && (c.Call != 0 || c.Proof != "verified" || c.ArgsNs == nil):
			t.Errorf("tool row %+v", c)
		case c.Kind == nil && (c.Call != 1 || c.Proof != "none" || c.ArgsNs != nil):
			t.Errorf("answer row %+v", c)
		}
	}
	for _, u := range users {
		if u.ReadyNs == 0 || u.SubmittedNs < u.ReadyNs || u.AcceptedNs < u.SubmittedNs {
			t.Errorf("user row %+v", u)
		}
	}
	r := readRun(t, out)
	if r.Status != "ok" || r.Calls != 12 || r.PlanDigest == "" || r.HarnessDigest == "" {
		t.Errorf("run.json = %+v", r)
	}
	if r.Health == nil || (r.Health.Verdict != "valid" && r.Health.Verdict != "invalid") {
		t.Errorf("run.json health = %+v", r.Health)
	}
}

type failingClose struct{ users.Client }

func (failingClose) Close() error { return os.ErrDeadlineExceeded }

func TestRunRequiresUsersCloseBeforeSuccess(t *testing.T) {
	for _, command := range []string{"seal", "abort"} {
		t.Run(command, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			dir := t.TempDir()
			d, err := newDriver(writePlan(t, dir, 1, 1, testSleep), writeProfile(t, dir), filepath.Join(dir, "out"), "", 2, &stdout, &stderr)
			if err != nil {
				t.Fatal(err)
			}
			defer d.shutdown()
			d.client = failingClose{}
			d.sampler = startSampler(2)
			d.sampler.finish()
			d.phase = "drained"
			d.post(ctlMsg{Type: command, Reason: "cancelled"})
			code := d.loop()
			phase, reason := "close", os.ErrDeadlineExceeded.Error()
			if command == "abort" {
				phase, reason = "runner", "cancelled"
				want := "close users: " + os.ErrDeadlineExceeded.Error()
				if !strings.Contains(stderr.String(), want) {
					t.Errorf("stderr = %q, want close diagnostic containing %q", stderr.String(), want)
				}
			}
			var msg failedOut
			if err := json.Unmarshal(stdout.Bytes(), &msg); err != nil || code != 1 || msg.Type != "failed" || msg.Phase != phase || !strings.Contains(msg.Reason, reason) {
				t.Errorf("exit %d, control %s, stderr %s", code, stdout.String(), stderr.String())
			}
			r := readRun(t, d.out)
			if r.Status != "failed" || r.Failure == nil || r.Failure.Phase != phase || r.Failure.Reason != msg.Reason {
				t.Errorf("run.json status %s, failure %+v", r.Status, r.Failure)
			}
		})
	}
}

func TestRunFailures(t *testing.T) {
	cases := []struct {
		name, fault, reason string
		toolSleep           time.Duration
	}{
		{"wrong-id", "wrong-id", "tool result missing", testSleep},
		{"early", "early", "tool result too early", time.Minute},
		{"reject", "reject", "submit rejected", testSleep},
		{"background", "background", "background receipt instead of final output: POST /responses", testSleep},
		{"empty-result", "empty-result", `tool result failed proof: shell call wanted "Bash succeeded. Exit code: 0." and got 0 bytes ""`, testSleep},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			planDir := writePlan(t, dir, 3, 1, tc.toolSleep)
			prof := writeProfile(t, dir)
			out := filepath.Join(dir, "out")
			s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
			handshake(t, s, dir, tc.fault, 3)
			f := s.expect("failed")
			if !strings.Contains(fmt.Sprint(f["reason"]), tc.reason) {
				t.Fatalf("failed = %v, want reason containing %q", f, tc.reason)
			}
			if tc.fault == "background" {
				reason := fmt.Sprint(f["reason"])
				if strings.Contains(reason, "SECRET") || !strings.Contains(reason, "background final") || !strings.Contains(reason, "ResultDue") {
					t.Fatalf("wrong background diagnostic %q", reason)
				}
			}
			if code := s.end(); code != 1 {
				t.Fatalf("exit %d, want 1; stderr: %s", code, s.stderr.String())
			}
			r := readRun(t, out)
			if r.Status != "failed" || r.Failure == nil {
				t.Errorf("run.json = %+v", r)
			} else if tc.fault == "empty-result" && r.Failure.Reason != tc.reason {
				t.Errorf("run.json reason = %q, want %q", r.Failure.Reason, tc.reason)
			}
			if r.Health == nil || (r.Health.Verdict != "valid" && r.Health.Verdict != "invalid") {
				t.Errorf("run.json health = %+v", r.Health)
			}
		})
	}
}

func TestRejectedRepliesLeaveOnlyIssuedCalls(t *testing.T) {
	first := core.Reply{ResponseID: "first"}
	second := core.Reply{ResponseID: "second"}
	for _, tc := range []struct {
		name      string
		request   *requestEvent
		replies   []core.Effect
		wantCalls int
	}{
		{"no request", nil, []core.Effect{first}, 0},
		{"no answer channel", &requestEvent{now: 25e6}, []core.Effect{first}, 0},
		{"second reply", &requestEvent{now: 25e6, answer: make(chan core.Reply, 2)}, []core.Effect{first, second}, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := shutdownDriver(t, true)
			var answer <-chan core.Reply
			if tc.request != nil {
				answer = tc.request.answer
			}
			d.apply(tc.replies, tc.request)
			if len(answer) != tc.wantCalls {
				t.Fatalf("got %d answers, want %d", len(answer), tc.wantCalls)
			}
			if tc.wantCalls == 1 {
				id := (<-answer).ResponseID
				if id != first.ResponseID {
					t.Fatalf("answered %q, want %q", id, first.ResponseID)
				}
				tm := timing{ReceivedNs: 25e6, SentNs: 30e6}
				d.handle(replyDone{id: id, t: tm, ev: core.Sent{ResponseID: id, Now: tm.SentNs}})
				tm.DoneOutcome, tm.DoneFlushedNs = "flushed", 31e6
				d.handle(trailerDone{id: id, t: tm})
			}
			code := d.loop()
			run := readRun(t, d.out)
			if code != 1 || run.Failure == nil || run.Failure.Phase != "internal" || run.Failure.Reason != "reply with no request" {
				t.Errorf("exit %d, failure %+v", code, run.Failure)
			}
			calls := readRows[callOut](t, filepath.Join(d.out, "calls.ndjson"))
			if run.Calls != tc.wantCalls || len(calls) != tc.wantCalls {
				t.Fatalf("run.json calls = %d, saved %+v, want %d", run.Calls, calls, tc.wantCalls)
			}
			if len(calls) == 1 && (calls[0].ResponseID != first.ResponseID || calls[0].SentNs != 30e6 ||
				calls[0].DoneOutcome != "flushed" || calls[0].DoneFlushedNs != 31e6) {
				t.Errorf("first reply lost its completion: %+v", calls[0])
			}
		})
	}
}

func TestNeighboursKeepsLatestToolResult(t *testing.T) {
	plan := &core.Plan{Agents: [][]core.Step{{{Prompt: "go"}}}}
	shell := "shell"
	d := driver{plan: plan, mach: core.NewMachine(plan, nil), byID: map[string]*callRow{
		"r1": {ResponseID: "r1", Kind: &shell},
		"r2": {ResponseID: "r2", Kind: &shell, Call: 1},
		"r3": {ResponseID: "r3", Call: 2},
		"r4": {ResponseID: "r4", Cutoff: true},
	}}
	var parts []core.Part
	for _, id := range []string{"r1", "r2", "r3", "r4", "unknown"} {
		parts = append(parts, core.Part{Result: &core.Result{CallID: id + "-call"}})
	}
	if got := d.neighbours(parts); !strings.Contains(got, "result r2 agent 0 turn 0 call 1") {
		t.Errorf("lost the latest tool result: %q", got)
	}
	if got := d.neighbours(parts[2:]); got != "" {
		t.Errorf("reported a non-tool result: %q", got)
	}
}

func TestUnknownRequestAfterTurn(t *testing.T) {
	const route = "/v1/res%70onses?beta=true&opt=x%26y&opt=z"
	dir := t.TempDir()
	out := filepath.Join(dir, "out")
	prof := writeProfile(t, dir, map[string]any{"route": route})
	s := startSession(t, "--plan", writePlan(t, dir, 1, 1, testSleep), "--harness", prof, "--out", out, "--cpus", "2")
	host := handshake(t, s, dir, "", 1)
	if !strings.HasSuffix(host.url, route) {
		t.Fatalf("advertised URL %q lost route %q", host.url, route)
	}
	s.expect("drained")
	late := fakeHost{url: host.url + "&key=SECRET", client: host.client}
	_, _ = late.call([]any{
		map[string]any{"role": "user", "content": "agent 0 turn 0"},
		map[string]any{"type": "function_call_output", "call_id": "r1-call", "output": "SECRET"},
		map[string]any{"role": "user", "content": "[Rui: background Action 1 reached its final Resolution. The result follows.]\n"},
	})
	f := s.expect("failed")
	s.end()
	reason := fmt.Sprint(f["reason"])
	for _, want := range []string{"unknown request", "POST /v1/responses tools ", "body sha256=",
		"prompt agent 0 turn 0", "result r1 agent 0 turn 0 call 0", "now turn 0 Done", "background final"} {
		if !strings.Contains(reason, want) {
			t.Errorf("reason %q lacks %q", reason, want)
		}
	}
	if strings.Contains(reason, "SECRET") || readRun(t, out).Failure.Reason != reason {
		t.Errorf("unsafe or inconsistent diagnostic %q", reason)
	}
}

func TestRunFailureBeforeStartHasNoHealth(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 1, 1, testSleep)
	out := filepath.Join(dir, "out")
	s := startSession(t, "--plan", planDir, "--harness", writeProfile(t, dir), "--out", out, "--cpus", "2")
	s.expect("listening")
	s.send(map[string]any{"type": "abort"})
	s.expect("failed")
	if code := s.end(); code != 1 {
		t.Fatalf("exit %d, want 1", code)
	}
	if r := readRun(t, out); r.Status != "failed" || r.Health != nil {
		t.Errorf("run.json = %+v", r)
	}
}

func TestRunStdinClosedBeforeSeal(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 3, 1, testSleep)
	prof := writeProfile(t, dir)
	out := filepath.Join(dir, "out")
	s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
	handshake(t, s, dir, "", 3)
	s.expect("drained")
	_ = s.in.Close()
	f := s.expect("failed")
	if !strings.Contains(fmt.Sprint(f["reason"]), "closed stdin before seal") {
		t.Fatalf("failed = %v", f)
	}
	if code := s.end(); code != 1 {
		t.Fatalf("exit %d, want 1", code)
	}
}

func writePlan(t *testing.T, dir string, agents, turns int, toolSleep time.Duration) string {
	t.Helper()
	planDir := filepath.Join(dir, "plan")
	if err := os.MkdirAll(planDir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeJSON(t, filepath.Join(planDir, "plan.json"), map[string]any{
		"version": 1, "profile": "fake", "agents": agents, "mode": "fixed",
		"warmup_ns": 0, "window_ns": 0, "turn_timeout_ns": 5_000_000_000, "drain_ns": 0,
		"cutoff_reply_bytes": 0, "reply_line": "Reviewed the module. ",
	})
	var b strings.Builder
	for a := 0; a < agents; a++ {
		for turn := 0; turn < turns; turn++ {
			for call := 0; call < 2; call++ {
				row := map[string]any{
					"agent": a, "turn": turn, "call": call,
					"first_ns": 1_000_000, "finish_ns": 3_000_000, "reply_bytes": 300, "action": nil,
				}
				if call == 0 {
					row["prompt"] = fmt.Sprintf("agent %d turn %d", a, turn)
					row["action"] = map[string]any{
						"kind": "shell", "command": "sleep 0.01 && printf ok", "description": "d",
						"sleep_ns": int64(toolSleep), "output_bytes": 2,
					}
				}
				if turn == 0 && call == 0 {
					row["offset_ns"] = a * 2_000_000
				}
				line, err := json.Marshal(row)
				if err != nil {
					t.Fatal(err)
				}
				b.Write(line)
				b.WriteByte('\n')
			}
		}
	}
	if err := os.WriteFile(filepath.Join(planDir, "steps.ndjson"), []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	return planDir
}

func writeProfile(t *testing.T, dir string, set ...map[string]any) string {
	t.Helper()
	path := filepath.Join(dir, "harness.json")
	profile := map[string]any{
		"version": 1, "name": "fake", "wire": "openai-responses",
		"transport": map[string]any{"tls": true, "http2": true, "max_streams": 100},
		"route":     "/responses",
		"tools": map[string]any{"shell": map[string]any{
			"name":            "bash",
			"arguments":       `{"cmd":${command},"timeout_ms":null,"description":${description}}`,
			"result_contains": "Bash succeeded. Exit code: 0.",
		}},
		"aux": []any{}, "users": "line",
	}
	for _, s := range set {
		maps.Copy(profile, s)
	}
	writeJSON(t, path, profile)
	return path
}

func writeJSON(t *testing.T, path string, v any) {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, append(b, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
}

type fakeHost struct {
	sock   string
	url    string
	fault  string
	client *http.Client
	mu     sync.Mutex
	errs   []string
}

func startFakeHost(t *testing.T, dir, url, caFile, fault string) *fakeHost {
	t.Helper()
	pool := x509.NewCertPool()
	if caFile != "" {
		pemBytes, err := os.ReadFile(caFile)
		if err != nil {
			t.Fatal(err)
		}
		if !pool.AppendCertsFromPEM(pemBytes) {
			t.Fatal("cert.pem holds no certificate")
		}
	}
	h := &fakeHost{
		sock:  filepath.Join(dir, "users.sock"),
		url:   url,
		fault: fault,
		client: &http.Client{Transport: &http.Transport{
			TLSClientConfig:   &tls.Config{RootCAs: pool},
			ForceAttemptHTTP2: true,
		}},
	}
	ln, err := net.Listen("unix", h.sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go h.serveConn(c)
		}
	}()
	return h
}

func (h *fakeHost) serveConn(c net.Conn) {
	defer c.Close()
	var mu sync.Mutex
	enc := json.NewEncoder(c)
	send := func(v any) {
		mu.Lock()
		defer mu.Unlock()
		_ = enc.Encode(v)
	}
	sc := bufio.NewScanner(c)
	for sc.Scan() {
		var m struct {
			Type  string `json:"type"`
			Agent int    `json:"agent"`
			Turn  int    `json:"turn"`
			Text  string `json:"text"`
		}
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			h.fail("bad users line: " + err.Error())
			return
		}
		switch m.Type {
		case "open":
			send(map[string]any{"type": "opened", "agent": m.Agent})
		case "submit":
			if h.fault == "reject" && m.Agent == 1 && m.Turn == 0 {
				send(map[string]any{"type": "error", "agent": m.Agent, "turn": m.Turn, "reason": "busy"})
				continue
			}
			send(map[string]any{"type": "accepted", "agent": m.Agent, "turn": m.Turn})
			go func() {
				h.converse(m.Text)
				if h.fault == "settle" {
					send(map[string]any{"type": "settled", "agent": m.Agent, "turn": m.Turn, "status": "done"})
				}
			}()
		case "close":
		default:
			h.fail("unexpected users line " + m.Type)
			return
		}
	}
}

type toolCall struct{ callID, name, arguments string }

func (h *fakeHost) converse(text string) {
	if strings.HasSuffix(h.url, "/v1/messages") {
		h.converseMessages(text)
		return
	}
	if strings.HasSuffix(h.url, "/chat/completions") {
		h.converseChat(text)
		return
	}
	input := []any{map[string]any{
		"type": "message", "role": "user",
		"content": []any{map[string]any{"type": "input_text", "text": text}},
	}}
	for {
		fc, err := h.call(input)
		if err != nil {
			h.fail(err.Error())
			return
		}
		if fc == nil {
			return
		}
		if h.fault != "early" {
			time.Sleep(testSleep)
		}
		id := fc.callID
		if h.fault == "wrong-id" {
			id = "bogus"
		}
		output := "Bash succeeded. Exit code: 0.\nok"
		if h.fault == "empty-result" {
			output = ""
		}
		if h.fault == "background" {
			output = `{"action":"1","execution":"background","accepted":true,"note":"SECRET"}`
		}
		input = append(input,
			map[string]any{"type": "function_call", "call_id": fc.callID, "name": fc.name, "arguments": fc.arguments},
			map[string]any{"type": "function_call_output", "call_id": id, "output": output})
		if h.fault == "background" {
			input = append(input, map[string]any{"role": "user", "content": []any{
				map[string]any{"type": "input_text", "text": "[Rui: background Action 1 reached its final Resolution. The result follows.]\n"},
				map[string]any{"type": "input_text", "text": "Bash succeeded. Exit code: 0.\nSECRET"},
			}})
		}
	}
}

func (h *fakeHost) call(input []any) (*toolCall, error) {
	body, err := json.Marshal(map[string]any{"input": input})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest(http.MethodPost, h.url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := h.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("model call status %d", resp.StatusCode)
	}
	var fc *toolCall
	sc := bufio.NewScanner(resp.Body)
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok || data == "[DONE]" {
			continue
		}
		var ev struct {
			Type string          `json:"type"`
			Item json.RawMessage `json:"item"`
		}
		if err := json.Unmarshal([]byte(data), &ev); err != nil {
			return nil, err
		}
		if ev.Type != "response.output_item.done" {
			continue
		}
		var item struct {
			Type      string `json:"type"`
			CallID    string `json:"call_id"`
			Name      string `json:"name"`
			Arguments string `json:"arguments"`
		}
		if err := json.Unmarshal(ev.Item, &item); err != nil {
			return nil, err
		}
		if item.Type == "function_call" {
			fc = &toolCall{callID: item.CallID, name: item.Name, arguments: item.Arguments}
		}
	}
	return fc, sc.Err()
}

func (h *fakeHost) fail(msg string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.errs = append(h.errs, msg)
}

type session struct {
	t      *testing.T
	in     *io.PipeWriter
	lines  chan map[string]any
	code   chan int
	stderr *bytes.Buffer
}

func startSession(t *testing.T, args ...string) *session {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	s := &session{t: t, in: inW, lines: make(chan map[string]any, 64), code: make(chan int, 1), stderr: &bytes.Buffer{}}
	go func() {
		sc := bufio.NewScanner(outR)
		for sc.Scan() {
			var m map[string]any
			if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
				m = map[string]any{"bad": sc.Text()}
			}
			s.lines <- m
		}
		close(s.lines)
	}()
	go func() {
		code := Main(args, inR, outW, s.stderr)
		_ = outW.Close()
		s.code <- code
	}()
	return s
}

func (s *session) send(m map[string]any) {
	s.t.Helper()
	b, err := json.Marshal(m)
	if err != nil {
		s.t.Fatal(err)
	}
	if _, err := s.in.Write(append(b, '\n')); err != nil {
		s.t.Fatal(err)
	}
}

func (s *session) next() map[string]any {
	s.t.Helper()
	select {
	case m, ok := <-s.lines:
		if !ok {
			s.t.Fatal("stdout closed before the expected message")
		}
		return m
	case <-time.After(20 * time.Second):
		s.t.Fatal("timed out waiting for a control message")
	}
	return nil
}

func (s *session) expect(typ string) map[string]any {
	s.t.Helper()
	m := s.next()
	if m["type"] != typ {
		s.t.Fatalf("want %q message, got %v", typ, m)
	}
	return m
}

func (s *session) end() int {
	_ = s.in.Close()
	return <-s.code
}

func handshake(t *testing.T, s *session, dir, fault string, agents int) *fakeHost {
	t.Helper()
	listening := s.expect("listening")
	host := startFakeHost(t, dir, fmt.Sprint(listening["url"]), fmt.Sprint(listening["ca_file"]), fault)
	s.send(map[string]any{"type": "attach", "users": map[string]any{"socket": host.sock}})
	prepared := s.expect("prepared")
	if prepared["agents"] != float64(agents) {
		t.Fatalf("prepared = %v, want %d agents", prepared, agents)
	}
	s.send(map[string]any{"type": "go"})
	s.expect("started")
	return host
}

type callOut struct {
	HTTP          string  `json:"http"`
	Agent         int     `json:"agent"`
	Turn          int     `json:"turn"`
	Call          int     `json:"call"`
	ResponseID    string  `json:"response_id"`
	Kind          *string `json:"kind"`
	Proof         string  `json:"proof"`
	History       bool    `json:"history"`
	ArgsNs        *int64  `json:"args_ns"`
	DueNs         int64   `json:"due_ns"`
	SentNs        int64   `json:"sent_ns"`
	DoneDueNs     int64   `json:"done_due_ns"`
	DoneFlushedNs int64   `json:"done_flushed_ns"`
	DoneOutcome   string  `json:"done_outcome"`
	ReceivedNs    int64   `json:"received_ns"`
}

type userOut struct {
	Agent       int   `json:"agent"`
	Turn        int   `json:"turn"`
	DueNs       int64 `json:"due_ns"`
	ReadyNs     int64 `json:"ready_ns"`
	SubmittedNs int64 `json:"submitted_ns"`
	AcceptedNs  int64 `json:"accepted_ns"`
	SettledNs   int64 `json:"settled_ns"`
	History     bool  `json:"history"`
}

type runOut struct {
	EndNs  int64 `json:"end_ns"`
	Levels []struct {
		Rows string `json:"rows"`
	} `json:"levels"`
	AuxCalls      int    `json:"aux_calls"`
	Status        string `json:"status"`
	PlanDigest    string `json:"plan_digest"`
	HarnessDigest string `json:"harness_digest"`
	Calls         int    `json:"calls"`
	Health        *struct {
		Verdict string `json:"verdict"`
	} `json:"health"`
	Failure *struct {
		Phase  string `json:"phase"`
		Reason string `json:"reason"`
	} `json:"failure"`
}

func readRows[T any](t *testing.T, path string) []T {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var rows []T
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		var r T
		if err := json.Unmarshal(sc.Bytes(), &r); err != nil {
			t.Fatal(err)
		}
		rows = append(rows, r)
	}
	return rows
}

func readRun(t *testing.T, out string) runOut {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(out, "run.json"))
	if err != nil {
		t.Fatal(err)
	}
	var r runOut
	if err := json.Unmarshal(b, &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func TestRunImmediateTrailer(t *testing.T) {
	for _, version := range []int{1, 2} {
		t.Run(fmt.Sprintf("version %d", version), func(t *testing.T) {
			dir := t.TempDir()
			planDir := writePlan(t, dir, 1, 1, testSleep)
			if version == 2 {
				setHeader(t, planDir, map[string]any{"version": 2, "trailer": "immediate", "history_turns_parallel": 1})
				addProof(t, planDir, "ok")
			}
			out := filepath.Join(dir, "out")
			s := startSession(t, "--plan", planDir, "--harness", writeProfile(t, dir), "--out", out, "--cpus", "2")
			fault := ""
			if version == 2 {
				fault = "settle"
			}
			handshake(t, s, dir, fault, 1)
			s.expect("drained")
			s.send(map[string]any{"type": "seal"})
			s.expect("finished")
			if code := s.end(); code != 0 {
				t.Fatalf("exit %d; stderr: %s", code, s.stderr.String())
			}
			calls := readRows[callOut](t, filepath.Join(out, "calls.ndjson"))
			if len(calls) != 2 {
				t.Fatalf("%d call rows, want 2", len(calls))
			}
			for _, c := range calls {
				finish := c.ReceivedNs + 3_000_000
				if version == 2 && (c.DueNs != finish || c.DoneDueNs != finish) {
					t.Errorf("due_ns %d, done_due_ns %d, want both %d", c.DueNs, c.DoneDueNs, finish)
				}
				if version == 1 && (c.DueNs >= finish || c.DoneDueNs != finish) {
					t.Errorf("due_ns %d, done_due_ns %d, want due before and done at %d", c.DueNs, c.DoneDueNs, finish)
				}
				if c.DoneOutcome != "flushed" || c.SentNs < c.DueNs || c.DoneFlushedNs < c.SentNs {
					t.Errorf("wrong terminal events %+v", c)
				}
			}
		})
	}
}

func TestRunSeedsHistory(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 2, 1, testSleep)
	setHeader(t, planDir, map[string]any{"version": 2, "trailer": "immediate", "history_turns_parallel": 1})
	var rows []byte
	for agent := range 2 {
		for turn := range 3 {
			row := map[string]any{"agent": agent, "turn": turn, "call": 0, "first_ns": 1_000_000,
				"finish_ns": 3_000_000, "reply_bytes": 20, "action": nil, "prompt": fmt.Sprintf("a%d t%d", agent, turn)}
			if turn < 2 {
				row["history"] = true
			} else {
				row["offset_ns"] = 0
			}
			line, err := json.Marshal(row)
			if err != nil {
				t.Fatal(err)
			}
			rows = append(append(rows, line...), '\n')
		}
	}
	if err := os.WriteFile(filepath.Join(planDir, "steps.ndjson"), rows, 0o644); err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(dir, "out")
	s := startSession(t, "--plan", planDir, "--harness", writeProfile(t, dir), "--out", out, "--cpus", "2")
	listening := s.expect("listening")
	host := startFakeHost(t, dir, fmt.Sprint(listening["url"]), fmt.Sprint(listening["ca_file"]), "settle")
	s.send(map[string]any{"type": "attach", "users": map[string]any{"socket": host.sock}})
	s.expect("prepared")
	s.send(map[string]any{"type": "go"})
	if seeding := s.expect("seeding"); seeding["turns"] != float64(4) {
		t.Fatalf("seeding = %v, want 4 turns", seeding)
	}
	start := int64(s.expect("started")["start_ns"].(float64))
	s.expect("drained")
	s.send(map[string]any{"type": "seal"})
	s.expect("finished")
	if code := s.end(); code != 0 {
		t.Fatalf("exit %d; stderr: %s", code, s.stderr.String())
	}
	calls := readRows[callOut](t, filepath.Join(out, "calls.ndjson"))
	users := readRows[userOut](t, filepath.Join(out, "users.ndjson"))
	if len(calls) != 6 || len(users) != 6 {
		t.Fatalf("%d call rows and %d user rows, want 6 and 6", len(calls), len(users))
	}
	var order []int
	for _, c := range calls {
		if c.History != (c.Turn < 2) {
			t.Errorf("agent %d turn %d: history %v", c.Agent, c.Turn, c.History)
		}
		if c.History {
			order = append(order, c.Agent)
			if c.SentNs >= start {
				t.Errorf("history call sent at %d, after start_ns %d", c.SentNs, start)
			}
		} else if c.ReceivedNs < start {
			t.Errorf("timed call received at %d, before start_ns %d", c.ReceivedNs, start)
		}
	}
	settled := map[[2]int]int64{}
	for _, u := range users {
		if u.SettledNs < u.AcceptedNs || u.History != (u.Turn < 2) {
			t.Errorf("user row %+v", u)
		}
		if u.Turn == 1 && u.DueNs < settled[[2]int{u.Agent, 0}] {
			t.Errorf("turn 1 due at %d, before turn 0 settled", u.DueNs)
		}
		settled[[2]int{u.Agent, u.Turn}] = u.SettledNs
	}
	if !slices.Equal(order, []int{0, 0, 1, 1}) {
		t.Errorf("history calls by agent %v, want one agent at a time in order", order)
	}
}

func setHeader(t *testing.T, planDir string, set map[string]any) {
	t.Helper()
	path := filepath.Join(planDir, "plan.json")
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	header := map[string]any{}
	if err := json.Unmarshal(b, &header); err != nil {
		t.Fatal(err)
	}
	maps.Copy(header, set)
	writeJSON(t, path, header)
}

func addProof(t *testing.T, planDir, proof string) {
	t.Helper()
	path := filepath.Join(planDir, "steps.ndjson")
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	b = bytes.ReplaceAll(b, []byte(`"kind":"shell"`), []byte(`"kind":"shell","proof":"`+proof+`"`))
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatal(err)
	}
}

func levelRequest(t *testing.T, d *driver, at int64, parts []core.Part) string {
	t.Helper()
	answer := make(chan core.Reply, 1)
	d.handle(requestEvent{parts: parts, now: at, answer: answer, detail: func() string {
		t.Error("rendered a successful request's diagnostic")
		return ""
	}})
	if len(answer) != 1 {
		t.Fatalf("no reply at %d, failure %+v", at, d.failure)
	}
	return (<-answer).ResponseID
}

func TestMeasuredRequestsBeforeWindowEnd(t *testing.T) {
	type link struct {
		received, sent, next int64
		owed                 string
	}
	for _, tc := range []struct {
		name          string
		at, end, next int64
		early         bool
	}{
		{"on time", 8e6, 1001e6, 8e6, false},
		{"behind tick", 25e6, 40e6, 25e6, true},
		{"at tick", 40e6, 40e6, 0, true},
		{"ahead of tick", 45e6, 45e6, 0, true},
	} {
		for _, from := range []string{"message", "tool"} {
			t.Run(from+"/"+tc.name, func(t *testing.T) {
				d := shutdownDriver(t, true)
				d.plan.Header.DelayLimitNs = 10e6
				d.prof.Tools["read"] = core.Tool{Name: "read", Arguments: "{}", ResultContains: "ok"}
				d.plan.Agents[0][0].Action = &core.Action{Kind: "read"}
				d.plan.Agents[0] = append(d.plan.Agents[0], core.Step{Call: 1, HasFinish: true})
				d.mach = core.NewMachine(d.plan, d.prof)
				d.mach.Step(core.Start{Now: 1e6})
				d.mach.Step(core.Opened{Now: 1e6})
				d.client = &closingClient{}
				d.handle(core.Due{Now: 1e6})
				t.Cleanup(d.lv.window.finish)

				parts := []core.Part{{Text: "p0"}}
				want := map[string]link{"message": {sent: 1e6, next: tc.next}}
				if from == "tool" {
					id := levelRequest(t, d, 2e6, parts)
					d.handle(core.ArgsWriting{ResponseID: id, Now: 3e6})
					tm := timing{ReceivedNs: 2e6, SentNs: 3e6, DoneOutcome: "none"}
					d.handle(replyDone{id: id, t: tm, ev: core.Sent{ResponseID: id, Now: 3e6}})
					d.handle(trailerDone{id: id, t: tm})
					parts = append(parts, core.Part{Result: &core.Result{CallID: id + "-call", Output: "ok"}})
					want["message"] = link{sent: 1e6, next: 2e6}
					tool := link{received: 2e6, sent: 3e6, next: tc.next}
					if tc.next == 0 {
						tool.owed = "request"
					}
					want[id] = tool
				}
				d.handle(core.Tick{Now: 40e6})
				id := levelRequest(t, d, tc.at, parts)
				if tc.next != 0 {
					want[id] = link{received: tc.at, owed: "reply"}
				}
				d.handle(core.Tick{Now: 1100e6})
				w := (<-d.events).(windowEvent)
				if w.err != nil || w.msg.EndNs != tc.end || w.msg.StoppedEarly != tc.early {
					t.Fatalf("window %+v, error %v", w.msg, w.err)
				}
				rows := readRows[windowRow](t, filepath.Join(d.out, w.msg.Rows))
				got := make(map[string]link)
				for _, row := range rows {
					key := row.ResponseID
					if row.Kind != nil && *row.Kind == "message" {
						key = "message"
					}
					got[key] = link{row.ReceivedNs, row.SentNs, row.NextNs, row.Owed}
				}
				if len(rows) != len(want) || !maps.Equal(got, want) {
					t.Errorf("saved rows %+v, want %+v", got, want)
				}
			})
		}
	}
}

func TestLevelSnapshot(t *testing.T) {
	kind := "shell"
	row := func(agent, turn, call int, tool bool, received, sent int64) *callRow {
		r := &callRow{Agent: agent, Turn: turn, Call: call}
		if tool {
			r.Kind = &kind
		}
		r.SentNs, r.ReceivedNs = sent, received
		return r
	}
	l := newLevelRun(4)
	for _, r := range []*callRow{
		row(0, 0, 0, false, 10, 20),
		row(1, 0, 0, true, 10, 90),
		row(1, 0, 1, false, 150, 160),
		row(2, 0, 0, true, 120, 130),
		row(3, 0, 0, false, 180, 250),
		row(3, 1, 0, false, 260, 270),
	} {
		l.received(r, r.ReceivedNs)
		if r.Kind == nil && r.SentNs != 0 {
			l.settled(r.Agent, r.Turn, r.SentNs)
		}
	}
	type got struct {
		agent, call int
		sent, next  int64
		owed        string
	}
	look := func(begin, end int64) (out []got) {
		rows, _, _ := l.snapshot(begin, end)
		for _, r := range rows {
			out = append(out, got{r.Agent, r.Call, r.SentNs, r.NextNs, r.Owed})
		}
		return out
	}
	want := []got{
		{1, 0, 90, 150, ""},
		{1, 1, 160, 160, ""},
		{2, 0, 130, 0, "request"},
		{3, 0, 0, 0, "reply"},
	}
	if rows := look(100, 200); !slices.Equal(rows, want) {
		t.Errorf("first window %+v, want %+v", rows, want)
	}
	want = []got{{2, 0, 130, 0, "request"}, {3, 0, 250, 250, ""}, {3, 0, 270, 270, ""}}
	if rows := look(200, 300); !slices.Equal(rows, want) {
		t.Errorf("next window %+v, want %+v", rows, want)
	}
}

func TestLevelSnapshotMessages(t *testing.T) {
	const begin, end = 100, 200
	cases := []struct {
		name                     string
		history                  bool
		due, submitted, received int64
		want                     []messageRow
	}{
		{"answered in the window", false, 110, 112, 150, []messageRow{{Kind: "message", SentNs: 110, NextNs: 150}}},
		{"held by the client before it was submitted", false, 110, 140, 150, []messageRow{{Kind: "message", SentNs: 110, NextNs: 150}}},
		{"sent before it, answered in it", false, 50, 52, 150, []messageRow{{Kind: "message", SentNs: 50, NextNs: 150}}},
		{"answered before it", false, 50, 52, 90, nil},
		{"waiting at its end", false, 110, 112, 0, []messageRow{{Kind: "message", SentNs: 110}}},
		{"answered after its end", false, 110, 112, 250, []messageRow{{Kind: "message", SentNs: 110}}},
		{"not yet accepted", false, 110, 0, 0, []messageRow{{Kind: "message", SentNs: 110}}},
		{"due after its end", false, 210, 212, 0, nil},
		{"history", true, 110, 112, 150, nil},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			l := newLevelRun(1)
			u := &userRow{DueNs: c.due, SubmittedNs: c.submitted, History: c.history}
			if c.submitted != 0 {
				u.ReadyNs = c.due
			}
			l.submitted(u)
			if c.received != 0 {
				l.received(&callRow{}, c.received)
			}
			if _, got, _ := l.snapshot(begin, end); !slices.Equal(got, c.want) {
				t.Errorf("messages %+v, want %+v", got, c.want)
			}
		})
	}
}

func TestLevelSnapshotKeepsAWaitingMessage(t *testing.T) {
	l := newLevelRun(1)
	l.submitted(&userRow{DueNs: 10, ReadyNs: 10, SubmittedNs: 12})
	for _, step := range []struct {
		begin, end, received int64
		want                 []messageRow
	}{
		{100, 200, 0, []messageRow{{Kind: "message", SentNs: 10}}},
		{200, 300, 250, []messageRow{{Kind: "message", SentNs: 10, NextNs: 250}}},
		{300, 400, 0, nil},
	} {
		if step.received != 0 {
			l.received(&callRow{}, step.received)
		}
		if _, got, users := l.snapshot(step.begin, step.end); !slices.Equal(got, step.want) || len(users) != 0 {
			t.Errorf("window from %d: messages %+v, users %+v, want %+v and none", step.begin, got, users, step.want)
		}
	}
}

func TestLevelSnapshotFinishes(t *testing.T) {
	const begin, end = 100, 200
	type got struct {
		sent, next int64
		owed       string
	}
	cases := []struct {
		name          string
		sent, settled int64
		want          []got
	}{
		{"settled in the window", 110, 150, []got{{110, 150, ""}}},
		{"sent before it, settled in it", 50, 150, []got{{50, 150, ""}}},
		{"settled before it", 50, 90, nil},
		{"waiting at its end", 110, 0, []got{{110, 0, "settled"}}},
		{"settled after its end", 110, 250, []got{{110, 0, "settled"}}},
		{"reply not sent", 0, 0, []got{{0, 0, "reply"}}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			l := newLevelRun(1)
			r := &callRow{}
			r.SentNs = c.sent
			l.received(r, 20)
			if c.settled != 0 {
				l.settled(0, 0, c.settled)
			}
			rows, _, _ := l.snapshot(begin, end)
			var found []got
			for _, r := range rows {
				found = append(found, got{r.SentNs, r.NextNs, r.Owed})
			}
			if !slices.Equal(found, c.want) {
				t.Errorf("rows %+v, want %+v", found, c.want)
			}
		})
	}
}
