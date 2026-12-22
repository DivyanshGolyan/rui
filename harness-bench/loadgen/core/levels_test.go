package core

import (
	"reflect"
	"testing"
)

func TestIdealCalls(t *testing.T) {
	answer := Step{FinishNs: 100, HasFinish: true}
	tool := Step{FinishNs: 100, HasFinish: true, Action: &Action{SleepNs: 50}}
	rows := [][]Step{{tool, answer, answer, tool, answer, answer}}
	const begin, end = 1000, 1600
	tests := []struct {
		name  string
		agent AgentAt
		want  int
	}{
		{"mid-reply to a tool call", AgentAt{Next: 1, At: 1040, InFlight: true}, 5},
		{"mid-reply ending after the window", AgentAt{Next: 1, At: 1600, InFlight: true}, 0},
		{"mid-pause", AgentAt{Next: 1, At: 1030}, 5},
		{"already late", AgentAt{Next: 1, At: 200}, 5},
		{"waiting for settlement", AgentAt{Next: 2}, 4},
		{"next turn starts at once after the final reply", AgentAt{Next: 2, At: 1350, InFlight: true}, 3},
		{"offset in the future", AgentAt{Next: 0, At: 1400}, 1},
		{"reply ending at end_ns is outside", AgentAt{Next: 0, At: 1500}, 0},
		{"rows run out", AgentAt{Next: 5}, 1},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := IdealCalls([]AgentAt{tt.agent}, rows, begin, end); got != tt.want {
				t.Errorf("IdealCalls = %d, want %d", got, tt.want)
			}
		})
	}
}

const ms = 1_000_000

func levelPlan(minCalls int) *Plan {
	agent := func(i int, name string) []Step {
		rows := []Step{historyRow(i, 0, name+"0")}
		rows[0].FinishNs = 400 * ms
		for turn := 1; turn < 9; turn++ {
			s := row(i, turn, 0, 0, name+string(rune('0'+turn)), nil)
			s.FinishNs = 400 * ms
			rows = append(rows, s)
		}
		rows[1].OffsetNs = 30 * ms
		return rows
	}
	return &Plan{Header: Header{Version: 2, Profile: "null", Agents: 2, Mode: "levels", Levels: []int{1, 2},
		SettleNs: 100 * ms, WindowNs: 1000 * ms, MaxWindowNs: 5000 * ms, MinCalls: minCalls, DrainNs: 50 * ms,
		CutoffReplyBytes: 128, TurnTimeoutNs: 100000 * ms, HistoryTurnsParallel: 1},
		Agents: [][]Step{agent(0, "a"), agent(1, "b")}}
}

type levelRun struct {
	t *testing.T
	m *Machine
}

func (r levelRun) expect(ev Event, want ...Effect) {
	r.t.Helper()
	if got := r.m.Step(ev); !reflect.DeepEqual(got, want) {
		r.t.Fatalf("%T%+v: effects = %+v, want %+v", ev, ev, got, want)
	}
}

func (r levelRun) request(prompt string, now int64) Reply {
	r.t.Helper()
	got := r.m.Step(req(prompt, now))
	reply, ok := got[len(got)-1].(Reply)
	if !ok {
		r.t.Fatalf("request %s: %+v", prompt, got)
	}
	return reply
}

func (r levelRun) turn(agent, turn int, prompt string, now int64) []Effect {
	r.t.Helper()
	r.m.Step(Accepted{Agent: agent, Turn: turn, Now: now})
	reply := r.request(prompt, now)
	sent := now + reply.Step.FinishNs
	effs := r.m.Step(Sent{ResponseID: reply.ResponseID, Now: sent})
	return append(effs, r.m.Step(Settled{Agent: agent, Turn: turn, Now: sent})...)
}

func joinedAgent(t *testing.T, minCalls int) levelRun {
	t.Helper()
	r := levelRun{t, NewMachine(levelPlan(minCalls), lineProfile)}
	r.expect(Start{Now: 1000 * ms}, Open{Level: 0, From: 0, To: 1})
	r.expect(Opened{Now: 1000 * ms}, Submit{Agent: 0, Turn: 0, Text: "a0", DueNs: 1000 * ms, History: true})
	want := []Effect{SubmitAt{Agent: 0, At: 1430 * ms}}
	if got := r.turn(0, 0, "a0", 1000*ms); !reflect.DeepEqual(got, want) {
		t.Fatalf("history: %+v, want %+v", got, want)
	}
	r.expect(Due{Agent: 0, Now: 1430 * ms}, Submit{Agent: 0, Turn: 1, Text: "a1", DueNs: 1430 * ms})
	return r
}

func TestMachineLevels(t *testing.T) {
	r := joinedAgent(t, 2)
	r.m.Step(Accepted{Agent: 0, Turn: 1, Now: 1430 * ms})
	first := r.request("a1", 1430*ms)
	r.expect(Tick{Now: 1499 * ms})
	r.expect(Tick{Now: 1500 * ms}, Measuring{Level: 0, BeginNs: 1500 * ms})
	r.m.Step(Sent{ResponseID: first.ResponseID, Now: 1830 * ms})
	r.m.Step(Settled{Agent: 0, Turn: 1, Now: 1830 * ms})
	r.turn(0, 2, "a2", 1830*ms)
	got := r.turn(0, 3, "a3", 2230*ms)
	measured := Measured{Level: 0, Agents: 1, BeginNs: 1500 * ms, EndNs: 2500 * ms, IdealCalls: 2}
	if len(got) == 0 || !reflect.DeepEqual(got[0], measured) {
		t.Fatalf("third reply: %+v, want first %+v", got, measured)
	}

	r.expect(Repeat{Now: 2700 * ms})
	r.expect(Tick{Now: 2800 * ms}, Measuring{Level: 0, BeginNs: 2800 * ms})
	r.expect(Tick{Now: 8000 * ms}, Measured{Level: 0, Repeat: 1, Agents: 1, BeginNs: 2800 * ms, EndNs: 7800 * ms, IdealCalls: 5})
}

func TestMachineLevelsJoinStopAndDrain(t *testing.T) {
	r := joinedAgent(t, 1)
	r.m.Step(Accepted{Agent: 0, Turn: 1, Now: 1430 * ms})
	first := r.request("a1", 1430*ms)
	r.expect(Tick{Now: 1500 * ms}, Measuring{Level: 0, BeginNs: 1500 * ms})
	r.m.Step(Sent{ResponseID: first.ResponseID, Now: 1830 * ms})
	r.expect(Settled{Agent: 0, Turn: 1, Now: 1830 * ms}, Submit{Agent: 0, Turn: 2, Text: "a2", DueNs: 1830 * ms})
	r.expect(Tick{Now: 2550 * ms}, Measured{Level: 0, Agents: 1, BeginNs: 1500 * ms, EndNs: 2500 * ms, IdealCalls: 2})

	r.expect(Next{Now: 2600 * ms}, Open{Level: 1, From: 1, To: 2})
	r.expect(Opened{Now: 2600 * ms}, Submit{Agent: 1, Turn: 0, Text: "b0", DueNs: 2600 * ms, History: true})
	want := []Effect{SubmitAt{Agent: 1, At: 3030 * ms}}
	if got := r.turn(1, 0, "b0", 2600*ms); !reflect.DeepEqual(got, want) {
		t.Fatalf("join: %+v, want %+v", got, want)
	}
	r.expect(Tick{Now: 3100 * ms}, Measuring{Level: 1, BeginNs: 3100 * ms})
	r.expect(Tick{Now: 4150 * ms})
	got := r.turn(0, 2, "a2", 4300*ms)
	if m, ok := got[0].(Measured); !ok || m.EndNs != 4700*ms+1 || m.Agents != 2 {
		t.Fatalf("late min_calls: %+v", got)
	}

	r.expect(Stop{Now: 4800 * ms})
	r.expect(Due{Agent: 1, Now: 4800 * ms})
	r.m.Step(Accepted{Agent: 0, Turn: 3, Now: 4800 * ms})
	cut := r.request("a3", 4800*ms)
	if !cut.Cutoff {
		t.Fatalf("after stop: %+v", cut)
	}
	r.m.Step(Sent{ResponseID: cut.ResponseID, Now: 4800 * ms})
	r.expect(Settled{Agent: 0, Turn: 3, Now: 4800*ms + 1}, Drained{At: 4800*ms + 1})
}

func TestMachineLevelsRefuses(t *testing.T) {
	tests := []struct {
		name, phase string
		ev          Event
	}{
		{"next before measured", "runner", Next{Now: 1400 * ms}},
		{"repeat before measured", "runner", Repeat{Now: 1400 * ms}},
		{"stop before measured", "runner", Stop{Now: 1400 * ms}},
	}
	for _, tt := range tests {
		got := joinedAgent(t, 1).m.Step(tt.ev)
		if f, ok := got[0].(Fail); !ok || f.Phase != tt.phase {
			t.Errorf("%s: %+v", tt.name, got)
		}
	}
}

func TestMachineLevelsPlanExhausted(t *testing.T) {
	plan := levelPlan(1)
	plan.Agents[0] = plan.Agents[0][:2]
	r := levelRun{t, NewMachine(plan, lineProfile)}
	r.m.Step(Start{Now: 1000 * ms})
	r.m.Step(Opened{Now: 1000 * ms})
	r.turn(0, 0, "a0", 1000*ms)
	r.m.Step(Due{Agent: 0, Now: 1430 * ms})
	got := r.turn(0, 1, "a1", 1430*ms)
	if f, ok := got[len(got)-1].(Fail); !ok || f.Phase != "plan" {
		t.Fatalf("effects = %+v, want a plan failure", got)
	}
}
