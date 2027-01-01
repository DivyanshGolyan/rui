package core

import "fmt"

const closeSlackNs = 20e6

type (
	Opened struct{ Now int64 }
	Next   struct{ Now int64 }
	Repeat struct{ Now int64 }
	Stop   struct{ Now int64 }
)

func (Opened) isEvent() {}
func (Next) isEvent()   {}
func (Repeat) isEvent() {}
func (Stop) isEvent()   {}

type (
	Open      struct{ Level, From, To int }
	Measuring struct {
		Level   int
		BeginNs int64
	}
	Measured struct {
		Level, Repeat, Agents int
		BeginNs, EndNs        int64
		IdealCalls            int
		StoppedEarly          bool
	}
)

func (Open) isEffect()      {}
func (Measuring) isEffect() {}
func (Measured) isEffect()  {}

type levelPhase int

const (
	lvIdle levelPhase = iota
	lvOpening
	lvHistory
	lvSettling
	lvMeasuring
	lvWaiting
	lvStopped
)

type levelState struct {
	rows          [][]Step
	phase         levelPhase
	n, repeat     int
	from          int
	atBegin       []AgentAt
	sent, sentMin int
}

func (m *Machine) ended(now int64) bool {
	switch m.hdr.Mode {
	case "timed":
		return now >= m.endNs
	case "levels":
		return m.level.phase == lvStopped
	}
	return false
}

func (m *Machine) join(n int) {
	l := &m.level
	l.n, l.repeat, l.from, l.phase = n, 0, m.joined, lvOpening
	to := m.hdr.Levels[n]
	m.open += to - m.joined
	m.joined = to
	m.emit(Open{Level: n, From: l.from, To: to})
}

func (m *Machine) onOpened(now int64) {
	if m.level.phase != lvOpening {
		m.failNone("internal", "internal: agents opened outside a level's start")
		return
	}
	m.level.phase = lvHistory
	for i := m.level.from; i < m.joined; i++ {
		if m.agents[i].state == stQueued {
			m.unseeded++
		}
	}
	if m.unseeded == 0 {
		m.joinDone(now)
		return
	}
	for range m.hdr.HistoryTurnsParallel {
		m.seedNext(now)
	}
}

func (m *Machine) joinDone(now int64) {
	for i := m.level.from; i < m.joined; i++ {
		a := &m.agents[i]
		a.baseNs = now
		m.setState(i, stOffset, now)
		m.emit(SubmitAt{Agent: i, At: now + a.rows[a.next].OffsetNs})
	}
	m.settleFrom(now)
}

func (m *Machine) settleFrom(now int64) {
	m.level.phase = lvSettling
	m.beginNs = now + m.hdr.SettleNs
}

func (m *Machine) waiting(command string) bool {
	if m.level.phase == lvWaiting {
		return true
	}
	m.failNone("runner", command+" while no level is measured")
	return false
}

func (m *Machine) onNext(now int64) {
	if !m.waiting("next") {
		return
	}
	if m.level.n+1 == len(m.hdr.Levels) {
		m.failNone("runner", fmt.Sprintf("no level after %d", m.level.n))
		return
	}
	m.join(m.level.n + 1)
}

func (m *Machine) onRepeat(now int64) {
	if !m.waiting("repeat") {
		return
	}
	m.level.repeat++
	m.settleFrom(now)
}

func (m *Machine) onStop(now int64) {
	if !m.waiting("stop") {
		return
	}
	m.level.phase = lvStopped
	m.endNs = now
	for i := range m.agents[:m.joined] {
		if m.agents[i].state == stOffset {
			m.setState(i, stDone, now)
		}
	}
	m.checkDrained(now)
}

func eventTime(ev Event) int64 {
	switch e := ev.(type) {
	case Due:
		return e.Now
	case Accepted:
		return e.Now
	case Request:
		return e.Now
	case ArgsWriting:
		return e.Now
	case Sent:
		return e.Now
	case Settled:
		return e.Now
	case Tick:
		return e.Now
	}
	return 0
}

func (m *Machine) beginWindowBefore(ev Event) {
	l := &m.level
	if l.phase != lvSettling || eventTime(ev) < m.beginNs {
		return
	}
	l.phase = lvMeasuring
	l.sent, l.sentMin = 0, 0
	l.atBegin = m.agentsAt()
	m.boundSteps()
	m.emit(Measuring{Level: l.n, BeginNs: m.beginNs})
}

func (m *Machine) agentsAt() []AgentAt {
	at := make([]AgentAt, 0, m.joined)
	for i := range m.agents[:m.joined] {
		a := &m.agents[i]
		s := AgentAt{Agent: i, Next: a.next}
		switch {
		case a.state == stDone:
			continue
		case a.state == stOffset:
			s.At = a.baseNs + a.rows[a.next].OffsetNs
		case a.streaming != nil:
			s.InFlight, s.At = true, a.streaming.sentNs+a.rows[a.next-1].FinishNs
		case a.owedTool != nil:
			s.At = a.owedTool.argsAt + a.owedTool.action.SleepNs
		}
		at = append(at, s)
	}
	return at
}

func (m *Machine) countSent(now int64) {
	l := &m.level
	if l.phase != lvMeasuring || now < m.beginNs || now >= m.beginNs+m.hdr.MaxWindowNs {
		return
	}
	minEnd := m.beginNs + m.hdr.WindowNs
	l.sent++
	if now < minEnd {
		l.sentMin++
		return
	}
	if l.sent >= m.hdr.MinCalls {
		if l.sentMin >= m.hdr.MinCalls {
			m.closeWindow(minEnd, false)
		} else {
			m.closeWindow(now+1, false)
		}
	}
}

func (m *Machine) closeOnTime(now int64) {
	l := &m.level
	if l.phase != lvMeasuring {
		return
	}
	minEnd, maxEnd := m.beginNs+m.hdr.WindowNs, m.beginNs+m.hdr.MaxWindowNs
	switch {
	case l.sentMin >= m.hdr.MinCalls && now >= minEnd+closeSlackNs:
		m.closeWindow(minEnd, false)
	case now >= maxEnd+closeSlackNs:
		m.closeWindow(maxEnd, false)
	}
}

func (m *Machine) closeWindow(end int64, stoppedEarly bool) {
	l := &m.level
	l.phase = lvWaiting
	m.endNs = end
	m.emit(Measured{Level: l.n, Repeat: l.repeat, Agents: m.joined, BeginNs: m.beginNs, EndNs: end,
		IdealCalls: IdealCalls(l.atBegin, l.rows, m.beginNs, end), StoppedEarly: stoppedEarly})
}
