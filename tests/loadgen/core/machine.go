package core

import (
	"fmt"
	"strings"
)

// Evidence is what one complete model request proved (contract section 3).
type Evidence struct {
	UserText string
	Results  []Result
	Bytes    int
}

// Result is one function_call_output of a request: its call id and output.
type Result struct {
	CallID, Output string
}

// Event is an input to the Machine. Times are CLOCK_MONOTONIC nanoseconds.
type Event interface{ isEvent() }

type (
	// Start says the runner has said go.
	Start struct{ Now int64 }
	// Due says the timer asked for by SubmitAt has fired.
	Due struct {
		Agent int
		Now   int64
	}
	// Accepted says the harness acknowledged the turn's user message.
	Accepted struct {
		Agent, Turn int
		Now         int64
	}
	// Rejected says the harness refused the turn's user message.
	Rejected struct {
		Agent, Turn int
		Reason      string
	}
	// Request says one complete model request was received.
	Request struct {
		Ev  Evidence
		Now int64
	}
	// ArgsWriting says the tool call arguments of a reply are about to be written.
	ArgsWriting struct {
		ResponseID string
		Now        int64
	}
	// Sent says the last flush of a reply returned.
	Sent struct {
		ResponseID string
		Now        int64
	}
	// Lost says a reply was cancelled or its connection lost before it was sent.
	Lost struct {
		ResponseID, Reason string
	}
	// Tick is periodic: it checks deadlines and whether the run has drained.
	Tick struct{ Now int64 }
)

func (Start) isEvent()       {}
func (Due) isEvent()         {}
func (Accepted) isEvent()    {}
func (Rejected) isEvent()    {}
func (Request) isEvent()     {}
func (ArgsWriting) isEvent() {}
func (Sent) isEvent()        {}
func (Lost) isEvent()        {}
func (Tick) isEvent()        {}

// Effect is an output of the Machine: something the caller must do.
type Effect interface{ isEffect() }

type (
	// SubmitAt asks for a Due event at At (a first turn only).
	SubmitAt struct {
		Agent int
		At    int64
	}
	// Submit says to write the turn's user message now.
	Submit struct {
		Agent, Turn int
		Text        string
		DueNs       int64
	}
	// Reply says to stream one reply. Step is its plan row; a cutoff reply has
	// no row (see Machine.startReply). Arguments is the rendered tool call.
	Reply struct {
		Agent, Turn, Call int
		ResponseID        string
		Step              Step
		Cutoff            bool
		ToolName          string
		Arguments         string
	}
	// Proof says whether the tool result that answered an earlier tool reply
	// carried its proof text: "verified" or "unproven".
	Proof struct {
		ResponseID string
		State      string
	}
	// Drained says every agent is Done and nothing is owed. Emitted once.
	Drained struct{ At int64 }
	// Fail says the run failed. Emitted once; later events return nothing.
	Fail struct{ Failure }
)

func (SubmitAt) isEffect() {}
func (Submit) isEffect()   {}
func (Reply) isEffect()    {}
func (Proof) isEffect()    {}
func (Drained) isEffect()  {}
func (Fail) isEffect()     {}

// Failure is the first cause of a failed run (contract section 5).
type Failure struct {
	Phase      string
	Agent      int
	Turn       int
	Call       int
	HasAgent   bool
	ResponseID string
	State      string
	Reason     string
}

// Cursor is an agent that has not finished, with what it still owes.
type Cursor struct {
	Agent, Turn int
	State, Owed string
}

type agentState int

const (
	stOffset agentState = iota
	stSubmit
	stStreaming
	stResultDue
	stDone
)

var stateNames = [...]string{"Offset", "Submit", "Streaming", "ResultDue", "Done"}

func (s agentState) String() string { return stateNames[s] }

// agent is one agent's progress through its rows.
type agent struct {
	rows       []Step
	next       int // index of the next row to serve
	state      agentState
	since      int64
	turn, call int
	prompt     string
	accepted   bool // the turn's user message was acknowledged
	answered   bool // the turn's final answer was sent
	streaming  *reply
	owedTool   *reply // a tool reply whose result is owed
	lastID     string
	lastCall   int
}

// reply is one reply from the moment it is sent to the moment it is Sent.
type reply struct {
	id       string
	agent    int
	turn     int
	call     int
	isTool   bool
	tool     Tool
	sleepNs  int64
	argsSeen bool
	argsAt   int64
}

// Machine owns the progress of every agent. It is driven by one caller at a
// time and never blocks.
type Machine struct {
	hdr      Header
	profile  *Profile
	agents   []agent
	owed     map[string]int    // prompt -> agent, for turns not yet finished
	inflight map[string]*reply // replies not yet Sent
	replies  int
	open     int // agents not Done
	started  bool
	failed   bool
	drained  bool
	startNs  int64
	beginNs  int64
	endNs    int64
	out      []Effect
}

// NewMachine returns a machine for plan, run against profile.
func NewMachine(plan *Plan, profile *Profile) *Machine {
	m := &Machine{
		hdr:      plan.Header,
		profile:  profile,
		agents:   make([]agent, len(plan.Agents)),
		owed:     map[string]int{},
		inflight: map[string]*reply{},
		open:     len(plan.Agents),
	}
	for i, rows := range plan.Agents {
		m.agents[i].rows = rows
	}
	return m
}

// Step applies one event and returns the effects the caller must perform.
func (m *Machine) Step(ev Event) []Effect {
	if m.failed {
		return nil
	}
	m.out = nil
	if _, ok := ev.(Start); !ok && !m.started {
		m.failNone("internal", "internal: event before start")
		return m.out
	}
	switch e := ev.(type) {
	case Start:
		m.onStart(e.Now)
	case Due:
		m.onDue(e)
	case Accepted:
		m.onAccepted(e)
	case Rejected:
		m.onRejected(e)
	case Request:
		m.onRequest(e)
	case ArgsWriting:
		m.onArgsWriting(e)
	case Sent:
		m.onSent(e)
	case Lost:
		m.onLost(e)
	case Tick:
		m.onTick(e)
	default:
		m.failNone("internal", "internal: unknown event")
	}
	return m.out
}

// Times returns start, begin and end of the run in nanoseconds.
func (m *Machine) Times() (start, begin, end int64) {
	return m.startNs, m.beginNs, m.endNs
}

// Cursors returns up to limit agents that are not Done, and how many there are.
func (m *Machine) Cursors(limit int) (list []Cursor, total int) {
	for i := range m.agents {
		a := &m.agents[i]
		if a.state == stDone {
			continue
		}
		total++
		if len(list) < limit {
			list = append(list, Cursor{Agent: i, Turn: a.turn, State: a.state.String(), Owed: a.owedText()})
		}
	}
	return list, total
}

func (m *Machine) onStart(now int64) {
	if m.started {
		m.failNone("internal", "internal: start twice")
		return
	}
	m.started = true
	m.startNs = now
	m.beginNs = now + m.hdr.WarmupNs
	m.endNs = m.beginNs + m.hdr.WindowNs
	for i := range m.agents {
		at := now + m.agents[i].rows[0].OffsetNs
		if m.hdr.Mode == "timed" && at >= m.endNs {
			m.setState(i, stDone, now)
			continue
		}
		m.emit(SubmitAt{Agent: i, At: at})
	}
	m.checkDrained(now)
}

func (m *Machine) onDue(e Due) {
	if !m.valid(e.Agent) {
		return
	}
	a := &m.agents[e.Agent]
	if a.state != stOffset {
		m.failAgent(e.Agent, "internal", "internal: due while "+a.state.String())
		return
	}
	m.owe(e.Agent, m.startNs+a.rows[0].OffsetNs, e.Now)
}

// owe starts the agent's next turn: its user message is written at dueNs.
func (m *Machine) owe(i int, dueNs, now int64) {
	a := &m.agents[i]
	a.prompt = a.rows[a.next].Prompt
	m.owed[a.prompt] = i
	m.setState(i, stSubmit, now)
	m.emit(Submit{Agent: i, Turn: a.turn, Text: a.prompt, DueNs: dueNs})
}

func (m *Machine) onAccepted(e Accepted) {
	if !m.valid(e.Agent) {
		return
	}
	a := &m.agents[e.Agent]
	if !m.submitting(e.Agent, e.Turn) {
		m.failAgent(e.Agent, "internal", fmt.Sprintf("internal: accepted turn %d is not being submitted", e.Turn))
		return
	}
	if a.accepted {
		m.failAgent(e.Agent, "internal", "internal: turn accepted twice")
		return
	}
	a.accepted = true
	if a.answered {
		m.finishTurn(e.Agent, e.Now)
	}
}

func (m *Machine) onRejected(e Rejected) {
	if !m.valid(e.Agent) {
		return
	}
	if !m.submitting(e.Agent, e.Turn) || m.agents[e.Agent].accepted {
		m.failAgent(e.Agent, "internal", fmt.Sprintf("internal: rejected turn %d is not awaiting acceptance", e.Turn))
		return
	}
	m.failAgent(e.Agent, "submit", "submit rejected: "+e.Reason)
}

// submitting reports whether turn of agent i is owed and not yet finished.
func (m *Machine) submitting(i, turn int) bool {
	a := &m.agents[i]
	return a.state != stOffset && a.state != stDone && a.turn == turn
}

func (m *Machine) onRequest(e Request) {
	i, ok := m.owed[e.Ev.UserText]
	if !ok {
		m.failNone("request", "unknown request")
		return
	}
	a := &m.agents[i]
	if a.owedTool != nil {
		m.onFollowUp(i, e)
		return
	}
	if a.call > 0 || len(e.Ev.Results) > 0 {
		m.failAgent(i, "request", "unexpected request")
		return
	}
	m.startReply(i, e.Now)
}

// onFollowUp checks the results that answer the owed tool reply of agent i.
func (m *Machine) onFollowUp(i int, e Request) {
	a := &m.agents[i]
	r := a.owedTool
	if !r.argsSeen {
		m.failAgent(i, "request", "unexpected request")
		return
	}
	res := e.Ev.Results
	if len(res) == 0 || len(res) != a.call || res[len(res)-1].CallID != r.id+"-call" {
		m.failAgent(i, "request", "tool result missing")
		return
	}
	proof := "unproven"
	if r.tool.ResultContains != "" {
		if !strings.Contains(res[len(res)-1].Output, r.tool.ResultContains) {
			m.failAgent(i, "request", "tool result failed proof")
			return
		}
		proof = "verified"
	}
	if e.Now < r.argsAt+r.sleepNs {
		m.failAgent(i, "request", "tool result too early")
		return
	}
	a.owedTool = nil
	m.emit(Proof{ResponseID: r.id, State: proof})
	m.startReply(i, e.Now)
}

// startReply serves the agent's next row, or the cutoff reply after end_ns in
// a timed plan, which consumes no row.
func (m *Machine) startReply(i int, now int64) {
	a := &m.agents[i]
	if m.hdr.Mode == "timed" && now >= m.endNs {
		cutoff := Step{Agent: i, Turn: a.turn, Call: a.call, HasFinish: true, ReplyBytes: m.hdr.CutoffReplyBytes}
		m.sendReply(i, cutoff, true, now)
		return
	}
	if a.next >= len(a.rows) {
		m.failAgent(i, "plan", "plan exhausted")
		return
	}
	row := a.rows[a.next]
	a.next++
	m.sendReply(i, row, false, now)
}

func (m *Machine) sendReply(i int, s Step, cutoff bool, now int64) {
	a := &m.agents[i]
	m.replies++
	r := &reply{id: fmt.Sprintf("r%d", m.replies), agent: i, turn: a.turn, call: a.call}
	eff := Reply{Agent: i, Turn: a.turn, Call: a.call, ResponseID: r.id, Step: s, Cutoff: cutoff}
	if s.Action != nil {
		tool, ok := m.tool(s.Action.Kind)
		if !ok {
			m.failAgent(i, "internal", fmt.Sprintf("internal: no profile tool for kind %q", s.Action.Kind))
			return
		}
		args, err := tool.Render(s.Action)
		if err != nil {
			m.failAgent(i, "internal", "internal: "+err.Error())
			return
		}
		r.isTool, r.tool, r.sleepNs = true, tool, s.Action.SleepNs
		eff.ToolName, eff.Arguments = tool.Name, args
		a.owedTool = r
	}
	a.call++
	a.lastID, a.lastCall = r.id, eff.Call
	a.streaming = r
	m.inflight[r.id] = r
	m.emit(eff)
	m.setState(i, stStreaming, now)
}

func (m *Machine) tool(kind string) (Tool, bool) {
	if m.profile == nil {
		return Tool{}, false
	}
	t, ok := m.profile.Tools[kind]
	return t, ok
}

func (m *Machine) onArgsWriting(e ArgsWriting) {
	r, ok := m.inflight[e.ResponseID]
	if !ok {
		m.failNone("internal", "internal: arguments for unknown response "+e.ResponseID)
		return
	}
	if !r.isTool || r.argsSeen {
		m.failReply(r, "internal", "internal: arguments written for "+e.ResponseID+" out of turn")
		return
	}
	r.argsSeen = true
	r.argsAt = e.Now
}

func (m *Machine) onSent(e Sent) {
	r, ok := m.inflight[e.ResponseID]
	if !ok {
		m.failNone("internal", "internal: sent for unknown response "+e.ResponseID)
		return
	}
	delete(m.inflight, e.ResponseID)
	a := &m.agents[r.agent]
	if a.streaming == r {
		a.streaming = nil
	}
	if r.isTool {
		if !r.argsSeen {
			m.failReply(r, "internal", "internal: tool reply sent before its arguments")
			return
		}
		if a.owedTool == r {
			m.setState(r.agent, stResultDue, e.Now)
		}
		return
	}
	a.answered = true
	m.setState(r.agent, stSubmit, e.Now)
	if a.accepted {
		m.finishTurn(r.agent, e.Now)
	}
}

func (m *Machine) onLost(e Lost) {
	r, ok := m.inflight[e.ResponseID]
	if !ok {
		m.failNone("internal", "internal: lost unknown response "+e.ResponseID)
		return
	}
	m.failReply(r, "reply", "reply lost: "+e.Reason)
}

// finishTurn ends the agent's turn once its final answer was sent and
// accepted, then starts the next turn or ends the agent.
func (m *Machine) finishTurn(i int, now int64) {
	a := &m.agents[i]
	delete(m.owed, a.prompt)
	more := a.next < len(a.rows)
	if m.hdr.Mode == "timed" && now < m.endNs && !more {
		m.failAgent(i, "plan", "plan exhausted")
		return
	}
	if more && (m.hdr.Mode == "fixed" || now < m.endNs) {
		a.turn++
		a.call = 0
		a.accepted, a.answered = false, false
		a.lastID, a.lastCall = "", 0
		m.owe(i, now, now)
		return
	}
	m.setState(i, stDone, now)
	m.checkDrained(now)
}

func (m *Machine) onTick(e Tick) {
	for i := range m.agents {
		a := &m.agents[i]
		if a.state == stOffset || a.state == stDone {
			continue
		}
		if e.Now-a.since > m.hdr.TurnTimeoutNs {
			m.failAgent(i, "deadline", "deadline: "+a.state.String())
			return
		}
	}
	if m.hdr.Mode == "timed" && m.open > 0 && e.Now > m.endNs+m.hdr.DrainNs {
		m.failNone("drain", "drain deadline")
		return
	}
	m.checkDrained(e.Now)
}

func (m *Machine) checkDrained(now int64) {
	if m.open == 0 && !m.drained {
		m.drained = true
		m.emit(Drained{At: now})
	}
}

func (m *Machine) setState(i int, st agentState, now int64) {
	a := &m.agents[i]
	if st == stDone && a.state != stDone {
		m.open--
	}
	a.state = st
	a.since = now
}

func (m *Machine) valid(i int) bool {
	if i < 0 || i >= len(m.agents) {
		m.failNone("internal", fmt.Sprintf("internal: agent %d is not in the plan", i))
		return false
	}
	return true
}

func (m *Machine) emit(e Effect) {
	if !m.failed {
		m.out = append(m.out, e)
	}
}

// fail makes f the run's only effect of this step, if no failure came first.
func (m *Machine) fail(f Failure) {
	if m.failed {
		return
	}
	m.failed = true
	m.out = []Effect{Fail{f}}
}

func (m *Machine) failNone(phase, reason string) {
	m.fail(Failure{Phase: phase, Reason: reason})
}

func (m *Machine) failAgent(i int, phase, reason string) {
	a := &m.agents[i]
	m.fail(Failure{Phase: phase, Agent: i, Turn: a.turn, Call: a.lastCall, HasAgent: true,
		ResponseID: a.lastID, State: a.state.String(), Reason: reason})
}

func (m *Machine) failReply(r *reply, phase, reason string) {
	m.fail(Failure{Phase: phase, Agent: r.agent, Turn: r.turn, Call: r.call, HasAgent: true,
		ResponseID: r.id, State: m.agents[r.agent].state.String(), Reason: reason})
}

// owedText names what the agent still owes, for Cursors.
func (a *agent) owedText() string {
	if a.state == stOffset {
		return "first message"
	}
	var parts []string
	if a.call == 0 {
		parts = append(parts, "first request")
	}
	if !a.accepted {
		parts = append(parts, "acknowledgement")
	}
	if a.streaming != nil {
		parts = append(parts, "reply "+a.streaming.id+" sent")
	}
	if a.owedTool != nil {
		parts = append(parts, "tool result for "+a.owedTool.id+"-call")
	}
	return strings.Join(parts, ", ")
}
