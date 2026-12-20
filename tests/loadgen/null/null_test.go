package null

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestParseArgs(t *testing.T) {
	base := []string{"--socket", "s", "--url", "u", "--ca", "c"}
	with := func(extra ...string) []string {
		return append(append([]string(nil), base...), extra...)
	}
	tests := []struct {
		name     string
		args     []string
		preamble int
		fault    fault
		err      string
	}{
		{name: "defaults", args: base, preamble: 50000},
		{name: "preamble bytes", args: with("--preamble-bytes", "10"), preamble: 10},
		{name: "fault for one agent", args: with("--fault", "stall-reader=3"), preamble: 50000, fault: fault{name: "stall-reader", agent: 3}},
		{name: "missing socket", args: []string{"--url", "u", "--ca", "c"}, err: "--socket is required"},
		{name: "missing url", args: []string{"--socket", "s", "--ca", "c"}, err: "--url is required"},
		{name: "missing ca", args: []string{"--socket", "s", "--url", "u"}, err: "--ca is required"},
		{name: "negative preamble", args: with("--preamble-bytes=-1"), err: "want 0 or more"},
		{name: "unknown fault", args: with("--fault", "nope"), err: "unknown fault"},
		{name: "positional argument", args: with("extra"), err: "unexpected argument"},
		{name: "unknown flag", args: with("--bogus"), err: "bogus"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			o, err := parseArgs(tt.args)
			if tt.err != "" {
				if err == nil || !strings.Contains(err.Error(), tt.err) {
					t.Fatalf("err = %v, want it to contain %q", err, tt.err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if o.preambleBytes != tt.preamble || o.fault != tt.fault {
				t.Fatalf("got preamble %d fault %+v, want %d %+v", o.preambleBytes, o.fault, tt.preamble, tt.fault)
			}
		})
	}
}

func TestMainUsage(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := Main(nil, &stdout, &stderr); code != 2 {
		t.Fatalf("exit %d, want 2", code)
	}
	if !strings.Contains(stderr.String(), usage) {
		t.Fatalf("stderr %q does not hold the usage line", stderr.String())
	}
	if stdout.Len() != 0 {
		t.Fatalf("stdout %q, want nothing", stdout.String())
	}
}

func TestMainBadCA(t *testing.T) {
	ca := filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(ca, []byte("not a certificate\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr bytes.Buffer
	args := []string{"--socket", filepath.Join(t.TempDir(), "s"), "--url", "https://127.0.0.1:1", "--ca", ca}
	if code := Main(args, &stdout, &stderr); code != 1 {
		t.Fatalf("exit %d, want 1", code)
	}
	if !strings.Contains(stderr.String(), "no certificate") {
		t.Fatalf("stderr %q does not name the bad CA file", stderr.String())
	}
	if stdout.Len() != 0 {
		t.Fatalf("stdout %q, want nothing before the socket is up", stdout.String())
	}
}

func TestOneAgentOneTurn(t *testing.T) {
	m := newFakeModel(t, toolThenAnswer("sleep 0.05 && printf '%016d' 0"), nil)
	p := startNull(t, m, "--preamble-bytes", "60000")
	p.openAll(1)
	p.submitAll(1)
	reqs := m.waitRequests(2, 10*time.Second)
	first, second := reqs[0], reqs[1]
	if first.ev.UserText != "agent 0" || len(first.ev.Results) != 0 {
		t.Fatalf("first request: text %q with %d results", first.ev.UserText, len(first.ev.Results))
	}
	if first.ev.Bytes < 60000 {
		t.Fatalf("first request is %d bytes, want at least 60000", first.ev.Bytes)
	}
	if len(second.ev.Results) != 1 {
		t.Fatalf("second request has %d results, want 1", len(second.ev.Results))
	}
	if got := second.ev.Results[0]; got.CallID != "r1-call" || !strings.HasPrefix(got.Output, bashOutput) {
		t.Fatalf("second request result %+v", got)
	}
	if gap := second.arrived.Sub(first.ended); gap < 50*time.Millisecond {
		t.Fatalf("gap %v before the second request, want the 50ms sleep", gap)
	}
	if code := p.finish(); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	if p.stderr.Len() != 0 {
		t.Fatalf("stderr %q, want nothing", p.stderr.String())
	}
}

func TestThreeHundredAgents(t *testing.T) {
	const n = 300
	m := newFakeModel(t, toolThenAnswer("true"), nil)
	p := startNull(t, m)
	p.openAll(n)
	p.submitAll(n)
	reqs := m.waitRequests(2*n, 30*time.Second)
	for a := range n {
		if got := len(requestsFor(reqs, a)); got != 2 {
			t.Fatalf("agent %d: %d requests, want 2", a, got)
		}
	}
	// One connection holds at most 100 streams, so 300 agents at once need more than one.
	if c := m.connections(); c < 2 {
		t.Fatalf("%d connections for %d agents, want at least 2", c, n)
	}
	if code := p.finish(); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	if p.stderr.Len() != 0 {
		t.Fatalf("stderr %q, want nothing", p.stderr.String())
	}
}

// TestAcceptedBeforeModelAnswers checks that the host hears "accepted" while the model still holds
// the request. The order of the writes on the socket cannot be seen from outside, so this is the
// most the test can show.
func TestAcceptedBeforeModelAnswers(t *testing.T) {
	gate := make(chan struct{})
	m := newFakeModel(t, toolThenAnswer("true"), gate)
	p := startNull(t, m)
	p.openAll(1)
	p.submit(0, 0, "agent 0")
	if got := p.next(); got.Type != "accepted" {
		t.Fatalf("got %+v, want accepted", got)
	}
	reqs := m.waitRequests(1, 5*time.Second)
	if !reqs[0].headers.IsZero() {
		t.Fatal("the model answered before the test released it")
	}
	close(gate)
	m.waitRequests(2, 10*time.Second)
	if code := p.finish(); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
}
