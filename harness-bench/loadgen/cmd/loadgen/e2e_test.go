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

	"harnessbench/loadgen/core"
)

const (
	ms           = int64(time.Millisecond)
	shellCmd     = "sleep 0.05 && printf '%016d' 0"
	shellSleepNs = 50 * ms
	replyLine    = "Reviewed the module and updated the failing case; the assertion now covers the boundary path. "
	childWait    = 60 * time.Second
)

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

type planSpec struct {
	header map[string]any
	steps  []map[string]any
}

func fixedSpec(agents, turns int, turnTimeout time.Duration) planSpec {
	spec := planSpec{header: map[string]any{
		"version": 1, "profile": "null", "agents": agents, "mode": "fixed",
		"warmup_ns": 0, "window_ns": 0, "turn_timeout_ns": int64(turnTimeout), "drain_ns": 0,
		"cutoff_reply_bytes": 0, "reply_line": replyLine,
	}}
	spec.addTurns(agents, turns)
	return spec
}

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

func encode(v any) ([]byte, error) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return b.Bytes(), nil
}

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

func nullHarness(t *testing.T) string {
	t.Helper()
	p, err := filepath.Abs(filepath.Join("..", "..", "harness", "null.json"))
	if err != nil {
		t.Fatal(err)
	}
	return p
}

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

func (p *proc) expect(typ string) msg {
	p.t.Helper()
	m := p.next()
	if m.typ() != typ {
		p.failf("got %v, want a %q message", m, typ)
	}
	return m
}

func (p *proc) wait() int {
	select {
	case <-p.exited:
		return p.code
	case <-time.After(childWait):
		p.failf("did not exit within %v", childWait)
	}
	return -1
}

type session struct {
	run, nul *proc
	out      string
	seeding  msg
	started  msg
}

func startSession(t *testing.T, planDir, fault string, nullArgs ...string) *session {
	t.Helper()
	s := goSession(t, planDir, fault, nullArgs...)
	s.started = s.run.next()
	if s.started.typ() == "seeding" {
		s.seeding, s.started = s.started, s.run.next()
	}
	if s.started.typ() != "started" {
		s.run.failf("got %v, want a started message", s.started)
	}
	return s
}

func goSession(t *testing.T, planDir, fault string, nullArgs ...string) *session {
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
	nul := start(t, "null", append(args, nullArgs...)...)
	nul.expect("ready")

	run.send(map[string]any{"type": "attach", "users": map[string]any{"socket": sock}})
	run.expect("prepared")
	run.send(map[string]any{"type": "go"})
	return &session{run: run, nul: nul, out: out}
}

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

func (s *session) finishFailed(t *testing.T) msg {
	t.Helper()
	f := s.run.expect("failed")
	if code := s.run.wait(); code != 1 {
		t.Errorf("run exit %d, want 1", code)
	}
	s.nul.wait()
	return f
}

type runFile struct {
	Status        string         `json:"status"`
	PlanDigest    string         `json:"plan_digest"`
	HarnessDigest string         `json:"harness_digest"`
	Failure       map[string]any `json:"failure"`
	Health        struct {
		Verdict string   `json:"verdict"`
		Reasons []string `json:"reasons"`
	} `json:"health"`
	Levels []map[string]any `json:"levels"`
}

type callRow struct {
	History    bool    `json:"history"`
	ResponseID string  `json:"response_id"`
	DueNs      int64   `json:"due_ns"`
	DoneDueNs  int64   `json:"done_due_ns"`
	Done       string  `json:"done_outcome"`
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
	Agent      int   `json:"agent"`
	Turn       int   `json:"turn"`
	DueNs      int64 `json:"due_ns"`
	AcceptedNs int64 `json:"accepted_ns"`
	SettledNs  int64 `json:"settled_ns"`
	History    bool  `json:"history"`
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

	for _, u := range readRows[userRow](t, filepath.Join(s.out, "users.ndjson")) {
		if u.DueNs >= end {
			t.Errorf("users row agent %d turn %d due at %d, at or after end_ns %d", u.Agent, u.Turn, u.DueNs, end)
		}
	}
	t.Run("reducer", func(t *testing.T) {
		reduceWithPython(t, filepath.Join(s.out, "run.json"), filepath.Join(s.out, "calls.ndjson"))
	})
}

func TestCutoffCase(t *testing.T) {
	skipUnlessE2E(t)
	planDir := writePlan(t, cutoffSpec())
	s := startSession(t, planDir, "")
	end := s.started.num("end_ns")
	fin := s.finishOK(t)
	if fin.str("status") != "ok" {
		t.Errorf("finished status %q, want ok", fin.str("status"))
	}

	r := readRunFile(t, s.out)
	checkHealth(t, r.Health.Verdict, r.Health.Reasons)

	calls := readRows[callRow](t, filepath.Join(s.out, "calls.ndjson"))
	var follow *callRow
	for i := range calls {
		if calls[i].Agent == 0 && calls[i].Turn == 0 && calls[i].Call == 1 {
			follow = &calls[i]
		}
	}
	if follow == nil {
		t.Fatal("no calls row for agent 0 turn 0 call 1")
	}
	if follow.ReceivedNs < end {
		t.Fatalf("follow-up received at %d, before end_ns %d; the tool sleep must outlast the window", follow.ReceivedNs, end)
	}
	if !follow.Cutoff {
		t.Error("follow-up call row has cutoff false, want true")
	}
}

func cutoffSpec() planSpec {
	spec := timedSpec(1, 1)
	shell := spec.steps[0]["action"].(map[string]any)
	shell["command"] = "sleep 1 && printf '%016d' 0"
	shell["sleep_ns"] = 1000 * ms
	return spec
}

func reduceWithPython(t *testing.T, runPath, callsPath string) {
	t.Helper()
	py, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 is missing")
	}
	bench, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(py, "-c", reduceScript, runPath, callsPath)
	cmd.Dir = bench
	cmd.Env = append(os.Environ(), "PYTHONDONTWRITEBYTECODE=1")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		t.Fatalf("bench.ledger.reduce: %v\n%s", err, stderr.String())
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
from bench import ledger

with open(sys.argv[1], encoding="utf-8") as f:
    run = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    calls = [json.loads(line) for line in f if line.strip()]
print(json.dumps(ledger.reduce(run, calls), sort_keys=True))
`

func TestFaultCases(t *testing.T) {
	skipUnlessE2E(t)
	cases := []struct {
		name, fault, reason string
		agents              int
		turnTimeout         time.Duration
		agent               int64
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

func fileDigest(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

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

func checkHealth(t *testing.T, verdict string, reasons []string) {
	t.Helper()
	switch {
	case verdict == "valid" && len(reasons) == 0:
	case verdict == "invalid" && len(reasons) > 0:
	default:
		t.Errorf("run.json health %q with reasons %v", verdict, reasons)
	}
}
