package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"rui/tests/loadgen/core"
)

const (
	ms           = int64(time.Millisecond)
	shellCmd     = "sleep 0.05 && printf '%016d' 0"
	shellSleepNs = 50 * ms
	replyLine    = "Reviewed the module and updated the failing case; the assertion now covers the boundary path. "
	// childWait bounds every wait on a loadgen child: one message, or its exit.
	childWait = 60 * time.Second
)

// binary is the loadgen executable TestMain builds; it is empty in -short mode.
var binary string

func TestMain(m *testing.M) {
	flag.Parse()
	if testing.Short() {
		os.Exit(m.Run())
	}
	dir, err := os.MkdirTemp("", "loadgen-e2e-")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	binary = filepath.Join(dir, "loadgen")
	code := 1
	if err := build(binary); err != nil {
		fmt.Fprintln(os.Stderr, err)
	} else {
		code = m.Run()
	}
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

// build compiles this package's main into bin with the toolchain that runs the tests.
func build(bin string) error {
	cmd := exec.Command(filepath.Join(runtime.GOROOT(), "bin", "go"), "build", "-o", bin, ".")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("go build: %v\n%s", err, out)
	}
	return nil
}

func skipUnlessE2E(t *testing.T) {
	t.Helper()
	if testing.Short() {
		t.Skip("end-to-end test skipped in -short mode")
	}
}

// planSpec is a plan to write: the fields of plan.json and the rows of steps.ndjson.
type planSpec struct {
	header map[string]any
	steps  []map[string]any
}

// fixedSpec plans agents agents that each run turns turns of shell, skill and a final answer.
func fixedSpec(agents, turns int, turnTimeout time.Duration) planSpec {
	spec := planSpec{header: map[string]any{
		"version": 1, "profile": "null", "agents": agents, "mode": "fixed",
		"warmup_ns": 0, "window_ns": 0, "turn_timeout_ns": int64(turnTimeout), "drain_ns": 0,
		"cutoff_reply_bytes": 0, "reply_line": replyLine,
	}}
	spec.addTurns(agents, turns)
	return spec
}

// timedSpec plans agents agents with a warm-up of 200 ms and a window of 600 ms; each
// agent has turns turns, more than the window can use.
func timedSpec(agents, turns int) planSpec {
	spec := planSpec{header: map[string]any{
		"version": 1, "profile": "null", "agents": agents, "mode": "timed",
		"warmup_ns": 200 * ms, "window_ns": 600 * ms, "turn_timeout_ns": 5000 * ms, "drain_ns": 5000 * ms,
		"cutoff_reply_bytes": 128, "reply_line": replyLine,
	}}
	spec.addTurns(agents, turns)
	return spec
}

func (s *planSpec) addTurns(agents, turns int) {
	for agent := 0; agent < agents; agent++ {
		for turn := 0; turn < turns; turn++ {
			s.steps = append(s.steps, turnRows(agent, turn)...)
		}
	}
}

// turnRows is one turn: a shell call, a skill call and the final answer. Each reply is
// 10 ms to first event and 40 ms to the last.
func turnRows(agent, turn int) []map[string]any {
	prompt := fmt.Sprintf("Turn %d for agent %d: re-run the affected tests and summarize any failures.", turn, agent)
	shell := map[string]any{"kind": "shell", "command": shellCmd, "description": "Generate test output",
		"sleep_ns": shellSleepNs, "output_bytes": 16}
	skill := map[string]any{"kind": "skill", "sleep_ns": 0, "output_bytes": 0}
	rows := []map[string]any{
		step(0, prompt, 128, shell),
		step(1, "", 256, skill),
		step(2, "", 512, nil),
	}
	for _, r := range rows {
		r["agent"], r["turn"] = agent, turn
	}
	if turn == 0 {
		rows[0]["offset_ns"] = int64(agent) * ms
	}
	return rows
}

func step(call int, prompt string, replyBytes int, action map[string]any) map[string]any {
	r := map[string]any{"call": call, "first_ns": 10 * ms, "finish_ns": 40 * ms,
		"reply_bytes": replyBytes, "action": action}
	if call == 0 {
		r["prompt"] = prompt
	}
	return r
}

// writePlan writes spec into a new plan directory and returns it.
func writePlan(t *testing.T, spec planSpec) string {
	t.Helper()
	dir := t.TempDir()
	planJSON, err := encode(spec.header)
	if err != nil {
		t.Fatal(err)
	}
	var steps []byte
	for _, row := range spec.steps {
		line, err := encode(row)
		if err != nil {
			t.Fatal(err)
		}
		steps = append(steps, line...)
	}
	if err := os.WriteFile(filepath.Join(dir, "plan.json"), planJSON, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "steps.ndjson"), steps, 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

// encode is v as one compact JSON line, without HTML escaping.
func encode(v any) ([]byte, error) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return b.Bytes(), nil
}

// planDigest is the SHA-256 of plan.json followed by steps.ndjson (contract section 1).
func planDigest(t *testing.T, dir string) string {
	t.Helper()
	h := sha256.New()
	for _, name := range []string{"plan.json", "steps.ndjson"} {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		h.Write(b)
	}
	return hex.EncodeToString(h.Sum(nil))
}

// nullHarness is the absolute path of harness/null.json, the profile every case runs with.
func nullHarness(t *testing.T) string {
	t.Helper()
	p, err := filepath.Abs(filepath.Join("..", "..", "harness", "null.json"))
	if err != nil {
		t.Fatal(err)
	}
	return p
}

// msg is one NDJSON line a child printed. Numbers stay json.Number so ns values are exact.
type msg map[string]any

func (m msg) typ() string { s, _ := m["type"].(string); return s }

func (m msg) str(k string) string { s, _ := m[k].(string); return s }

func (m msg) num(k string) int64 {
	n, _ := m[k].(json.Number)
	v, _ := n.Int64()
	return v
}

func parseMsg(line []byte) msg {
	var m msg
	dec := json.NewDecoder(bytes.NewReader(line))
	dec.UseNumber()
	if err := dec.Decode(&m); err != nil {
		return msg{"type": "bad-line", "line": string(line)}
	}
	return m
}

// proc is one loadgen child. A goroutine reads its stdout into msgs and is the only
// caller of cmd.Wait, so stderr is safe to read once exited is closed.
type proc struct {
	t      *testing.T
	name   string
	cmd    *exec.Cmd
	in     io.WriteCloser
	msgs   chan msg
	exited chan struct{}
	code   int
	stderr bytes.Buffer
}

// start runs `loadgen name args...` and stops it when the test ends.
func start(t *testing.T, name string, args ...string) *proc {
	t.Helper()
	p := &proc{t: t, name: name, msgs: make(chan msg, 64), exited: make(chan struct{})}
	p.cmd = exec.Command(binary, append([]string{name}, args...)...)
	p.cmd.Stderr = &p.stderr
	in, err := p.cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := p.cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := p.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	p.in = in
	go p.read(out)
	t.Cleanup(p.kill)
	return p
}

func (p *proc) read(out io.Reader) {
	sc := bufio.NewScanner(out)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for sc.Scan() {
		p.msgs <- parseMsg(sc.Bytes())
	}
	p.code = 0
	var ee *exec.ExitError
	if err := p.cmd.Wait(); errors.As(err, &ee) {
		p.code = ee.ExitCode()
	} else if err != nil {
		p.code = -1
	}
	close(p.exited)
	close(p.msgs)
}

func (p *proc) kill() {
	if p.cmd.Process != nil {
		_ = p.cmd.Process.Kill()
	}
}

// failf stops the child and fails the test, with the child's stderr when it has exited.
func (p *proc) failf(format string, args ...any) {
	p.kill()
	stderr := "(still running)"
	select {
	case <-p.exited:
		stderr = p.stderr.String()
	case <-time.After(childWait):
	}
	p.t.Fatalf("%s: %s; stderr: %s", p.name, fmt.Sprintf(format, args...), stderr)
}

func (p *proc) send(v any) {
	p.t.Helper()
	line, err := json.Marshal(v)
	if err != nil {
		p.t.Fatal(err)
	}
	if _, err := p.in.Write(append(line, '\n')); err != nil {
		p.failf("write %s: %v", line, err)
	}
}

// next returns the child's next message.
func (p *proc) next() msg {
	select {
	case m, ok := <-p.msgs:
		if !ok {
			p.failf("stdout closed with no message")
		}
		return m
	case <-time.After(childWait):
		p.failf("no message within %v", childWait)
	}
	return nil
}

// expect returns the child's next message, which must have type typ.
func (p *proc) expect(typ string) msg {
	p.t.Helper()
	m := p.next()
	if m.typ() != typ {
		p.failf("got %v, want a %q message", m, typ)
	}
	return m
}

// wait returns the child's exit code once it exits.
func (p *proc) wait() int {
	select {
	case <-p.exited:
		return p.code
	case <-time.After(childWait):
		p.failf("did not exit within %v", childWait)
	}
	return -1
}

// session is one run and its null harness, started and attached through go.
type session struct {
	run, nul *proc
	out      string
	started  msg
}

// startSession starts `loadgen run` on planDir and `loadgen null` with fault ("" for none),
// then sends attach and go. It returns once the run has said started.
func startSession(t *testing.T, planDir, fault string) *session {
	t.Helper()
	out := t.TempDir()
	run := start(t, "run", "--plan", planDir, "--harness", nullHarness(t), "--out", out)
	listening := run.expect("listening")

	sockDir, err := os.MkdirTemp("", "lgs")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sock := filepath.Join(sockDir, "users.sock")

	args := []string{"--socket", sock, "--url", listening.str("url"), "--ca", listening.str("ca_file"),
		"--preamble-bytes", "2000"}
	if fault != "" {
		args = append(args, "--fault", fault)
	}
	nul := start(t, "null", args...)
	nul.expect("ready")

	run.send(map[string]any{"type": "attach", "users": map[string]any{"socket": sock}})
	run.expect("prepared")
	run.send(map[string]any{"type": "go"})
	return &session{run: run, nul: nul, out: out, started: run.expect("started")}
}

// finishOK drains and seals a run expected to succeed. It returns the finished message.
func (s *session) finishOK(t *testing.T) msg {
	t.Helper()
	s.run.expect("drained")
	s.run.send(map[string]any{"type": "seal"})
	fin := s.run.expect("finished")
	if code := s.run.wait(); code != 0 {
		t.Errorf("run exit %d, want 0", code)
	}
	if code := s.nul.wait(); code != 0 {
		t.Errorf("null exit %d, want 0", code)
	}
	return fin
}

// finishFailed waits for a run expected to fail. It returns the failed message.
func (s *session) finishFailed(t *testing.T) msg {
	t.Helper()
	f := s.run.expect("failed")
	if code := s.run.wait(); code != 1 {
		t.Errorf("run exit %d, want 1", code)
	}
	s.nul.wait()
	return f
}

// runFile is the parts of run.json the tests check.
type runFile struct {
	Status        string         `json:"status"`
	PlanDigest    string         `json:"plan_digest"`
	HarnessDigest string         `json:"harness_digest"`
	Failure       map[string]any `json:"failure"`
	Health        struct {
		Verdict string   `json:"verdict"`
		Reasons []string `json:"reasons"`
	} `json:"health"`
}

type callRow struct {
	Agent      int     `json:"agent"`
	Turn       int     `json:"turn"`
	Call       int     `json:"call"`
	Kind       *string `json:"kind"`
	SleepNs    int64   `json:"sleep_ns"`
	Cutoff     bool    `json:"cutoff"`
	ReceivedNs int64   `json:"received_ns"`
	SentNs     int64   `json:"sent_ns"`
	Proof      string  `json:"proof"`
}

type userRow struct {
	Agent int   `json:"agent"`
	Turn  int   `json:"turn"`
	DueNs int64 `json:"due_ns"`
}

func readRunFile(t *testing.T, out string) runFile {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(out, "run.json"))
	if err != nil {
		t.Fatal(err)
	}
	var r runFile
	if err := json.Unmarshal(b, &r); err != nil {
		t.Fatalf("run.json: %v", err)
	}
	return r
}

// readRows decodes one NDJSON file into rows of type T.
func readRows[T any](t *testing.T, path string) []T {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var rows []T
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for sc.Scan() {
		var r T
		if err := json.Unmarshal(sc.Bytes(), &r); err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		rows = append(rows, r)
	}
	if err := sc.Err(); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	return rows
}

func TestFixedCase(t *testing.T) {
	skipUnlessE2E(t)
	planDir := writePlan(t, fixedSpec(20, 3, 5*time.Second))
	s := startSession(t, planDir, "")
	fin := s.finishOK(t)
	if fin.str("status") != "ok" {
		t.Errorf("finished status %q, want ok", fin.str("status"))
	}

	r := readRunFile(t, s.out)
	if r.Status != "ok" || r.PlanDigest != planDigest(t, planDir) || r.HarnessDigest != fileDigest(t, nullHarness(t)) {
		t.Errorf("run.json status %q, plan_digest %q, harness_digest %q", r.Status, r.PlanDigest, r.HarnessDigest)
	}
	checkHealth(t, r.Health.Verdict, r.Health.Reasons)

	calls := readRows[callRow](t, filepath.Join(s.out, "calls.ndjson"))
	if len(calls) != 180 {
		t.Fatalf("calls.ndjson has %d rows, want 180", len(calls))
	}
	checkFixedCalls(t, calls)
	if users := readRows[userRow](t, filepath.Join(s.out, "users.ndjson")); len(users) != 60 {
		t.Errorf("users.ndjson has %d rows, want 60", len(users))
	}
}

// checkFixedCalls checks the proof of every row and that each shell call's result came
// back no sooner than its scripted sleep.
func checkFixedCalls(t *testing.T, calls []callRow) {
	t.Helper()
	type key struct{ agent, turn, call int }
	byKey := map[key]callRow{}
	for _, c := range calls {
		byKey[key{c.Agent, c.Turn, c.Call}] = c
	}
	counts := map[string]int{}
	for _, c := range calls {
		if c.Kind == nil {
			counts["answer"]++
			if c.Proof != "none" {
				t.Errorf("answer agent %d turn %d: proof %q, want none", c.Agent, c.Turn, c.Proof)
			}
			continue
		}
		counts[*c.Kind]++
		switch *c.Kind {
		case "shell":
			if c.Proof != "verified" {
				t.Errorf("shell agent %d turn %d: proof %q, want verified", c.Agent, c.Turn, c.Proof)
			}
			if c.SleepNs != shellSleepNs {
				t.Errorf("shell agent %d turn %d: sleep_ns %d, want %d", c.Agent, c.Turn, c.SleepNs, shellSleepNs)
			}
			follow, ok := byKey[key{c.Agent, c.Turn, c.Call + 1}]
			if !ok {
				t.Errorf("shell agent %d turn %d: no follow-up row", c.Agent, c.Turn)
			} else if gap := follow.ReceivedNs - c.SentNs; gap < c.SleepNs {
				t.Errorf("shell agent %d turn %d: follow-up after %d ns, want at least %d", c.Agent, c.Turn, gap, c.SleepNs)
			}
		case "skill":
			if c.Proof != "unproven" {
				t.Errorf("skill agent %d turn %d: proof %q, want unproven", c.Agent, c.Turn, c.Proof)
			}
		default:
			t.Errorf("agent %d turn %d: unexpected kind %q", c.Agent, c.Turn, *c.Kind)
		}
	}
	for kind, want := range map[string]int{"shell": 60, "skill": 60, "answer": 60} {
		if counts[kind] != want {
			t.Errorf("%d %s rows, want %d", counts[kind], kind, want)
		}
	}
}

func TestTimedCase(t *testing.T) {
	skipUnlessE2E(t)
	planDir := writePlan(t, timedSpec(10, 20))
	s := startSession(t, planDir, "")
	if got := s.started.num("begin_ns") - s.started.num("start_ns"); got != 200*ms {
		t.Errorf("begin_ns - start_ns = %d, want %d", got, 200*ms)
	}
	end := s.started.num("end_ns")
	if got := end - s.started.num("begin_ns"); got != 600*ms {
		t.Errorf("end_ns - begin_ns = %d, want %d", got, 600*ms)
	}
	fin := s.finishOK(t)
	if fin.str("status") != "ok" {
		t.Errorf("finished status %q, want ok", fin.str("status"))
	}

	r := readRunFile(t, s.out)
	checkHealth(t, r.Health.Verdict, r.Health.Reasons)

	calls := readRows[callRow](t, filepath.Join(s.out, "calls.ndjson"))
	cut := 0
	for _, c := range calls {
		if c.Cutoff {
			cut++
		}
	}
	if cut == 0 {
		t.Error("no calls row has cutoff true")
	}
	for _, u := range readRows[userRow](t, filepath.Join(s.out, "users.ndjson")) {
		if u.DueNs >= end {
			t.Errorf("users row agent %d turn %d due at %d, at or after end_ns %d", u.Agent, u.Turn, u.DueNs, end)
		}
	}
	t.Run("reducer", func(t *testing.T) {
		reduceWithPython(t, filepath.Join(s.out, "run.json"), filepath.Join(s.out, "calls.ndjson"))
	})
}

// reduceWithPython runs tests/ci/mixed_workload.reduce on a run's ledger and checks it
// counts calls in the window.
func reduceWithPython(t *testing.T, runPath, callsPath string) {
	t.Helper()
	py, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 is missing")
	}
	ci, err := filepath.Abs(filepath.Join("..", "..", "..", "ci"))
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(py, "-c", reduceScript, runPath, callsPath)
	cmd.Dir = ci
	cmd.Env = append(os.Environ(), "PYTHONDONTWRITEBYTECODE=1")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		t.Fatalf("mixed_workload.reduce: %v\n%s", err, stderr.String())
	}
	var res struct {
		Calls int `json:"calls"`
	}
	if err := json.Unmarshal(stdout.Bytes(), &res); err != nil {
		t.Fatalf("reduce output %q: %v", stdout.String(), err)
	}
	if res.Calls <= 0 {
		t.Errorf("reduce counted %d calls, want more than 0", res.Calls)
	}
}

const reduceScript = `import json, sys
import mixed_workload

with open(sys.argv[1], encoding="utf-8") as f:
    run = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    calls = [json.loads(line) for line in f if line.strip()]
print(json.dumps(mixed_workload.reduce(run, calls), sort_keys=True))
`

// TestFaultCases makes each null fault that section 3 must catch, and checks the run
// fails with that reason.
func TestFaultCases(t *testing.T) {
	skipUnlessE2E(t)
	cases := []struct {
		name, fault, reason string
		agents              int
		turnTimeout         time.Duration
		agent               int64 // the agent the failure must name; -1 to skip the check
	}{
		{"skip-result-id", "skip-result-id", "tool result missing", 2, 5 * time.Second, -1},
		{"early-result", "early-result", "tool result too early", 2, 5 * time.Second, -1},
		{"retry", "retry", "unexpected request", 2, 5 * time.Second, -1},
		{"drop-agent", "drop-agent=3", "deadline", 5, time.Second, 3},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			planDir := writePlan(t, fixedSpec(c.agents, 1, c.turnTimeout))
			s := startSession(t, planDir, c.fault)
			f := s.finishFailed(t)
			if !strings.Contains(f.str("reason"), c.reason) {
				t.Errorf("failed reason %q, want it to contain %q", f.str("reason"), c.reason)
			}
			if c.agent >= 0 && f.num("agent") != c.agent {
				t.Errorf("failed agent %d, want %d", f.num("agent"), c.agent)
			}
			r := readRunFile(t, s.out)
			if r.Status != "failed" || r.Failure == nil {
				t.Errorf("run.json status %q, failure %v; want failed with a failure", r.Status, r.Failure)
			}
		})
	}
}

// fileDigest is the SHA-256 hex of the file's bytes.
func fileDigest(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// TestHarnessProfiles checks that the shipped harness profiles load and name the users
// client the run dispatches on.
func TestHarnessProfiles(t *testing.T) {
	for name, users := range map[string]string{"rui.json": "rui", "null.json": "line"} {
		p, err := core.LoadProfile(filepath.Join("..", "..", "harness", name))
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if p.Users != users {
			t.Errorf("%s: users %q, want %q", name, p.Users, users)
		}
	}
}

// checkHealth accepts either verdict: whether the generator kept its own schedule depends on
// how busy the test machine is. An invalid verdict must say why.
func checkHealth(t *testing.T, verdict string, reasons []string) {
	t.Helper()
	switch {
	case verdict == "valid" && len(reasons) == 0:
	case verdict == "invalid" && len(reasons) > 0:
	default:
		t.Errorf("run.json health %q with reasons %v", verdict, reasons)
	}
}
