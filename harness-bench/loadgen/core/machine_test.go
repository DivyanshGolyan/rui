package core

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

var testProfile = &Profile{
	Name: "rui", Wire: "openai-responses", Users: "rui",
	TLS: true, HTTP2: true, MaxStreams: 100,
	Tools: map[string]Tool{
		"shell": {Name: "bash", Arguments: `{"cmd":${command}}`, ResultContains: "Exit code: 0."},
		"skill": {Name: "skill", Arguments: `{"operation":"invoke"}`},
	},
}

func shellAct(cmd string, sleepNs int64) *Action {
	return &Action{Kind: "shell", SleepNs: sleepNs, Fields: map[string]json.RawMessage{
		"kind":    json.RawMessage(`"shell"`),
		"command": json.RawMessage(`"` + cmd + `"`),
	}}
}

func skillAct(sleepNs int64) *Action {
	return &Action{Kind: "skill", SleepNs: sleepNs, Fields: map[string]json.RawMessage{
		"kind": json.RawMessage(`"skill"`),
	}}
}

func row(agent, turn, call int, offset int64, prompt string, a *Action) Step {
	return Step{Agent: agent, Turn: turn, Call: call, OffsetNs: offset, Prompt: prompt,
		FirstNs: 1, FinishNs: 2, HasFinish: true, ReplyBytes: 5, Action: a}
}

func fixedPlan(agents ...[]Step) *Plan {
	return &Plan{Header: Header{Version: 1, Profile: "rui", Agents: len(agents), Mode: "fixed",
		TurnTimeoutNs: 500, ReplyLine: "reply "}, Agents: agents}
}

func timedPlan(agents ...[]Step) *Plan {
	return &Plan{Header: Header{Version: 1, Profile: "rui", Agents: len(agents), Mode: "timed",
		WarmupNs: 100, WindowNs: 1000, DrainNs: 50, CutoffReplyBytes: 128, TurnTimeoutNs: 500,
		ReplyLine: "reply "}, Agents: agents}
}

func oneTool(a *Action) *Plan {
	return fixedPlan([]Step{row(0, 0, 0, 0, "go", a), row(0, 0, 1, 0, "", nil)})
}

func interleavedPlan() *Plan {
	return fixedPlan(
		[]Step{row(0, 0, 0, 0, "a0", nil), row(0, 1, 0, 0, "a1", nil)},
		[]Step{row(1, 0, 0, 50, "b0", nil)},
	)
}

func firstReply(id string, sleepNs int64) Reply {
	return Reply{Agent: 0, Turn: 0, Call: 0, ResponseID: id,
		Step: row(0, 0, 0, 0, "go", shellAct("ls", sleepNs)), ToolName: "bash", Arguments: `{"cmd":"ls"}`}
}

type stepCase struct {
	name string
	ev   Event
	want []Effect
}

func req(text string, now int64, results ...Result) Request {
	return Request{Ev: Evidence{UserText: text, Results: results}, Now: now}
}

func res(callID, output string) Result {
	return Result{CallID: callID, Output: output}
}

func failed(f Failure) []Effect {
	return []Effect{Fail{f}}
}

func oneAgentStart() []stepCase {
	return []stepCase{
		{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 1000}}},
		{"due", Due{Agent: 0, Now: 1000}, []Effect{Submit{Agent: 0, Turn: 0, Text: "go", DueNs: 1000}}},
	}
}

func runScript(t *testing.T, m *Machine, steps []stepCase) {
	t.Helper()
	for i, s := range steps {
		got := m.Step(s.ev)
		if !reflect.DeepEqual(got, s.want) {
			t.Fatalf("step %d (%s): effects = %+v, want %+v", i, s.name, got, s.want)
		}
	}
}

func TestMachineToolThenAnswerFixed(t *testing.T) {
	plan := oneTool(shellAct("ls", 0))
	m := NewMachine(plan, testProfile)
	second := row(0, 0, 1, 0, "", nil)
	runScript(t, m, []stepCase{
		{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 1000}}},
		{"due", Due{Agent: 0, Now: 1000}, []Effect{Submit{Agent: 0, Turn: 0, Text: "go", DueNs: 1000}}},
		{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
		{"first request", req("go", 1020), []Effect{firstReply("r1", 0)}},
		{"arguments", ArgsWriting{ResponseID: "r1", Now: 1030}, nil},
		{"tool reply sent", Sent{ResponseID: "r1", Now: 1040}, nil},
		{"tool result", req("go", 1050, res("r1-call", "Exit code: 0.")), []Effect{
			Proof{ResponseID: "r1", State: "verified"},
			Reply{Agent: 0, Turn: 0, Call: 1, ResponseID: "r2", Step: second},
		}},
		{"answer sent", Sent{ResponseID: "r2", Now: 1060}, []Effect{Drained{At: 1060}}},
		{"tick after drained", Tick{Now: 1070}, nil},
	})
}

func TestMachineFollowUpAfterArgsBeforeSent(t *testing.T) {
	plan := fixedPlan([]Step{row(0, 0, 0, 0, "go", skillAct(0)), row(0, 0, 1, 0, "", nil)})
	m := NewMachine(plan, testProfile)
	second := row(0, 0, 1, 0, "", nil)
	runScript(t, m, append(oneAgentStart(),
		stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
		stepCase{"first request", req("go", 1020), []Effect{Reply{
			Agent: 0, Turn: 0, Call: 0, ResponseID: "r1", Step: row(0, 0, 0, 0, "go", skillAct(0)),
			ToolName: "skill", Arguments: `{"operation":"invoke"}`}}},
		stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1030}, nil},
		stepCase{"tool result before sent", req("go", 1040, res("r1-call", "ok")), []Effect{
			Proof{ResponseID: "r1", State: "unproven"},
			Reply{Agent: 0, Turn: 0, Call: 1, ResponseID: "r2", Step: second},
		}},
		stepCase{"tool reply sent late", Sent{ResponseID: "r1", Now: 1050}, nil},
		stepCase{"answer sent", Sent{ResponseID: "r2", Now: 1060}, []Effect{Drained{At: 1060}}},
	))
}

func answerBeforeToolSent() []stepCase {
	return append(oneAgentStart(),
		stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
		stepCase{"first request", req("go", 1020), []Effect{firstReply("r1", 0)}},
		stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1030}, nil},
		stepCase{"follow-up before tool sent", req("go", 1040, res("r1-call", "Exit code: 0.")), []Effect{
			Proof{ResponseID: "r1", State: "verified"},
			Reply{Agent: 0, Turn: 0, Call: 1, ResponseID: "r2", Step: row(0, 0, 1, 0, "", nil)},
		}},
		stepCase{"final answer sent first", Sent{ResponseID: "r2", Now: 1050}, nil},
	)
}

func TestMachineFinalAnswerBeforeToolReply(t *testing.T) {
	tests := []struct {
		name  string
		steps []stepCase
	}{
		{"tool sent later drains", append(answerBeforeToolSent(),
			stepCase{"tool reply sent", Sent{ResponseID: "r1", Now: 1060}, []Effect{Drained{At: 1060}}},
			stepCase{"tick", Tick{Now: 1070}, nil},
		)},
		{"tool lost fails, never drains", append(answerBeforeToolSent(),
			stepCase{"tool reply lost", Lost{ResponseID: "r1", Reason: "connection reset"}, failed(Failure{
				Phase: "reply", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Done", Reason: "reply lost: connection reset"})},
			stepCase{"later sent", Sent{ResponseID: "r1", Now: 1060}, nil},
		)},
		{"tool never sent hits deadline", append(answerBeforeToolSent(),
			stepCase{"within timeout", Tick{Now: 1520}, nil},
			stepCase{"past timeout", Tick{Now: 1521}, failed(Failure{
				Phase: "deadline", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Done", Reason: "deadline: reply r1 not sent"})},
		)},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			runScript(t, NewMachine(oneTool(shellAct("ls", 0)), testProfile), tt.steps)
		})
	}
}

func TestMachineDrainIncludesEarlierReplies(t *testing.T) {
	plan := timedPlan(oneTool(shellAct("ls", 0)).Agents[0])
	plan.Header.WarmupNs, plan.Header.WindowNs, plan.Header.DrainNs = 0, 45, 10
	expired := failed(Failure{Phase: "drain", Reason: "drain deadline"})
	for _, tc := range []stepCase{
		{"sent at deadline", Sent{ResponseID: "r1", Now: 1055}, []Effect{Drained{At: 1055}}},
		{"still owed after deadline", Tick{Now: 1056}, expired},
		{"sent too late between ticks", Sent{ResponseID: "r1", Now: 1056}, expired},
	} {
		t.Run(tc.name, func(t *testing.T) {
			runScript(t, NewMachine(plan, testProfile), append(answerBeforeToolSent(),
				stepCase{"at deadline", Tick{Now: 1055}, nil},
				tc,
				stepCase{"later tick", Tick{Now: 1057}, nil},
			))
		})
	}
}

func TestMachineAcceptedAfterFirstRequest(t *testing.T) {
	plan := fixedPlan([]Step{row(0, 0, 0, 0, "go", nil)})
	m := NewMachine(plan, testProfile)
	runScript(t, m, append(oneAgentStart(),
		stepCase{"request first", req("go", 1010), []Effect{Reply{
			Agent: 0, Turn: 0, Call: 0, ResponseID: "r1", Step: row(0, 0, 0, 0, "go", nil)}}},
		stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1020}, nil},
		stepCase{"answer sent", Sent{ResponseID: "r1", Now: 1030}, []Effect{Drained{At: 1030}}},
	))
}

func TestMachineNextTurnSubmittedAtSentTime(t *testing.T) {
	plan := fixedPlan([]Step{row(0, 0, 0, 0, "one", nil), row(0, 1, 0, 0, "two", nil)})
	m := NewMachine(plan, testProfile)
	runScript(t, m, []stepCase{
		{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 1000}}},
		{"due", Due{Agent: 0, Now: 1000}, []Effect{Submit{Agent: 0, Turn: 0, Text: "one", DueNs: 1000}}},
		{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
		{"request", req("one", 1020), []Effect{Reply{
			Agent: 0, Turn: 0, Call: 0, ResponseID: "r1", Step: row(0, 0, 0, 0, "one", nil)}}},
		{"answer sent", Sent{ResponseID: "r1", Now: 1030}, []Effect{
			Submit{Agent: 0, Turn: 1, Text: "two", DueNs: 1030},
		}},
		{"accepted next", Accepted{Agent: 0, Turn: 1, Now: 1040}, nil},
		{"request next", req("two", 1050), []Effect{Reply{
			Agent: 0, Turn: 1, Call: 0, ResponseID: "r2", Step: row(0, 1, 0, 0, "two", nil)}}},
		{"last answer sent", Sent{ResponseID: "r2", Now: 1060}, []Effect{Drained{At: 1060}}},
	})
}

func TestMachineTimedCutoff(t *testing.T) {
	plan := timedPlan(
		[]Step{row(0, 0, 0, 0, "a0", nil), row(0, 1, 0, 0, "a1", nil)},
		[]Step{row(1, 0, 0, 0, "b0", nil), row(1, 1, 0, 0, "b1", nil)},
	)
	m := NewMachine(plan, testProfile)
	runScript(t, m, []stepCase{
		{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 1000}, SubmitAt{Agent: 1, At: 1000}}},
		{"due a", Due{Agent: 0, Now: 1000}, []Effect{Submit{Agent: 0, Turn: 0, Text: "a0", DueNs: 1000}}},
		{"due b", Due{Agent: 1, Now: 1000}, []Effect{Submit{Agent: 1, Turn: 0, Text: "b0", DueNs: 1000}}},
		{"accepted a", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
		{"accepted b", Accepted{Agent: 1, Turn: 0, Now: 1010}, nil},
		{"request a before end", req("a0", 1200), []Effect{Reply{
			Agent: 0, Turn: 0, Call: 0, ResponseID: "r1", Step: row(0, 0, 0, 0, "a0", nil)}}},
		{"request b at end", req("b0", 2100), []Effect{Reply{
			Agent: 1, Turn: 0, Call: 0, ResponseID: "r2", Cutoff: true,
			Step: Step{Agent: 1, Turn: 0, Call: 0, HasFinish: true, ReplyBytes: 128}}}},
		{"a sent after end, rows left", Sent{ResponseID: "r1", Now: 2110}, nil},
		{"b cutoff sent, no row left unserved", Sent{ResponseID: "r2", Now: 2120}, []Effect{Drained{At: 2120}}},
		{"tick", Tick{Now: 2140}, nil},
	})
}

func TestMachineInterleavedAgents(t *testing.T) {
	m := NewMachine(interleavedPlan(), testProfile)
	runScript(t, m, []stepCase{
		{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 1000}, SubmitAt{Agent: 1, At: 1050}}},
		{"due b", Due{Agent: 1, Now: 1050}, []Effect{Submit{Agent: 1, Turn: 0, Text: "b0", DueNs: 1050}}},
		{"due a", Due{Agent: 0, Now: 1000}, []Effect{Submit{Agent: 0, Turn: 0, Text: "a0", DueNs: 1000}}},
		{"request b", req("b0", 1060), []Effect{Reply{
			Agent: 1, Turn: 0, Call: 0, ResponseID: "r1", Step: row(1, 0, 0, 50, "b0", nil)}}},
		{"accepted b", Accepted{Agent: 1, Turn: 0, Now: 1061}, nil},
		{"request a", req("a0", 1070), []Effect{Reply{
			Agent: 0, Turn: 0, Call: 0, ResponseID: "r2", Step: row(0, 0, 0, 0, "a0", nil)}}},
		{"accepted a", Accepted{Agent: 0, Turn: 0, Now: 1080}, nil},
		{"b answer sent, b done", Sent{ResponseID: "r1", Now: 1090}, nil},
		{"a answer sent, next turn", Sent{ResponseID: "r2", Now: 1100}, []Effect{
			Submit{Agent: 0, Turn: 1, Text: "a1", DueNs: 1100},
		}},
		{"accepted a1", Accepted{Agent: 0, Turn: 1, Now: 1110}, nil},
		{"request a1", req("a1", 1120), []Effect{Reply{
			Agent: 0, Turn: 1, Call: 0, ResponseID: "r3", Step: row(0, 1, 0, 0, "a1", nil)}}},
		{"a1 answer sent", Sent{ResponseID: "r3", Now: 1130}, []Effect{Drained{At: 1130}}},
	})
}

func TestMachineCursors(t *testing.T) {
	m := NewMachine(interleavedPlan(), testProfile)
	runScript(t, m, []stepCase{
		{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 1000}, SubmitAt{Agent: 1, At: 1050}}},
		{"due b", Due{Agent: 1, Now: 1050}, []Effect{Submit{Agent: 1, Turn: 0, Text: "b0", DueNs: 1050}}},
		{"due a", Due{Agent: 0, Now: 1000}, []Effect{Submit{Agent: 0, Turn: 0, Text: "a0", DueNs: 1000}}},
		{"request b", req("b0", 1060), []Effect{Reply{
			Agent: 1, Turn: 0, Call: 0, ResponseID: "r1", Step: row(1, 0, 0, 50, "b0", nil)}}},
	})
	want := []Cursor{
		{Agent: 0, Turn: 0, State: "Submit", Owed: "first request, acknowledgement"},
		{Agent: 1, Turn: 0, State: "Streaming", Owed: "acknowledgement, reply r1 sent"},
	}
	list, total := m.Cursors(10)
	if total != 2 || !reflect.DeepEqual(list, want) {
		t.Errorf("Cursors(10) = %+v, %d; want %+v, 2", list, total, want)
	}
	list, total = m.Cursors(1)
	if total != 2 || len(list) != 1 || list[0] != want[0] {
		t.Errorf("Cursors(1) = %+v, %d; want first cursor only, 2", list, total)
	}
}

func TestMachineTimesAndLateStart(t *testing.T) {
	m := NewMachine(timedPlan([]Step{row(0, 0, 0, 1200, "a0", nil)}), testProfile)
	runScript(t, m, []stepCase{
		{"start", Start{Now: 1000}, []Effect{Drained{At: 1000}}},
	})
	start, begin, end := m.Times()
	if start != 1000 || begin != 1100 || end != 2100 {
		t.Errorf("Times = %d, %d, %d; want 1000, 1100, 2100", start, begin, end)
	}
}

func TestMachineFailures(t *testing.T) {
	tests := []struct {
		name  string
		plan  *Plan
		steps []stepCase
	}{
		{"unknown request", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"nope", req("nope", 1010), failed(Failure{Phase: "request", Reason: "unknown request"})},
			stepCase{"later event", Tick{Now: 1020}, nil},
		)},
		{"unexpected request with results", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"results on first request", req("go", 1010, res("x-call", "o")), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, State: "Submit", Reason: "unexpected request"})},
			stepCase{"later event", Tick{Now: 1020}, nil},
		)},
		{"unexpected request before arguments", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"second request", req("go", 1020), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "unexpected request"})},
		)},
		{"tool result missing, no results", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1015}, nil},
			stepCase{"follow-up", req("go", 1020), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "tool result missing"})},
		)},
		{"tool result missing, wrong call id", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1015}, nil},
			stepCase{"follow-up", req("go", 1020, res("r9-call", "Exit code: 0.")), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "tool result missing"})},
		)},
		{"tool result missing, wrong count", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1015}, nil},
			stepCase{"follow-up", req("go", 1020, res("r1-call", "Exit code: 0."), res("r1-call", "x")), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "tool result missing"})},
		)},
		{"tool result failed proof", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1015}, nil},
			stepCase{"follow-up", req("go", 1020, res("r1-call", "boom")), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Explained: true,
				Reason: `tool result failed proof: shell call wanted "Exit code: 0." and got 4 bytes "boom"`})},
		)},
		{"tool result too early", oneTool(shellAct("ls", 500)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 500)}},
			stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1030}, nil},
			stepCase{"follow-up", req("go", 1100, res("r1-call", "Exit code: 0.")), failed(Failure{
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "tool result too early"})},
		)},
		{"submit rejected", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"rejected", Rejected{Agent: 0, Turn: 0, Reason: "full"}, failed(Failure{
				Phase: "submit", Agent: 0, HasAgent: true, State: "Submit", Reason: "submit rejected: full"})},
		)},
		{"deadline in submit", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"within timeout", Tick{Now: 1500}, nil},
			stepCase{"past timeout", Tick{Now: 1501}, failed(Failure{
				Phase: "deadline", Agent: 0, HasAgent: true, State: "Submit", Reason: "deadline: Submit"})},
		)},
		{"drain deadline", timedPlan([]Step{row(0, 0, 0, 1050, "a0", nil)}), []stepCase{
			{"start", Start{Now: 1000}, []Effect{SubmitAt{Agent: 0, At: 2050}}},
			{"within drain", Tick{Now: 2150}, nil},
			{"past drain", Tick{Now: 2151}, failed(Failure{Phase: "drain", Reason: "drain deadline"})},
		}},
		{"plan exhausted before end", timedPlan([]Step{row(0, 0, 0, 0, "go", nil)}), append(oneAgentStart(),
			stepCase{"request", req("go", 1100), []Effect{Reply{
				Agent: 0, Turn: 0, Call: 0, ResponseID: "r1", Step: row(0, 0, 0, 0, "go", nil)}}},
			stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1110}, nil},
			stepCase{"answer sent", Sent{ResponseID: "r1", Now: 1120}, failed(Failure{
				Phase: "plan", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Submit", Reason: "plan exhausted"})},
		)},
		{"reply lost", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"lost", Lost{ResponseID: "r1", Reason: "connection reset"}, failed(Failure{
				Phase: "reply", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "reply lost: connection reset"})},
		)},
		{"internal: event before start", oneTool(shellAct("ls", 0)), []stepCase{
			{"due", Due{Agent: 0, Now: 1000}, failed(Failure{Phase: "internal", Reason: "internal: event before start"})},
			{"start after failure", Start{Now: 1000}, nil},
		}},
		{"internal: start twice", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"start again", Start{Now: 1000}, failed(Failure{Phase: "internal", Reason: "internal: start twice"})},
		)},
		{"internal: agent not in plan", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"due for agent 5", Due{Agent: 5, Now: 1000}, failed(Failure{
				Phase: "internal", Reason: "internal: agent 5 is not in the plan"})},
		)},
		{"internal: due while submitting", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"due again", Due{Agent: 0, Now: 1000}, failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, State: "Submit", Reason: "internal: due while Submit"})},
		)},
		{"internal: accepted turn not submitted", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"accepted turn 3", Accepted{Agent: 0, Turn: 3, Now: 1010}, failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, State: "Submit", Reason: "internal: accepted turn 3 is not being submitted"})},
		)},
		{"internal: turn accepted twice", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
			stepCase{"accepted again", Accepted{Agent: 0, Turn: 0, Now: 1011}, failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, State: "Submit", Reason: "internal: turn accepted twice"})},
		)},
		{"internal: rejected after accepted", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: 1010}, nil},
			stepCase{"rejected late", Rejected{Agent: 0, Turn: 0, Reason: "late"}, failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, State: "Submit", Reason: "internal: rejected turn 0 is not awaiting acceptance"})},
		)},
		{"internal: arguments for unknown response", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"arguments", ArgsWriting{ResponseID: "r9", Now: 1010}, failed(Failure{
				Phase: "internal", Reason: "internal: arguments for unknown response r9"})},
		)},
		{"internal: sent for unknown response", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"sent", Sent{ResponseID: "r9", Now: 1010}, failed(Failure{
				Phase: "internal", Reason: "internal: sent for unknown response r9"})},
		)},
		{"internal: lost unknown response", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"lost", Lost{ResponseID: "r9", Reason: "x"}, failed(Failure{
				Phase: "internal", Reason: "internal: lost unknown response r9"})},
		)},
		{"internal: tool reply sent before arguments", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"sent", Sent{ResponseID: "r1", Now: 1020}, failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming",
				Reason: "internal: tool reply sent before its arguments"})},
		)},
		{"internal: arguments written twice", oneTool(shellAct("ls", 0)), append(oneAgentStart(),
			stepCase{"first request", req("go", 1010), []Effect{firstReply("r1", 0)}},
			stepCase{"arguments", ArgsWriting{ResponseID: "r1", Now: 1015}, nil},
			stepCase{"arguments again", ArgsWriting{ResponseID: "r1", Now: 1016}, failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming",
				Reason: "internal: arguments written for r1 out of turn"})},
		)},
		{"internal: no profile tool for kind", fixedPlan([]Step{row(0, 0, 0, 0, "go", &Action{Kind: "web"})}), append(oneAgentStart(),
			stepCase{"request", req("go", 1010), failed(Failure{
				Phase: "internal", Agent: 0, HasAgent: true, State: "Submit",
				Reason: `internal: no profile tool for kind "web"`})},
		)},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			runScript(t, NewMachine(tt.plan, testProfile), tt.steps)
		})
	}
}

func provenAct(kind, proof string) *Action {
	a := shellAct("ls", 0)
	a.Kind, a.Proof = kind, proof
	return a
}

func TestMachineCallProof(t *testing.T) {
	const static = "Exit code: 0. "
	const failedProof = "tool result failed proof: "
	long := "a" + strings.Repeat("é", 150) + strings.Repeat("z", 100) + strings.Repeat("é", 100) + "b"
	tests := []struct {
		name, kind, proof, output, want, reason string
	}{
		{"both present", "shell", "P-1", static + "P-1", "verified", ""},
		{"proof missing", "shell", "P-1", static + "P-2", "",
			`shell call wanted "P-1" and got 17 bytes "Exit code: 0. P-2"`},
		{"static missing", "shell", "P-1", "P-1", "",
			`shell call wanted "Exit code: 0." and got 3 bytes "P-1"`},
		{"empty output", "shell", "P-1", "", "",
			`shell call wanted "Exit code: 0." and got 0 bytes ""`},
		{"long output cut between runes", "skill", "P-1", long, "",
			`skill call wanted "P-1" and got 602 bytes "a` + strings.Repeat("é", 99) + " [...] " +
				strings.Repeat("é", 99) + `b"`},
		{"output at the excerpt limit", "skill", "P-1", strings.Repeat("x", 400), "",
			`skill call wanted "P-1" and got 400 bytes "` + strings.Repeat("x", 400) + `"`},
		{"proof only", "skill", "P-1", "P-1", "verified", ""},
		{"neither", "skill", "", "anything", "unproven", ""},
		{"content parts", "skill", "a<b/c", `[{"type":"input_text","text":"a\u003cb\/c"}]`, "verified", ""},
		{"content parts plain", "skill", "P-1", `[{"type":"input_text","text":"x P-1 y"}]`, "verified", ""},
		{"content parts without it", "skill", "P-1", `[{"text":"x"}]`, "",
			`skill call wanted "P-1" and got 14 bytes "[{\"text\":\"x\"}]"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			m := NewMachine(oneTool(provenAct(tt.kind, tt.proof)), testProfile)
			m.Step(Start{Now: 1000})
			m.Step(Due{Agent: 0, Now: 1000})
			m.Step(Request{Ev: Evidence{UserText: "go"}, Now: 1010})
			m.Step(ArgsWriting{ResponseID: "r1", Now: 1020})
			got := m.Step(req("go", 1030, res("r1-call", tt.output)))
			if tt.want == "" {
				if f, ok := got[0].(Fail); !ok || f.Reason != failedProof+tt.reason {
					t.Fatalf("effects = %+v, want %q", got, failedProof+tt.reason)
				}
				return
			}
			if p, ok := got[0].(Proof); !ok || p.State != tt.want {
				t.Fatalf("effects = %+v, want proof %q", got, tt.want)
			}
		})
	}
}

func TestMachineToolResultIDsFollowTurnOrder(t *testing.T) {
	plan := fixedPlan(
		[]Step{row(0, 0, 0, 0, "a", provenAct("skill", "P-1")), row(0, 0, 1, 0, "", provenAct("skill", "P-2")),
			row(0, 0, 2, 0, "", provenAct("skill", "P-3")), row(0, 0, 3, 0, "", nil)},
		[]Step{row(1, 0, 0, 0, "b", skillAct(0)), row(1, 0, 1, 0, "", nil)},
	)
	first, second, third := res("r1-call", ""), res("r3-call", ""), res("r4-call", "P-3")
	verified := []Effect{Proof{ResponseID: "r4", State: "verified"},
		Reply{Agent: 0, Turn: 0, Call: 3, ResponseID: "r5", Step: plan.Agents[0][3]}}
	missing := failed(Failure{Phase: "request", Agent: 0, HasAgent: true, Call: 2,
		ResponseID: "r4", State: "Streaming", Reason: "tool result missing"})
	for _, tt := range []struct {
		name    string
		results []Result
		want    []Effect
	}{
		{"issued order", []Result{first, second, third}, verified},
		{"duplicate latest", []Result{first, third, third}, missing},
		{"earlier results reversed", []Result{second, first, third}, missing},
		{"invented first ID", []Result{res("r99-call", ""), second, third}, missing},
		{"other agent", []Result{first, res("r2-call", ""), third}, missing},
		{"missing first", []Result{second, third}, missing},
	} {
		t.Run(tt.name, func(t *testing.T) {
			m := NewMachine(plan, testProfile)
			m.Step(Start{Now: 1})
			m.Step(Due{Agent: 0, Now: 2})
			m.Step(Due{Agent: 1, Now: 3})
			m.Step(req("a", 4))
			m.Step(ArgsWriting{ResponseID: "r1", Now: 5})
			m.Step(req("b", 6))
			m.Step(req("a", 7, res("r1-call", "P-1")))
			m.Step(ArgsWriting{ResponseID: "r3", Now: 8})
			m.Step(Sent{ResponseID: "r3", Now: 9})
			m.Step(req("a", 10, first, res("r3-call", "P-2")))
			m.Step(ArgsWriting{ResponseID: "r4", Now: 11})
			got := m.Step(req("a", 12, tt.results...))
			if !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("effects = %+v, want %+v", got, tt.want)
			}
		})
	}
}

func TestMachineProofOnlyInOwedResult(t *testing.T) {
	plan := fixedPlan([]Step{row(0, 0, 0, 0, "go", provenAct("skill", "P-1")),
		row(0, 0, 1, 0, "", provenAct("skill", "P-2")), row(0, 0, 2, 0, "", nil)})
	m := NewMachine(plan, testProfile)
	m.Step(Start{Now: 1000})
	m.Step(Due{Agent: 0, Now: 1000})
	m.Step(Request{Ev: Evidence{UserText: "go"}, Now: 1010})
	m.Step(ArgsWriting{ResponseID: "r1", Now: 1020})
	m.Step(req("go", 1030, res("r1-call", "P-1")))
	m.Step(ArgsWriting{ResponseID: "r2", Now: 1040})
	got := m.Step(req("go", 1050, res("r1-call", "P-1 P-2"), res("r2-call", "none")))
	want := `tool result failed proof: skill call wanted "P-2" and got 4 bytes "none"`
	if f, ok := got[0].(Fail); !ok || f.Reason != want {
		t.Fatalf("effects = %+v, want %q", got, want)
	}
}

func historyRow(agent, turn int, prompt string) Step {
	s := row(agent, turn, 0, 0, prompt, nil)
	s.History = true
	return s
}

func historyPlan(parallel int) *Plan {
	p := timedPlan(
		[]Step{historyRow(0, 0, "a0"), historyRow(0, 1, "a1"), row(0, 2, 0, 30, "a2", nil), row(0, 3, 0, 0, "a3", nil)},
		[]Step{row(1, 0, 0, 40, "b0", nil), row(1, 1, 0, 0, "b1", nil)},
		[]Step{historyRow(2, 0, "c0"), row(2, 1, 0, 50, "c1", nil), row(2, 2, 0, 0, "c2", nil)},
	)
	p.Header.Version, p.Header.HistoryTurnsParallel = 2, parallel
	return p
}

func playTurn(m *Machine, agent, turn int, prompt string, now int64) []Effect {
	m.Step(Accepted{Agent: agent, Turn: turn, Now: now})
	got := m.Step(Request{Ev: Evidence{UserText: prompt}, Now: now})
	reply, ok := got[0].(Reply)
	if !ok || reply.Cutoff {
		return got
	}
	return m.Step(Sent{ResponseID: reply.ResponseID, Now: now + 1})
}

func TestMachineSeedsHistoryBeforeStart(t *testing.T) {
	submit := func(agent, turn int, text string, due int64) Submit {
		return Submit{Agent: agent, Turn: turn, Text: text, DueNs: due, History: true}
	}
	tests := []struct {
		parallel int
		seed     []Effect
		turns    []stepCase
	}{
		{1, []Effect{submit(0, 0, "a0", 5000)}, []stepCase{
			{"a0", nil, []Effect{submit(0, 1, "a1", 5101)}},
			{"a1", nil, []Effect{submit(2, 0, "c0", 5201)}},
			{"c0", nil, []Effect{Seeded{}}},
		}},
		{2, []Effect{submit(0, 0, "a0", 5000), submit(2, 0, "c0", 5000)}, []stepCase{
			{"a0", nil, []Effect{submit(0, 1, "a1", 5101)}},
			{"c0", nil, nil},
			{"a1", nil, []Effect{Seeded{}}},
		}},
	}
	turnOf := map[string][2]int{"a0": {0, 0}, "a1": {0, 1}, "c0": {2, 0}}
	for _, tt := range tests {
		m := NewMachine(historyPlan(tt.parallel), testProfile)
		if got := m.Step(Seed{Now: 5000}); !reflect.DeepEqual(got, tt.seed) {
			t.Fatalf("parallel %d seed = %+v, want %+v", tt.parallel, got, tt.seed)
		}
		for i, s := range tt.turns {
			at := turnOf[s.name]
			got := playTurn(m, at[0], at[1], s.name, int64(5100+100*i))
			if !reflect.DeepEqual(got, s.want) {
				t.Fatalf("parallel %d turn %s = %+v, want %+v", tt.parallel, s.name, got, s.want)
			}
		}
		want := []Effect{SubmitAt{Agent: 0, At: 9030}, SubmitAt{Agent: 1, At: 9040}, SubmitAt{Agent: 2, At: 9050}}
		if got := m.Step(Start{Now: 9000}); !reflect.DeepEqual(got, want) {
			t.Fatalf("start = %+v, want %+v", got, want)
		}
		wantSubmit := []Effect{Submit{Agent: 0, Turn: 2, Text: "a2", DueNs: 9030}}
		if got := m.Step(Due{Agent: 0, Now: 9030}); !reflect.DeepEqual(got, wantSubmit) {
			t.Fatalf("due = %+v, want %+v", got, wantSubmit)
		}
	}
}

func TestMachineHistoryDeadline(t *testing.T) {
	m := NewMachine(historyPlan(1), testProfile)
	m.Step(Seed{Now: 5000})
	if got := m.Step(Tick{Now: 5500}); got != nil {
		t.Fatalf("within the turn timeout: %+v", got)
	}
	got := m.Step(Tick{Now: 5501})
	f, ok := got[0].(Fail)
	if !ok || f.Phase != "deadline" || f.Agent != 0 || f.State != "Submit" {
		t.Fatalf("effects = %+v, want agent 0 past its deadline", got)
	}
}

func TestMachineStartNeedsHistory(t *testing.T) {
	m := NewMachine(historyPlan(1), testProfile)
	if _, ok := m.Step(Start{Now: 1})[0].(Fail); !ok {
		t.Fatal("start before the history did not fail")
	}
}

var lineProfile = &Profile{
	Name: "null", Wire: "openai-responses", Users: "line",
	TLS: true, HTTP2: true, MaxStreams: 100, Tools: testProfile.Tools,
}

func settlePlan() *Plan {
	p := fixedPlan([]Step{row(0, 0, 0, 0, "one", nil), row(0, 1, 0, 0, "two", nil)})
	p.Header.Version, p.Header.HistoryTurnsParallel = 2, 1
	return p
}

func settling(t *testing.T) *Machine {
	t.Helper()
	m := NewMachine(settlePlan(), lineProfile)
	m.Step(Start{Now: 1000})
	m.Step(Due{Agent: 0, Now: 1000})
	return m
}

func TestMachineTurnEndsAtSettlement(t *testing.T) {
	request := stepCase{"request", req("one", 1010), []Effect{Reply{
		Agent: 0, Turn: 0, Call: 0, ResponseID: "r1", Step: row(0, 0, 0, 0, "one", nil)}}}
	accepted := func(at int64, want ...Effect) stepCase {
		return stepCase{"accepted", Accepted{Agent: 0, Turn: 0, Now: at}, want}
	}
	sent := func(at int64, want ...Effect) stepCase {
		return stepCase{"sent", Sent{ResponseID: "r1", Now: at}, want}
	}
	settled := func(at int64, want ...Effect) stepCase {
		return stepCase{"settled", Settled{Agent: 0, Turn: 0, Now: at}, want}
	}
	next := func(due int64) Effect { return Submit{Agent: 0, Turn: 1, Text: "two", DueNs: due} }
	tests := []struct {
		name  string
		steps []stepCase
	}{
		{"settled last", []stepCase{request, accepted(1011), sent(1020), settled(1030, next(1030))}},
		{"settled seen before the flush returned", []stepCase{request, accepted(1011), settled(1019), sent(1020, next(1020))}},
		{"accepted reported last", []stepCase{request, sent(1020), settled(1030), accepted(1025, next(1030))}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			runScript(t, settling(t), tt.steps)
		})
	}
}

func TestMachineDrainChecksEachTurnCompletion(t *testing.T) {
	const stop = 4800 * ms
	const limit = stop + 50*ms
	accepted := Accepted{Turn: 1, Now: stop + 1}
	sent := Sent{ResponseID: "r2", Now: limit}
	settled := Settled{Turn: 1, Now: limit}
	expired := Fail{Failure{Phase: "drain", Reason: "drain deadline"}}
	for _, tc := range []struct {
		name       string
		before     []Event
		completion Event
		want       Effect
	}{
		{"send before acceptance", nil, Sent{ResponseID: "r2", Now: limit + 1}, expired},
		{"settlement before acceptance", []Event{sent}, Settled{Turn: 1, Now: limit + 1}, expired},
		{"settlement before send", nil, Settled{Turn: 1, Now: limit + 1}, expired},
		{"acceptance before send", nil, Accepted{Turn: 1, Now: limit + 1}, expired},
		{"accepted last at limit", []Event{sent, settled}, Accepted{Turn: 1, Now: limit}, Drained{At: limit}},
		{"send last at limit", []Event{settled, accepted}, sent, Drained{At: limit}},
		{"settlement last at limit", []Event{accepted, sent}, settled, Drained{At: limit}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := joinedAgent(t, 0)
			r.m.Step(Tick{Now: 2600 * ms})
			r.expect(Stop{Now: stop})
			r.request("a1", stop)
			for _, ev := range tc.before {
				r.expect(ev)
			}
			r.expect(tc.completion, tc.want)
		})
	}
}

func TestMachineSettlementFailures(t *testing.T) {
	answer := []Event{Accepted{Agent: 0, Turn: 0, Now: 1005}, req("one", 1010), Sent{ResponseID: "r1", Now: 1020}}
	settled := Settled{Agent: 0, Turn: 0, Now: 1030}
	tests := []struct {
		name   string
		events []Event
		phase  string
		state  string
		reason string
	}{
		{"before the answer", []Event{Accepted{Agent: 0, Turn: 0, Now: 1005}, settled},
			"settle", "Submit", "harness settled turn 0 of agent 0 before the model's final answer"},
		{"twice", append([]Event{req("one", 1010)}, Sent{ResponseID: "r1", Now: 1020}, settled, settled),
			"settle", "Settling", "harness settled turn 0 of agent 0 twice"},
		{"other turn", append(answer, Settled{Agent: 0, Turn: 1, Now: 1030}),
			"settle", "Settling", "harness settled turn 1 of agent 0 which is not in progress"},
		{"client error", append(answer, Settled{Agent: 0, Turn: 0, Err: "harness settled turn 0 of agent 0 as failed: x"}),
			"settle", "Settling", "harness settled turn 0 of agent 0 as failed: x"},
		{"never", append(answer, Tick{Now: 1521}), "deadline", "Settling", "deadline: Settling"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			m := settling(t)
			var got []Effect
			for _, ev := range tt.events {
				got = m.Step(ev)
			}
			f, ok := got[0].(Fail)
			if !ok || f.Phase != tt.phase || f.State != tt.state || f.Reason != tt.reason || f.Agent != 0 {
				t.Fatalf("effects = %+v, want %s %s %q", got, tt.phase, tt.state, tt.reason)
			}
		})
	}
}

func TestMachineDrainNeedsSettlement(t *testing.T) {
	m := settling(t)
	m.Step(Accepted{Agent: 0, Turn: 0, Now: 1005})
	m.Step(req("one", 1010))
	m.Step(Sent{ResponseID: "r1", Now: 1020})
	m.Step(Settled{Agent: 0, Turn: 0, Now: 1030})
	m.Step(Accepted{Agent: 0, Turn: 1, Now: 1035})
	m.Step(req("two", 1040))
	if got := m.Step(Sent{ResponseID: "r2", Now: 1050}); got != nil {
		t.Fatalf("answer alone = %+v, want nothing", got)
	}
	if list, _ := m.Cursors(1); list[0].State != "Settling" || list[0].Owed != "settlement" {
		t.Fatalf("cursor = %+v", list[0])
	}
	want := []Effect{Drained{At: 1060}}
	if got := m.Step(Settled{Agent: 0, Turn: 1, Now: 1060}); !reflect.DeepEqual(got, want) {
		t.Fatalf("settled = %+v, want %+v", got, want)
	}
}
