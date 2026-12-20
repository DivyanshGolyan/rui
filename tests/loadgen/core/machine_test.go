package core

import (
	"encoding/json"
	"reflect"
	"testing"
)

var testProfile = &Profile{
	Name: "rui", Wire: "openai-responses", Route: "/responses", Users: "rui",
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
				Phase: "request", Agent: 0, HasAgent: true, ResponseID: "r1", State: "Streaming", Reason: "tool result failed proof"})},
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
