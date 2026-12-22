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
		Type       string    `json:"type"`
		Level      int       `json:"level"`
		Agents     int       `json:"agents"`
		BeginNs    int64     `json:"begin_ns"`
		EndNs      int64     `json:"end_ns"`
		Calls      int       `json:"calls"`
		IdealCalls int       `json:"ideal_calls"`
		Rows       string    `json:"rows"`
		Health     healthOut `json:"health"`
	}
)

type windowRow struct {
	callRow
	NextReceivedNs int64  `json:"next_received_ns,omitempty"`
	Owed           string `json:"owed,omitempty"`
}

type levelRun struct {
	level    int
	window   *sampler
	calls    []*callRow
	users    []*userRow
	previous []*callRow
	measured []measuredMsg
}

func newLevelRun(agents int) *levelRun {
	return &levelRun{level: -1, previous: make([]*callRow, agents)}
}

func (l *levelRun) received(row *callRow, at int64) {
	row.ReceivedNs = at
	if p := l.previous[row.Agent]; p != nil && p.Turn == row.Turn && p.Call+1 == row.Call {
		p.nextNs = at
	}
	l.previous[row.Agent] = row
	l.calls = append(l.calls, row)
}

func (l *levelRun) snapshot(begin, end int64) ([]windowRow, []userRow) {
	rows := make([]windowRow, 0, len(l.calls))
	calls := l.calls[:0]
	for _, c := range l.calls {
		tool := c.Kind != nil
		if c.SentNs == 0 || c.SentNs >= begin || (tool && (c.nextNs == 0 || c.nextNs >= begin)) {
			calls = append(calls, c)
			if c.ReceivedNs < end {
				rows = append(rows, rowAt(*c, end))
			}
		}
	}
	clear(l.calls[len(calls):])
	l.calls = calls
	var users []userRow
	waiting := l.users[:0]
	for _, u := range l.users {
		if u.ReadyNs == 0 || u.ReadyNs >= begin {
			waiting = append(waiting, u)
			if u.ReadyNs >= begin && u.ReadyNs < end {
				users = append(users, *u)
			}
		}
	}
	clear(l.users[len(waiting):])
	l.users = waiting
	return rows, users
}

func rowAt(c callRow, end int64) windowRow {
	r := windowRow{callRow: c}
	switch {
	case c.SentNs == 0 || c.SentNs >= end:
		r.SentNs, r.Owed = 0, "reply"
	case c.Kind == nil:
	case c.nextNs == 0 || c.nextNs >= end:
		r.Owed = "request"
	default:
		r.NextReceivedNs = c.nextNs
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
	rows, users := d.lv.snapshot(e.BeginNs, e.EndNs)
	msg := measuredMsg{Type: "measured", Level: e.Level, Agents: e.Agents, BeginNs: e.BeginNs, EndNs: e.EndNs,
		IdealCalls: e.IdealCalls, Rows: fmt.Sprintf("levels/%d-%d.ndjson", e.Level, e.Repeat)}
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
			err = writeNDJSON(path, rows)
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
