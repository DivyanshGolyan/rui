package null

import (
	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
	"testing"
	"time"
)

func TestParseFault(t *testing.T) {
	tests := []struct {
		in      string
		want    fault
		wantErr bool
	}{
		{in: "", want: fault{}},
		{in: "retry", want: fault{name: "retry", agent: -1}},
		{in: "stall-reader=3", want: fault{name: "stall-reader", agent: 3}},
		{in: "retry=x", wantErr: true},
		{in: "retry=-1", wantErr: true},
		{in: "nope", wantErr: true},
	}
	for _, tc := range tests {
		got, err := parseFault(tc.in)
		if (err != nil) != tc.wantErr {
			t.Fatalf("parseFault(%q) error %v, want error %v", tc.in, err, tc.wantErr)
		}
		if got != tc.want {
			t.Fatalf("parseFault(%q) = %+v, want %+v", tc.in, got, tc.want)
		}
	}
}

func TestSkipResultID(t *testing.T) {
	m := newFakeModel(t, toolThenAnswer("true"), nil)
	p := startNull(t, m, "--fault", "skip-result-id")
	p.openAll(1)
	p.submitAll(1)
	reqs := m.waitRequests(2, 10*time.Second)
	if len(reqs[1].ev.Results) != 1 {
		t.Fatalf("second request has %d results, want 1", len(reqs[1].ev.Results))
	}
	if got := reqs[1].ev.Results[0].CallID; got != "wrong" {
		t.Fatalf("result call id %q, want \"wrong\"", got)
	}
	if code := p.finish(); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
}

func TestSleepGap(t *testing.T) {
	tests := []struct {
		name  string
		extra []string
		slept bool
	}{
		{name: "sleeps for the command", slept: true},
		{name: "early result skips the sleep", extra: []string{"--fault", "early-result"}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			m := newFakeModel(t, toolThenAnswer("sleep 0.5 && true"), nil)
			p := startNull(t, m, tc.extra...)
			p.openAll(1)
			p.submitAll(1)
			reqs := m.waitRequests(2, 10*time.Second)
			gap := reqs[1].arrived.Sub(reqs[0].ended)
			if tc.slept && gap < 500*time.Millisecond {
				t.Fatalf("gap %v before the second request, want at least 500ms", gap)
			}
			if !tc.slept && gap >= 300*time.Millisecond {
				t.Fatalf("gap %v before the second request, want under 300ms", gap)
			}
			if code := p.finish(); code != 0 {
				t.Fatalf("exit %d, want 0", code)
			}
		})
	}
}

func TestRetry(t *testing.T) {
	tests := []struct {
		name     string
		extra    []string
		perAgent int
	}{
		{name: "no retry", perAgent: 2},
		{name: "retry resends the first exchange", extra: []string{"--fault", "retry"}, perAgent: 3},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			m := newFakeModel(t, toolThenAnswer("true"), nil)
			p := startNull(t, m, tc.extra...)
			p.openAll(2)
			p.submitAll(2)
			m.waitRequests(2*tc.perAgent, 10*time.Second)
			if code := p.finish(); code != 0 {
				t.Fatalf("exit %d, want 0", code)
			}
			reqs := m.requests()
			if len(reqs) != 2*tc.perAgent {
				t.Fatalf("%d requests, want %d", len(reqs), 2*tc.perAgent)
			}
			for a := range 2 {
				if got := len(requestsFor(reqs, a)); got != tc.perAgent {
					t.Fatalf("agent %d: %d requests, want %d", a, got, tc.perAgent)
				}
			}
		})
	}
}

func TestStallReader(t *testing.T) {
	saved := stallDuration
	stallDuration = 300 * time.Millisecond
	t.Cleanup(func() { stallDuration = saved })

	m := newFakeModel(t, toolThenAnswer("true"), nil)
	p := startNull(t, m, "--fault", "stall-reader=0")
	p.openAll(2)
	p.submitAll(2)
	m.waitRequests(4, 10*time.Second)
	if code := p.finish(); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	reqs := m.requests()
	stalled := requestsFor(reqs, 0)
	if gap := stalled[1].arrived.Sub(stalled[0].headers); gap < 300*time.Millisecond {
		t.Fatalf("agent 0 gap %v after the headers, want at least 300ms", gap)
	}
	free := requestsFor(reqs, 1)
	if gap := free[1].arrived.Sub(free[0].headers); gap >= 150*time.Millisecond {
		t.Fatalf("agent 1 gap %v after the headers, want under 150ms", gap)
	}
}

func TestDropAgent(t *testing.T) {
	m := newFakeModel(t, toolThenAnswer("true"), nil)
	p := startNull(t, m, "--fault", "drop-agent=1")
	p.openAll(2)
	p.submitAll(2)
	m.waitRequests(2, 10*time.Second)
	time.Sleep(300 * time.Millisecond)
	if code := p.finish(); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	reqs := m.requests()
	if len(reqs) != 2 {
		t.Fatalf("%d requests, want 2 from agent 0 only", len(reqs))
	}
	if got := len(requestsFor(reqs, 1)); got != 0 {
		t.Fatalf("dropped agent 1 made %d requests, want 0", got)
	}
}

func TestSettledLines(t *testing.T) {
	tests := []struct {
		name   string
		extra  []string
		status string
		reason string
	}{
		{name: "without --settle"},
		{name: "done", extra: []string{"--settle"}, status: "done"},
		{name: "settle-failed", extra: []string{"--settle", "--fault", "settle-failed"}, status: "failed", reason: "settle-failed fault"},
		{name: "no-settle", extra: []string{"--settle", "--fault", "no-settle"}},
		{name: "a failed turn", extra: []string{"--settle"}, status: "failed", reason: "tool read needs --work-dir"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			answer := toolThenAnswer("true")
			if tc.name == "a failed turn" {
				answer = func(_ core.Evidence, id string) codec.Reply {
					return codec.Reply{ResponseID: id, ToolName: "read", Arguments: `{"path":"f"}`}
				}
			}
			m := newFakeModel(t, answer, nil)
			p := startNull(t, m, tc.extra...)
			p.openAll(1)
			p.submit(0, 0, "agent 0")
			if got := p.next(); got.Type != "accepted" {
				t.Fatalf("got %+v, want accepted", got)
			}
			if tc.status != "" {
				if got := p.next(); got.Type != "settled" || got.Status != tc.status || got.Reason != tc.reason {
					t.Fatalf("got %+v, want settled %s %q", got, tc.status, tc.reason)
				}
			} else {
				m.waitRequests(2, 10*time.Second)
				time.Sleep(200 * time.Millisecond)
				p.silent()
			}
			if code := p.finish(); code != 0 {
				t.Fatalf("exit %d, want 0", code)
			}
		})
	}
}
