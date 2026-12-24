package core

import "container/heap"

type wait struct {
	deadline      int64
	counted, done bool
}

type waits []*wait

func (w waits) Len() int           { return len(w) }
func (w waits) Less(i, j int) bool { return w[i].deadline < w[j].deadline }
func (w waits) Swap(i, j int)      { w[i], w[j] = w[j], w[i] }
func (w *waits) Push(x any)        { *w = append(*w, x.(*wait)) }

func (w *waits) Pop() any {
	old := *w
	last := old[len(old)-1]
	old[len(old)-1] = nil
	*w = old[:len(old)-1]
	return last
}

type lateSteps struct {
	pending                   waits
	open, waiting, done       int
	most                      int
	clock, firstReply, maxEnd int64
}

func (m *Machine) startWait(from int64) *wait {
	if m.hdr.DelayLimitNs == 0 {
		return nil
	}
	w := &wait{deadline: from + m.hdr.DelayLimitNs}
	m.late.open++
	heap.Push(&m.late.pending, w)
	return w
}

func (m *Machine) endWait(slot **wait, at int64) {
	w := *slot
	if w == nil {
		return
	}
	*slot = nil
	w.done = true
	m.late.open--
	if w.counted {
		m.late.waiting--
	}
	if at >= w.deadline && m.level.phase == lvMeasuring && at >= m.beginNs {
		m.late.done++
	}
}

func (m *Machine) boundSteps() {
	l := &m.late
	l.done = 0
	if m.hdr.DelayLimitNs == 0 {
		return
	}
	l.maxEnd = m.beginNs + m.hdr.MaxWindowNs
	calls, messages, first := ideal(m.level.atBegin, m.level.rows, m.beginNs, l.maxEnd+m.hdr.MaxWindowNs/100)
	l.most, l.firstReply = l.open+calls+messages, first
}

func (m *Machine) closeIfDoomed(now int64) {
	l := &m.late
	l.clock = max(l.clock, now)
	for len(l.pending) > 0 && l.pending[0].deadline+closeSlackNs <= l.clock {
		if w := heap.Pop(&l.pending).(*wait); !w.done {
			w.counted = true
			l.waiting++
		}
	}
	if m.hdr.DelayLimitNs == 0 || m.level.phase != lvMeasuring || 100*(l.waiting+l.done) <= l.most {
		return
	}
	full := m.level.sentMin >= m.hdr.MinCalls && l.clock >= m.beginNs+m.hdr.WindowNs
	if !full && l.clock > l.firstReply && l.clock < l.maxEnd {
		m.closeWindow(l.clock)
	}
}
