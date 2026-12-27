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
			h := assess(nil, users, &sampler{}, timingLimits)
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

func TestAssessIgnoresUnfinishedRows(t *testing.T) {
	calls := []*callRow{{}}
	users := []*userRow{{DueNs: 1e9}, {DueNs: 2e9, ReadyNs: 2e9}}
	h := assess(calls, users, &sampler{}, timingLimits)
	if h.Verdict != "valid" || h.Measured != (measuredOut{}) {
		t.Fatalf("health = %+v, want unfinished intervals left out", h)
	}
}

func TestAssessIgnoresHistory(t *testing.T) {
	const late = int64(1e9)
	calls := []*callRow{{History: true, dispatchNs: late, timing: timing{SelfLateNs: late, BlockedNs: late}}}
	users := []*userRow{{History: true, ReadyNs: late, SubmittedNs: 2 * late}}
	h := assess(calls, users, &sampler{}, timingLimits)
	if h.Verdict != "valid" || h.Measured != (measuredOut{}) {
		t.Fatalf("health = %+v, want history left out", h)
	}
}

func TestALateGeneratorIsStillGoodEnoughForABreakingPoint(t *testing.T) {
	tests := []struct {
		late           int64
		valid, precise bool
	}{
		{4e6, true, true},
		{7e6, true, false},
		{60e6, false, false},
	}
	for _, c := range tests {
		h := assess([]*callRow{{timing: timing{ReceivedNs: 1, SelfLateNs: c.late}}}, nil, &sampler{}, breakingLimits)
		if (h.Verdict == "valid") != c.valid || h.Precise != c.precise {
			t.Errorf("%d ns late: verdict %s, precise %v", c.late, h.Verdict, h.Precise)
		}
	}
}
