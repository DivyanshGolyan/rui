package run

import (
	"slices"
	"strings"
	"testing"
)

func TestAssessSeparatesGeneratorLatenessFromSubmitWait(t *testing.T) {
	const due = int64(1e9)
	cases := []struct {
		name        string
		readyLate   int64
		queued      int64
		verdict     string
		reason      string
		queuedP99Ns int64
	}{
		{"submit waits for a slot, ready on time", 0, 1506321732, "valid", "", 1506321732},
		{"ready exactly at the limit", 5e6, 0, "valid", "", 0},
		{"generator releases late", 6e6, 0, "invalid", "release_late_p99 6000000ns exceeds 5000000ns", 0},
		{"generator releases late and submit waits", 6e6, 1e9, "invalid", "release_late_p99 6000000ns exceeds 5000000ns", 1e9},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var users []*userRow
			for agent := range 1000 {
				ready := due + tc.readyLate
				users = append(users, &userRow{Agent: agent, DueNs: due, ReadyNs: ready, SubmittedNs: ready + tc.queued})
			}
			h := assess(nil, users, &sampler{})
			if h.Verdict != tc.verdict {
				t.Fatalf("verdict = %q with reasons %v, want %q", h.Verdict, h.Reasons, tc.verdict)
			}
			switch {
			case tc.reason == "" && len(h.Reasons) != 0:
				t.Errorf("reasons = %v, want none", h.Reasons)
			case tc.reason != "" && !slices.ContainsFunc(h.Reasons, func(s string) bool { return strings.Contains(s, tc.reason) }):
				t.Errorf("reasons = %v, want one containing %q", h.Reasons, tc.reason)
			}
			if h.Measured.SubmitQueuedP99Ns != tc.queuedP99Ns {
				t.Errorf("submit_queued_p99_ns = %d, want %d", h.Measured.SubmitQueuedP99Ns, tc.queuedP99Ns)
			}
		})
	}
}
