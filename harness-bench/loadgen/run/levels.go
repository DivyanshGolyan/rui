package run

import (
	"fmt"
	"os"
	"path/filepath"

	"harnessbench/loadgen/clock"
	"harnessbench/loadgen/core"
)

type (
	openedEvent struct{ err error }
	windowEvent struct {
		msg measuredMsg
		err error
	}
)

type (
	levelMsg struct {
		Type   string `json:"type"`
		Level  int    `json:"level"`
		Agents int    `json:"agents"`
	}
	measuringMsg struct {
		Type    string `json:"type"`
		Level   int    `json:"level"`
		BeginNs int64  `json:"begin_ns"`
	}
	measuredMsg struct {
		Type         string    `json:"type"`
		Level        int       `json:"level"`
		Agents       int       `json:"agents"`
		BeginNs      int64     `json:"begin_ns"`
		EndNs        int64     `json:"end_ns"`
		Calls        int       `json:"calls"`
		IdealCalls   int       `json:"ideal_calls"`
		StoppedEarly bool      `json:"stopped_early,omitempty"`
		Rows         string    `json:"rows"`
		Health       healthOut `json:"health"`
	}
)

type windowRow struct {
	callRow
	NextNs int64  `json:"next_ns,omitempty"`
	Owed   string `json:"owed,omitempty"`
}

type messageRow struct {
	Agent   int    `json:"agent"`
	Turn    int    `json:"turn"`
	Kind    string `json:"kind"`
	SleepNs int64  `json:"sleep_ns"`
	SentNs  int64  `json:"sent_ns"`
	NextNs  int64  `json:"next_ns,omitempty"`
}

type levelRun struct {
	level    int
	window   *sampler
	calls    []*callRow
	users    []*userRow
	previous []*callRow
	asked    []*userRow
	measured []measuredMsg
}

func newLevelRun(agents int) *levelRun {
	return &levelRun{level: -1, previous: make([]*callRow, agents), asked: make([]*userRow, agents)}
}

func (l *levelRun) submitted(row *userRow) {
	l.users = append(l.users, row)
	l.asked[row.Agent] = row
}

func (l *levelRun) received(row *callRow, at int64) {
	row.ReceivedNs = at
	if p := l.previous[row.Agent]; p != nil && p.Turn == row.Turn && p.Call+1 == row.Call {
		p.nextNs = at
	}
	l.previous[row.Agent] = row
	if u := l.asked[row.Agent]; u != nil && u.Turn == row.Turn && row.Call == 0 {
		u.calledNs = at
	}
	l.calls = append(l.calls, row)
}

func (l *levelRun) settled(agent, turn int, at int64) {
	if p := l.previous[agent]; p != nil && p.Turn == turn && p.Kind == nil {
		p.nextNs = at
	}
}

func (l *levelRun) snapshot(begin, end int64) ([]windowRow, []messageRow, []userRow) {
	rows := make([]windowRow, 0, len(l.calls))
	calls := l.calls[:0]
	for _, c := range l.calls {
		if c.SentNs == 0 || c.SentNs >= begin || c.nextNs == 0 || c.nextNs >= begin {
			calls = append(calls, c)
			if c.ReceivedNs < end {
				rows = append(rows, rowAt(*c, end))
			}
		}
	}
	clear(l.calls[len(calls):])
	l.calls = calls
	var messages []messageRow
	var users []userRow
	waiting := l.users[:0]
	for _, u := range l.users {
		owed := u.calledNs == 0 || u.calledNs >= begin
		if owed || u.ReadyNs == 0 || u.ReadyNs >= begin {
			waiting = append(waiting, u)
			if u.ReadyNs >= begin && u.ReadyNs < end {
				users = append(users, *u)
			}
			if m := messageAt(*u, end); owed && !u.History && m.SentNs < end {
				messages = append(messages, m)
			}
		}
	}
	clear(l.users[len(waiting):])
	l.users = waiting
	return rows, messages, users
}

func messageAt(u userRow, end int64) messageRow {
	m := messageRow{Agent: u.Agent, Turn: u.Turn, Kind: "message", SentNs: u.DueNs}
	if u.calledNs < end {
		m.NextNs = u.calledNs
	}
	return m
}

func rowAt(c callRow, end int64) windowRow {
	r := windowRow{callRow: c}
	switch {
	case c.SentNs == 0 || c.SentNs >= end:
		r.SentNs, r.Owed = 0, "reply"
	case c.nextNs != 0 && c.nextNs < end:
		r.NextNs = c.nextNs
	case c.Kind == nil:
		r.Owed = "settled"
	default:
		r.Owed = "request"
	}
	return r
}

func (d *driver) openLevel(e core.Open) {
	d.lv.level = e.Level
	say(d.stdout, d.stderr, levelMsg{Type: "level", Level: e.Level, Agents: e.To})
	client := d.client
	go func() { d.post(openedEvent{err: client.Open(e.From, e.To)}) }()
}

func (d *driver) opened(e openedEvent) {
	if e.err != nil {
		d.fail(failure{Phase: "open", Reason: e.err.Error()})
		return
	}
	d.apply(d.mach.Step(core.Opened{Now: clock.Now()}), nil)
}

func (d *driver) measuring(e core.Measuring) {
	d.lv.window = startSampler(d.cpus)
	say(d.stdout, d.stderr, measuringMsg{Type: "measuring", Level: e.Level, BeginNs: e.BeginNs})
}

func (d *driver) closeWindow(e core.Measured) {
	sampled := d.lv.window
	sampled.finish()
	rows, messages, users := d.lv.snapshot(e.BeginNs, e.EndNs)
	msg := measuredMsg{Type: "measured", Level: e.Level, Agents: e.Agents, BeginNs: e.BeginNs, EndNs: e.EndNs,
		IdealCalls: e.IdealCalls, StoppedEarly: e.StoppedEarly, Rows: fmt.Sprintf("levels/%d-%d.ndjson", e.Level, e.Repeat)}
	path := filepath.Join(d.out, msg.Rows)
	go func() {
		var sent []*callRow
		for i := range rows {
			if at := rows[i].SentNs; at >= msg.BeginNs && at < msg.EndNs {
				sent = append(sent, &rows[i].callRow)
			}
		}
		ready := make([]*userRow, len(users))
		for i := range users {
			ready[i] = &users[i]
		}
		msg.Calls = len(sent)
		msg.Health = assess(sent, ready, sampled, d.limits())
		err := os.MkdirAll(filepath.Dir(path), 0o755)
		if err == nil {
			all := make([]any, 0, len(rows)+len(messages))
			for _, r := range rows {
				all = append(all, r)
			}
			for _, m := range messages {
				all = append(all, m)
			}
			err = writeNDJSON(path, all)
		}
		d.post(windowEvent{msg: msg, err: err})
	}()
}

func (d *driver) windowWritten(e windowEvent) {
	if e.err != nil {
		d.fail(failure{Phase: "ledger", Reason: e.err.Error()})
		return
	}
	d.lv.measured = append(d.lv.measured, e.msg)
	say(d.stdout, d.stderr, e.msg)
}

func (d *driver) levelCommand(command string) {
	if d.lv == nil || d.phase != "running" {
		d.runnerFail(command + " needs a running levels plan")
		return
	}
	now := clock.Now()
	var ev core.Event
	switch command {
	case "next":
		ev = core.Next{Now: now}
	case "repeat":
		ev = core.Repeat{Now: now}
	case "stop":
		d.endNs = now
		d.drainAfter(now)
		ev = core.Stop{Now: now}
	}
	d.apply(d.mach.Step(ev), nil)
}
