package core

import (
	"encoding/json"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"
)

type Evidence struct {
	UserText string
	Results  []Result
	Bytes    int
}

type Result struct {
	CallID, Output string
}

type Event interface{ isEvent() }

type (
	Start struct{ Now int64 }
	Seed  struct{ Now int64 }
	Due   struct {
		Agent int
		Now   int64
	}
	Accepted struct {
		Agent, Turn int
		Now         int64
	}
	Rejected struct {
		Agent, Turn int
		Reason      string
	}
	Request struct {
		Ev  Evidence
		Now int64
	}
	ArgsWriting struct {
		ResponseID string
		Now        int64
	}
	Sent struct {
		ResponseID string
		Now        int64
	}
	Lost struct {
		ResponseID, Reason string
	}
	Settled struct {
		Agent, Turn int
		Now         int64
		Err         string
	}
	Tick struct{ Now int64 }
)

func (Start) isEvent()       {}
func (Seed) isEvent()        {}
func (Due) isEvent()         {}
func (Accepted) isEvent()    {}
func (Rejected) isEvent()    {}
func (Request) isEvent()     {}
func (ArgsWriting) isEvent() {}
func (Sent) isEvent()        {}
func (Lost) isEvent()        {}
func (Settled) isEvent()     {}
func (Tick) isEvent()        {}

type Effect interface{ isEffect() }

type (
	SubmitAt struct {
		Agent int
		At    int64
	}
	Submit struct {
		Agent, Turn int
		Text        string
		DueNs       int64
		History     bool
	}
	Reply struct {
		Agent, Turn, Call int
		ResponseID        string
		Step              Step
		Cutoff            bool
		ToolName          string
		Arguments         string
	}
	Proof struct {
		ResponseID string
		State      string
	}
	Seeded  struct{}
	Drained struct{ At int64 }
	Fail    struct{ Failure }
)

func (SubmitAt) isEffect() {}
func (Submit) isEffect()   {}
func (Reply) isEffect()    {}
func (Proof) isEffect()    {}
func (Seeded) isEffect()   {}
func (Drained) isEffect()  {}
func (Fail) isEffect()     {}

type Failure struct {
	Phase      string
	Agent      int
	Turn       int
	Call       int
	HasAgent   bool
	ResponseID string
	State      string
	Reason     string
	Explained  bool
}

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
	stQueued
	stSettling
)

var stateNames = [...]string{"Offset", "Submit", "Streaming", "ResultDue", "Done", "Queued", "Settling"}

func (s agentState) String() string { return stateNames[s] }

type agent struct {
	rows       []Step
	next       int
	state      agentState
	since      int64
	turn       int
	prompt     string
	accepted   bool
	answered   bool
	answeredNs int64
	history    bool
	baseNs     int64
	settled    bool
	settledNs  int64
	streaming  *reply
	lastID     string
	lastCall   int

	shellID         string
	toolResponseIDs []string
	owedTool        *reply

	messageDeadline    int64
	toolResultDeadline int64
	finishDeadline     int64
}

type reply struct {
	id       string
	seq      int
	agent    int
	turn     int
	call     int
	isTool   bool
	tool     Tool
	kind     string
	proof    string
	sleepNs  int64
	sentNs   int64
	argsSeen bool
	argsAt   int64
}

type Machine struct {
	hdr      Header
	profile  *Profile
	agents   []agent
	owed     map[promptKey]int
	inflight map[string]*reply
	replies  int
	open     int
	settle   bool
	started  bool
	seeding  bool
	unseeded int
	queued   int
	joined   int
	level    levelState
	late     lateSteps
	failed   bool
	drained  bool
	startNs  int64
	beginNs  int64
	endNs    int64
	out      []Effect
}

func ReportsSettlement(plan *Plan, profile *Profile) bool {
	return plan.Header.Version == 2 && profile != nil && profile.Users == "line"
}

func NewMachine(plan *Plan, profile *Profile) *Machine {
	m := &Machine{
		hdr:      plan.Header,
		profile:  profile,
		agents:   make([]agent, len(plan.Agents)),
		owed:     map[promptKey]int{},
		inflight: map[string]*reply{},
		open:     len(plan.Agents),
		joined:   len(plan.Agents),
		level:    levelState{rows: plan.Agents},
		settle:   ReportsSettlement(plan, profile),
	}
	for i, rows := range plan.Agents {
		m.agents[i].rows = rows
		if rows[0].History {
			m.agents[i].state = stQueued
			m.unseeded++
		}
	}
	if plan.Header.Mode == "levels" {
		m.open, m.joined, m.unseeded = 0, 0, 0
	}
	return m
}

func (m *Machine) Step(ev Event) []Effect {
	if m.failed {
		return nil
	}
	m.out = nil
	switch ev.(type) {
	case Start, Seed:
	default:
		if !m.started && !m.seeding {
			m.failNone("internal", "internal: event before start")
			return m.out
		}
	}
	m.beginWindowBefore(ev)
	switch e := ev.(type) {
	case Opened:
		m.onOpened(e.Now)
	case Next:
		m.onNext(e.Now)
	case Repeat:
		m.onRepeat(e.Now)
	case Stop:
		m.onStop(e.Now)
	case Seed:
		m.onSeed(e.Now)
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
	case Settled:
		m.onSettled(e)
	case Tick:
		m.onTick(e)
	default:
		m.failNone("internal", "internal: unknown event")
	}
	m.closeIfDoomed(eventTime(ev))
	return m.out
}

func (m *Machine) Joined() int { return m.joined }

func (m *Machine) Times() (start, begin, end int64) {
	return m.startNs, m.beginNs, m.endNs
}

func (m *Machine) Cursor(i int) Cursor {
	a := &m.agents[i]
	return Cursor{Agent: i, Turn: a.turn, State: a.state.String(), Owed: a.owedText(m.settle)}
}

func (m *Machine) Cursors(limit int) (list []Cursor, total int) {
	for i := range m.agents[:m.joined] {
		a := &m.agents[i]
		if a.state == stDone {
			continue
		}
		total++
		if len(list) < limit {
			list = append(list, m.Cursor(i))
		}
	}
	return list, total
}

func (m *Machine) onStart(now int64) {
	if m.started {
		m.failNone("internal", "internal: start twice")
		return
	}
	if m.unseeded > 0 {
		m.failNone("internal", "internal: start before the history is seeded")
		return
	}
	m.started, m.seeding = true, false
	m.startNs = now
	if m.hdr.Mode == "levels" {
		m.join(0)
		return
	}
	m.beginNs = now + m.hdr.WarmupNs
	m.endNs = m.beginNs + m.hdr.WindowNs
	for i := range m.agents {
		a := &m.agents[i]
		a.baseNs = now
		at := now + a.rows[a.next].OffsetNs
		if m.hdr.Mode == "timed" && at >= m.endNs {
			m.setState(i, stDone, now)
			continue
		}
		m.emit(SubmitAt{Agent: i, At: at})
	}
	m.checkDrained(now)
}

func (m *Machine) onSeed(now int64) {
	if m.started || m.seeding || m.unseeded == 0 {
		m.failNone("internal", "internal: seed with nothing to seed")
		return
	}
	m.seeding = true
	for range m.hdr.HistoryTurnsParallel {
		m.seedNext(now)
	}
}

func (m *Machine) seedNext(now int64) {
	for m.queued < m.joined {
		i := m.queued
		m.queued++
		if m.agents[i].state == stQueued {
			m.owe(i, now, now)
			return
		}
	}
}

func (m *Machine) onDue(e Due) {
	if !m.valid(e.Agent) {
		return
	}
	a := &m.agents[e.Agent]
	if a.state == stDone && m.level.phase == lvStopped {
		return
	}
	if a.state != stOffset {
		m.failAgent(e.Agent, "internal", "internal: due while "+a.state.String())
		return
	}
	m.owe(e.Agent, a.baseNs+a.rows[a.next].OffsetNs, e.Now)
}

func (m *Machine) owe(i int, dueNs, now int64) {
	a := &m.agents[i]
	a.prompt, a.history = a.rows[a.next].Prompt, a.rows[a.next].History
	m.owed[firstLine(a.prompt)] = i
	if !a.history {
		a.messageDeadline = m.startWait(dueNs)
	}
	m.setState(i, stSubmit, now)
	m.emit(Submit{Agent: i, Turn: a.turn, Text: a.prompt, DueNs: dueNs, History: a.history})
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
	m.completeTurn(e.Agent, e.Now)
}

func (m *Machine) completeTurn(i int, now int64) {
	a := &m.agents[i]
	if a.answered && a.accepted && (!m.settle || a.settled) {
		due := now
		if m.settle {
			due = max(a.settledNs, a.answeredNs)
		}
		m.finishTurn(i, due, now)
	}
	m.checkDrained(now)
}

func (m *Machine) onSettled(e Settled) {
	known := e.Agent >= 0 && e.Agent < len(m.agents)
	switch {
	case e.Err != "" && known:
		a := &m.agents[e.Agent]
		m.fail(Failure{Phase: "settle", Agent: e.Agent, Turn: e.Turn, HasAgent: true,
			State: a.state.String(), Reason: e.Err})
		return
	case e.Err != "":
		m.failNone("settle", e.Err)
		return
	case !m.settle:
		m.failNone("internal", "internal: settlement in a run that expects none")
		return
	case !m.valid(e.Agent):
		return
	}
	a := &m.agents[e.Agent]
	var wrong string
	switch {
	case !m.submitting(e.Agent, e.Turn):
		wrong = "which is not in progress"
	case a.settled:
		wrong = "twice"
	case !a.answered && (a.streaming == nil || a.streaming.isTool):
		wrong = "before the model's final answer"
	default:
		a.settled, a.settledNs = true, e.Now
		m.endWait(&a.finishDeadline, e.Now)
		m.completeTurn(e.Agent, e.Now)
		return
	}
	m.failAgent(e.Agent, "settle", fmt.Sprintf("harness settled turn %d of agent %d %s", e.Turn, e.Agent, wrong))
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

func (m *Machine) submitting(i, turn int) bool {
	a := &m.agents[i]
	return a.state != stOffset && a.state != stDone && a.state != stQueued && a.turn == turn
}

func (m *Machine) onRequest(e Request) {
	i, ok := m.owed[firstLine(e.Ev.UserText)]
	if !ok || m.agents[i].prompt != e.Ev.UserText {
		m.failNone("request", "unknown request")
		return
	}
	a := &m.agents[i]
	if a.owedTool != nil {
		m.onFollowUp(i, e)
		return
	}
	if a.lastID != "" || len(e.Ev.Results) > 0 {
		m.failAgent(i, "request", "unexpected request")
		return
	}
	m.startReply(i, e.Now)
}

var shellIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

func (m *Machine) onFollowUp(i int, e Request) {
	a := &m.agents[i]
	r := a.owedTool
	if !r.argsSeen {
		m.failAgent(i, "request", "unexpected request")
		return
	}
	res := e.Ev.Results
	if !slices.EqualFunc(res, a.toolResponseIDs, func(result Result, id string) bool {
		return result.CallID == id+"-call"
	}) {
		m.failAgent(i, "request", "tool result missing")
		return
	}
	proof := "unproven"
	output := res[len(res)-1].Output
	if r.kind == "shell_open" {
		var opened struct{ ID, Directory string }
		var directory string
		if json.Unmarshal([]byte(output), &opened) != nil || !shellIDPattern.MatchString(opened.ID) ||
			decodeField(a.rows[a.next-1].Action.Fields, "agent_dir", &directory) != nil || opened.Directory != directory {
			m.failAgent(i, "request", "shell open did not return an ID for the requested directory")
			return
		}
		a.shellID = opened.ID
		proof = "verified"
	}
	if r.tool.ResultContains != "" {
		if !strings.Contains(output, r.tool.ResultContains) {
			m.failProof(i, r.kind, r.tool.ResultContains, output)
			return
		}
		proof = "verified"
	}
	if r.proof != "" {
		if !holds(output, r.proof) {
			m.failProof(i, r.kind, r.proof, output)
			return
		}
		proof = "verified"
	}
	if e.Now < r.argsAt+r.sleepNs {
		m.failAgent(i, "request", "tool result too early")
		return
	}
	a.owedTool = nil
	m.endWait(&a.toolResultDeadline, e.Now)
	m.emit(Proof{ResponseID: r.id, State: proof})
	m.startReply(i, e.Now)
}

const excerptBytes = 200

func proofReason(kind, wanted, output string) string {
	shown := output
	if len(output) > 2*excerptBytes {
		head, tail := excerptBytes, len(output)-excerptBytes
		for head > 0 && !utf8.RuneStart(output[head]) {
			head--
		}
		for tail < len(output) && !utf8.RuneStart(output[tail]) {
			tail++
		}
		shown = output[:head] + " [...] " + output[tail:]
	}
	return fmt.Sprintf("tool result failed proof: %s call wanted %q and got %d bytes %q", kind, wanted, len(output), shown)
}

func holds(output, proof string) bool {
	if strings.Contains(output, proof) {
		return true
	}
	var parts []struct {
		Text string `json:"text"`
	}
	if json.Unmarshal([]byte(output), &parts) != nil {
		return false
	}
	var text strings.Builder
	for _, p := range parts {
		text.WriteString(p.Text)
	}
	return strings.Contains(text.String(), proof)
}

func (m *Machine) startReply(i int, now int64) {
	a := &m.agents[i]
	m.endWait(&a.messageDeadline, now)
	if m.started && m.ended(now) {
		cutoff := Step{Agent: i, Turn: a.turn, Call: len(a.toolResponseIDs), HasFinish: true, ReplyBytes: m.hdr.CutoffReplyBytes}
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
	r := &reply{id: fmt.Sprintf("r%d", m.replies), seq: m.replies, agent: i, turn: a.turn, call: s.Call, sentNs: now}
	eff := Reply{Agent: i, Turn: a.turn, Call: s.Call, ResponseID: r.id, Step: s, Cutoff: cutoff}
	if s.Action != nil {
		tool, ok := m.tool(s.Action.Kind)
		if !ok {
			m.failAgent(i, "internal", fmt.Sprintf("internal: no profile tool for kind %q", s.Action.Kind))
			return
		}
		args, err := tool.Render(s.Action, a.shellID)
		if err != nil {
			m.failAgent(i, "internal", "internal: "+err.Error())
			return
		}
		r.isTool, r.tool, r.kind, r.sleepNs, r.proof = true, tool, s.Action.Kind, s.Action.SleepNs, s.Action.Proof
		eff.ToolName, eff.Arguments = tool.Name, args
		a.owedTool = r
		a.toolResponseIDs = append(a.toolResponseIDs, r.id)
	} else {
		a.toolResponseIDs = nil
	}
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
	defer m.countSent(e.Now)
	if a.streaming == r {
		a.streaming = nil
	}
	if r.isTool {
		if !r.argsSeen {
			m.failReply(r, "internal", "internal: tool reply sent before its arguments")
			return
		}
		if a.owedTool == r {
			if !a.history {
				a.toolResultDeadline = m.startWait(e.Now + r.sleepNs)
			}
			m.setState(r.agent, stResultDue, e.Now)
		}
		m.checkDrained(e.Now)
		return
	}
	a.answered, a.answeredNs = true, e.Now
	if !a.history && !a.settled {
		a.finishDeadline = m.startWait(e.Now)
	}
	waiting := stSubmit
	if m.settle {
		waiting = stSettling
	}
	m.setState(r.agent, waiting, e.Now)
	m.completeTurn(r.agent, e.Now)
}

func (m *Machine) onLost(e Lost) {
	r, ok := m.inflight[e.ResponseID]
	if !ok {
		m.failNone("internal", "internal: lost unknown response "+e.ResponseID)
		return
	}
	m.failReply(r, "reply", "reply lost: "+e.Reason)
}

func (m *Machine) finishTurn(i int, due, now int64) {
	a := &m.agents[i]
	delete(m.owed, firstLine(a.prompt))
	if a.history {
		m.finishHistoryTurn(i, due, now)
		return
	}
	more := a.next < len(a.rows)
	if m.hdr.Mode != "fixed" && !m.ended(now) && !more {
		m.failAgent(i, "plan", "plan exhausted")
		return
	}
	if more && !m.ended(now) {
		a.nextTurn()
		m.owe(i, due, now)
		return
	}
	m.setState(i, stDone, now)
}

func (m *Machine) finishHistoryTurn(i int, due, now int64) {
	a := &m.agents[i]
	a.nextTurn()
	if a.rows[a.next].History {
		m.owe(i, due, now)
		return
	}
	m.setState(i, stOffset, now)
	m.unseeded--
	m.seedNext(now)
	switch {
	case m.unseeded > 0:
	case m.hdr.Mode == "levels":
		m.joinDone(now)
	default:
		m.emit(Seeded{})
	}
}

func (a *agent) nextTurn() {
	a.turn++
	a.accepted, a.answered, a.settled = false, false, false
	a.lastID, a.lastCall = "", 0
}

func (m *Machine) onTick(e Tick) {
	for i := range m.agents {
		a := &m.agents[i]
		if a.state == stOffset || a.state == stDone || a.state == stQueued {
			continue
		}
		if e.Now-a.since > m.hdr.TurnTimeoutNs {
			m.failAgent(i, "deadline", "deadline: "+a.state.String())
			return
		}
	}
	if r := m.overdueReply(e.Now); r != nil {
		m.failReply(r, "deadline", "deadline: reply "+r.id+" not sent")
		return
	}
	m.closeOnTime(e.Now)
	m.checkDrained(e.Now)
}

func (m *Machine) overdueReply(now int64) *reply {
	var oldest *reply
	for _, r := range m.inflight {
		if m.agents[r.agent].state != stDone || now-r.sentNs <= m.hdr.TurnTimeoutNs {
			continue
		}
		if oldest == nil || r.seq < oldest.seq {
			oldest = r
		}
	}
	return oldest
}

func (m *Machine) checkDrained(now int64) {
	if m.drained {
		return
	}
	if m.started && m.ended(now) && now > m.endNs+m.hdr.DrainNs {
		m.failNone("drain", "drain deadline")
		return
	}
	if m.open == 0 && len(m.inflight) == 0 {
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
	m.fail(m.agentFailure(i, phase, reason))
}

func (m *Machine) failProof(i int, kind, wanted, output string) {
	var receipt struct {
		Execution string `json:"execution"`
		Accepted  bool   `json:"accepted"`
	}
	if json.Unmarshal([]byte(output), &receipt) == nil && receipt.Accepted && receipt.Execution == "background" {
		m.failAgent(i, "request", "tool result failed proof: background receipt instead of final output")
		return
	}
	f := m.agentFailure(i, "request", proofReason(kind, wanted, output))
	f.Explained = true
	m.fail(f)
}

func (m *Machine) agentFailure(i int, phase, reason string) Failure {
	a := &m.agents[i]
	return Failure{Phase: phase, Agent: i, Turn: a.turn, Call: a.lastCall, HasAgent: true,
		ResponseID: a.lastID, State: a.state.String(), Reason: reason}
}

func (m *Machine) failReply(r *reply, phase, reason string) {
	m.fail(Failure{Phase: phase, Agent: r.agent, Turn: r.turn, Call: r.call, HasAgent: true,
		ResponseID: r.id, State: m.agents[r.agent].state.String(), Reason: reason})
}

func (a *agent) owedText(settle bool) string {
	if a.state == stOffset {
		return "first message"
	}
	if a.state == stQueued {
		return "history"
	}
	var parts []string
	if a.lastID == "" {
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
	if settle && !a.settled {
		parts = append(parts, "settlement")
	}
	return strings.Join(parts, ", ")
}
