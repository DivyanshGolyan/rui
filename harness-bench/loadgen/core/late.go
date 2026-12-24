package core

type lateSteps struct {
	done, most                int
	clock, firstReply, maxEnd int64
}

func (m *Machine) startWait(from int64) (deadline int64) {
	if m.hdr.DelayLimitNs == 0 {
		return 0
	}
	return from + m.hdr.DelayLimitNs
}

func (m *Machine) endWait(deadline *int64, at int64) {
	if *deadline != 0 && at >= *deadline && m.level.phase == lvMeasuring && at >= m.beginNs {
		m.late.done++
	}
	*deadline = 0
}

func (m *Machine) waitingSteps() (n int) {
	for i := range m.agents[:m.joined] {
		a := &m.agents[i]
		for _, deadline := range []int64{a.messageDeadline, a.toolResultDeadline, a.finishDeadline} {
			if deadline != 0 {
				n++
			}
		}
	}
	return n
}

func (m *Machine) boundSteps() {
	l := &m.late
	l.done = 0
	if m.hdr.DelayLimitNs == 0 {
		return
	}
	l.maxEnd = m.beginNs + m.hdr.MaxWindowNs
	calls, messages, first := ideal(m.level.atBegin, m.level.rows, m.beginNs, l.maxEnd+m.hdr.MaxWindowNs/100)
	l.most, l.firstReply = m.waitingSteps()+calls+messages, first
}

func (m *Machine) closeIfDoomed(now int64) {
	l := &m.late
	l.clock = max(l.clock, now)
	if m.hdr.DelayLimitNs == 0 || m.level.phase != lvMeasuring || 100*l.done <= l.most {
		return
	}
	full := m.level.sentMin >= m.hdr.MinCalls && l.clock >= m.beginNs+m.hdr.WindowNs
	if !full && l.clock > l.firstReply && l.clock < l.maxEnd {
		m.closeWindow(l.clock, true)
	}
}
