package run

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"rui/tests/loadgen/core"
)

// testSleep is the scripted tool time in every test plan. The fake harness waits for it.
const testSleep = 10 * time.Millisecond

func TestDueAt(t *testing.T) {
	cases := []struct {
		name string
		step core.Step
		n    int
		want []int64
	}{
		{"finish", core.Step{FirstNs: 10, FinishNs: 30, HasFinish: true}, 3, []int64{110, 120, 130}},
		{"single event", core.Step{FirstNs: 10, FinishNs: 30, HasFinish: true}, 1, []int64{130}},
		{"events per second", core.Step{FirstNs: 10, EventsPerS: 1000}, 3, []int64{110, 1000110, 2000110}},
		{"first only", core.Step{FirstNs: 10}, 2, []int64{110, 110}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := make([]int64, tc.n)
			for k := range got {
				got[k] = dueAt(100, tc.step, tc.n, k)
			}
			if !slices.Equal(got, tc.want) {
				t.Fatalf("dueAt = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestRunFixedPlan(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 3, 2)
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
		if u.SubmittedNs == 0 || u.AcceptedNs < u.SubmittedNs {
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

func TestRunFailures(t *testing.T) {
	cases := []struct {
		name, fault, reason string
	}{
		{"wrong-id", "wrong-id", "tool result missing"},
		{"early", "early", "tool result too early"},
		{"reject", "reject", "submit rejected"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			planDir := writePlan(t, dir, 3, 1)
			prof := writeProfile(t, dir)
			out := filepath.Join(dir, "out")
			s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
			handshake(t, s, dir, tc.fault, 3)
			f := s.expect("failed")
			if !strings.Contains(fmt.Sprint(f["reason"]), tc.reason) {
				t.Fatalf("failed = %v, want reason containing %q", f, tc.reason)
			}
			if code := s.end(); code != 1 {
				t.Fatalf("exit %d, want 1; stderr: %s", code, s.stderr.String())
			}
			r := readRun(t, out)
			if r.Status != "failed" || r.Health != nil || r.Failure == nil {
				t.Errorf("run.json = %+v", r)
			}
		})
	}
}

func TestRunStdinClosedBeforeSeal(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 3, 1)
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

// writePlan writes a fixed plan of agents agents with turns turns each. Every turn
// is one tool call (call 0) followed by a final answer (call 1).
func writePlan(t *testing.T, dir string, agents, turns int) string {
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
						"sleep_ns": int64(testSleep), "output_bytes": 2,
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

// writeProfile writes the fake harness profile: one shell tool over the line users protocol.
func writeProfile(t *testing.T, dir string) string {
	t.Helper()
	path := filepath.Join(dir, "harness.json")
	writeJSON(t, path, map[string]any{
		"version": 1, "name": "fake", "wire": "openai-responses",
		"transport": map[string]any{"tls": true, "http2": true, "max_streams": 100},
		"route":     "/responses",
		"tools": map[string]any{"shell": map[string]any{
			"name":            "bash",
			"arguments":       `{"cmd":${command},"timeout_ms":null,"description":${description}}`,
			"result_contains": "Bash succeeded. Exit code: 0.",
		}},
		"aux": []any{}, "users": "line",
	})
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

// fakeHost plays the harness: it serves the users line protocol on a unix socket
// and makes each model conversation over HTTP/2 and TLS.
type fakeHost struct {
	sock   string
	url    string
	fault  string
	client *http.Client
	mu     sync.Mutex
	errs   []string
}

// startFakeHost listens on dir/users.sock. fault selects a misbehaviour:
// "" (none), "wrong-id" (tool result with an unknown call id), "early" (tool
// result before the scripted sleep), "reject" (agent 1 turn 0 is refused).
func startFakeHost(t *testing.T, dir, url, caFile, fault string) *fakeHost {
	t.Helper()
	pemBytes, err := os.ReadFile(caFile)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		t.Fatal("cert.pem holds no certificate")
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
			go h.converse(m.Text)
		case "close":
			// The generator closes the socket after this line; nothing to answer.
		default:
			h.fail("unexpected users line " + m.Type)
			return
		}
	}
}

type toolCall struct{ callID, name, arguments string }

// converse runs one agent turn: the user message, then one tool result per tool call
// until the model stops calling tools.
func (h *fakeHost) converse(text string) {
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
		input = append(input,
			map[string]any{"type": "function_call", "call_id": fc.callID, "name": fc.name, "arguments": fc.arguments},
			map[string]any{"type": "function_call_output", "call_id": id, "output": "Bash succeeded. Exit code: 0.\nok"})
	}
}

// call posts one Responses request and returns the function call in the reply, if any.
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

// session runs Main in a goroutine with pipes for the runner side.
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

// end closes the runner's stdin and returns the exit status.
func (s *session) end() int {
	_ = s.in.Close()
	return <-s.code
}

// handshake runs the runner side up to the started message.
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
	Agent      int     `json:"agent"`
	Turn       int     `json:"turn"`
	Call       int     `json:"call"`
	ResponseID string  `json:"response_id"`
	Kind       *string `json:"kind"`
	Proof      string  `json:"proof"`
	ArgsNs     *int64  `json:"args_ns"`
	DueNs      int64   `json:"due_ns"`
	SentNs     int64   `json:"sent_ns"`
}

type userOut struct {
	Agent       int   `json:"agent"`
	Turn        int   `json:"turn"`
	DueNs       int64 `json:"due_ns"`
	SubmittedNs int64 `json:"submitted_ns"`
	AcceptedNs  int64 `json:"accepted_ns"`
}

type runOut struct {
	Status        string `json:"status"`
	PlanDigest    string `json:"plan_digest"`
	HarnessDigest string `json:"harness_digest"`
	Calls         int    `json:"calls"`
	Health        *struct {
		Verdict string `json:"verdict"`
	} `json:"health"`
	Failure *struct {
		Phase string `json:"phase"`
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
