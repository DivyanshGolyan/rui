package run

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"harnessbench/loadgen/clock"
	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
	"harnessbench/loadgen/users"
)

type (
	attachedEvent struct {
		client users.Client
		err    error
	}
	openedEvent   struct{ err error }
	closedEvent   struct{ err error }
	serverStopped struct{}
	requestEvent  struct {
		parts  []core.Part
		bytes  int
		now    int64
		detail func() string
		answer chan core.Reply
	}
	replyDone struct {
		id         string
		t          timing
		dispatchNs int64
		ev         core.Event
	}
	trailerDone struct {
		id       string
		t        timing
		resetErr error
	}
	settledEvent struct {
		s users.Settlement
	}
	userDone struct {
		row *userRow
		o   users.Outcome
	}
)

type driver struct {
	plan    *core.Plan
	prof    *core.Profile
	codec   codec.Codec
	mach    *core.Machine
	planDir string
	harness string
	out     string
	cpus    int
	stdout  io.Writer
	stderr  io.Writer
	url     string
	caFile  string

	srv        *http.Server
	cancelHTTP context.CancelCauseFunc
	handlers   sync.RWMutex

	events       chan any
	stop         chan struct{}
	pending      int
	pendingCalls map[*callRow]struct{}
	failure      *failure
	phase        string

	client   users.Client
	sampler  *sampler
	calls    []*callRow
	byID     map[string]*callRow
	userRows []*userRow
	byTurn   map[[2]int]*userRow
	lv       *levelRun
	aux      []auxRow
	auxCount map[string]int
	auxIDs   atomic.Int64
	trailers trailerDeadlines

	drainedNs, startNs, beginNs, endNs int64
}

func (d *driver) post(e any) bool {
	select {
	case d.events <- e:
		return true
	case <-d.stop:
		return false
	}
}

func (d *driver) issue(work func() any) {
	d.pending++
	go func() { d.events <- work() }()
}

func (d *driver) busy() bool {
	return d.pending != 0 || len(d.pendingCalls) != 0
}

func (d *driver) loop() int {
	for d.phase != "stopping" || d.busy() {
		d.handle(<-d.events)
		if d.phase == "draining" && !d.busy() {
			d.phase = "drained"
			d.sampler.finish()
			say(d.stdout, d.stderr, drainedMsg{Type: "drained", AtNs: d.drainedNs})
		}
	}
	return d.publish()
}

func (d *driver) handle(e any) {
	switch e := e.(type) {
	case attachedEvent:
		d.pending--
		d.client = e.client
		if d.phase == "stopping" {
			d.closeUsers()
		}
		if e.err != nil {
			d.fail(failure{Phase: "attach", Reason: e.err.Error()})
		} else if d.phase != "stopping" {
			if d.lv == nil {
				d.openUsers(0, len(d.plan.Agents))
			} else {
				d.prepared()
			}
		}
	case openedEvent:
		d.pending--
		if e.err != nil {
			phase := "open"
			if d.lv == nil {
				phase = "attach"
			}
			d.fail(failure{Phase: phase, Reason: e.err.Error()})
		} else if d.phase != "stopping" {
			if d.lv == nil {
				d.prepared()
			} else {
				d.apply(d.mach.Step(core.Opened{Now: clock.Now()}), nil)
			}
		}
	case closedEvent:
		d.pending--
		if e.err != nil {
			if d.failure == nil {
				d.fail(failure{Phase: "close", Reason: e.err.Error()})
			} else {
				fmt.Fprintf(d.stderr, "loadgen run: close users: %v\n", e.err)
			}
		}
	case serverStopped:
		d.pending--
	case windowEvent:
		d.pending--
		d.windowWritten(e)
	case failure:
		d.fail(e)
	case requestEvent:
		if d.phase == "stopping" {
			d.fail(failure{Phase: "request", Reason: "model request during shutdown: " + d.requestDetail(&e)})
			return
		}
		d.apply(d.mach.Step(core.Request{Ev: d.mach.Match(e.parts, e.bytes), Now: e.now}), &e)
	case auxEvent:
		d.auxCall(e)
	case replyDone:
		row := d.byID[e.id]
		if row == nil {
			d.fail(failure{Phase: "internal", Reason: "reply for unknown response " + e.id})
			return
		}
		row.timing = e.t
		row.dispatchNs = e.dispatchNs
		if _, lost := e.ev.(core.Lost); lost {
			delete(d.pendingCalls, row)
		}
		d.observe(e.ev)
	case trailerDone:
		row := d.byID[e.id]
		row.timing = e.t
		delete(d.pendingCalls, row)
		if e.resetErr != nil {
			d.fail(failure{Phase: "serve", ResponseID: e.id, Reason: "reset trailer write deadline: " + e.resetErr.Error()})
		} else if d.phase != "stopping" && e.t.DoneFlushedNs > d.trailerDeadline(e.t.ReceivedNs) {
			d.fail(failure{Phase: "drain", ResponseID: e.id, Reason: "trailer flushed after deadline"})
		}
	case core.Tick:
		if d.phase != "draining" {
			d.observe(e)
			return
		}
		for row := range d.pendingCalls {
			if row.DoneOutcome != "none" && e.Now > d.trailerDeadline(row.ReceivedNs) {
				d.fail(failure{Phase: "drain", Reason: "trailer deadline"})
				return
			}
		}
	case userDone:
		d.pending--
		e.row.ReadyNs = e.o.ReadyNs
		e.row.SubmittedNs = e.o.SubmittedNs
		e.row.AcceptedNs = e.o.AcceptedNs
		var ev core.Event = core.Accepted{Agent: e.row.Agent, Turn: e.row.Turn, Now: e.o.AcceptedNs}
		if e.o.Err != "" {
			ev = core.Rejected{Agent: e.row.Agent, Turn: e.row.Turn, Reason: e.o.Err}
		}
		d.observe(ev)
	case settledEvent:
		now := e.s.At
		if row := d.byTurn[[2]int{e.s.Agent, e.s.Turn}]; row != nil && e.s.Err == "" {
			row.SettledNs = now
			if d.lv != nil {
				d.lv.settled(e.s.Agent, e.s.Turn, now)
			}
		}
		d.observe(core.Settled{Agent: e.s.Agent, Turn: e.s.Turn, Now: now, Err: e.s.Err})
	case core.ArgsWriting:
		if row := d.byID[e.ResponseID]; row != nil {
			now := e.Now
			row.ArgsNs = &now
		}
		d.observe(e)
	default:
		if d.phase != "stopping" {
			d.dispatch(e)
		}
	}
}

func (d *driver) observe(ev core.Event) {
	if d.phase != "stopping" {
		d.apply(d.mach.Step(ev), nil)
		return
	}
	switch e := ev.(type) {
	case core.Lost:
		fmt.Fprintf(d.stderr, "loadgen run: reply %s: %s\n", e.ResponseID, e.Reason)
	case core.Rejected:
		fmt.Fprintf(d.stderr, "loadgen run: submit agent %d turn %d: %s\n", e.Agent, e.Turn, e.Reason)
	case core.Settled:
		if e.Err != "" {
			fmt.Fprintf(d.stderr, "loadgen run: settle agent %d turn %d: %s\n", e.Agent, e.Turn, e.Err)
		}
	}
}

func (d *driver) dispatch(e any) {
	switch e := e.(type) {
	case ctlMsg:
		d.control(e)
	case ctlBad:
		d.runnerFail(e.reason)
	case ctlEOF:
		d.runnerFail("runner closed stdin before seal")
	case core.Event:
		d.apply(d.mach.Step(e), nil)
	default:
		d.fail(failure{Phase: "internal", Reason: fmt.Sprintf("unexpected message %T", e)})
	}
}

func (d *driver) control(m ctlMsg) {
	switch m.Type {
	case "attach":
		if d.phase != "idle" {
			d.runnerFail("attach needs one users socket before go")
			return
		}
		dial, err := d.usersDialer(m.Users)
		if err != nil {
			d.runnerFail(err.Error())
			return
		}
		d.phase = "attaching"
		d.attach(dial)
	case "go":
		if d.phase != "prepared" {
			d.runnerFail("go before the generator was prepared")
			return
		}
		d.phase = "running"
		d.goRun()
	case "next", "repeat", "stop":
		d.levelCommand(m.Type)
	case "seal":
		switch d.phase {
		case "drained":
			d.stopRun()
		case "running", "draining":
			d.runnerFail("runner sealed before the run drained")
		default:
			d.runnerFail("seal before go")
		}
	case "abort":
		reason := m.Reason
		if reason == "" {
			reason = "aborted by the runner"
		}
		d.fail(failure{Phase: "runner", Reason: reason})
	default:
		d.runnerFail(fmt.Sprintf("unknown control message %q", m.Type))
	}
}

func (d *driver) usersDialer(raw json.RawMessage) (func() (users.Client, error), error) {
	switch d.prof.Users {
	case "line":
		var l struct {
			Socket string `json:"socket"`
		}
		if err := json.Unmarshal(raw, &l); err != nil || l.Socket == "" {
			return nil, errors.New("attach needs one users socket before go")
		}
		var settled func(users.Settlement)
		if core.ReportsSettlement(d.plan, d.prof) {
			settled = func(s users.Settlement) { d.events <- settledEvent{s: s} }
		}
		return func() (users.Client, error) { return users.DialLine(l.Socket, settled) }, nil
	case "rui":
		var cfg users.RuiConfig
		if err := json.Unmarshal(raw, &cfg); err != nil || cfg.Socket == "" {
			return nil, errors.New("attach needs one rui socket before go")
		}
		return func() (users.Client, error) { return users.NewRui(cfg), nil }, nil
	}
	return nil, fmt.Errorf("users %q is not built yet", d.prof.Users)
}

func (d *driver) attach(dial func() (users.Client, error)) {
	d.issue(func() any {
		client, err := dial()
		return attachedEvent{client: client, err: err}
	})
}

func (d *driver) openUsers(from, to int) {
	client := d.client
	d.issue(func() any { return openedEvent{err: client.Open(from, to)} })
}

func (d *driver) prepared() {
	d.phase = "prepared"
	say(d.stdout, d.stderr, preparedMsg{Type: "prepared", Agents: len(d.plan.Agents)})
}

func (d *driver) goRun() {
	go d.tick()
	if d.lv != nil {
		d.sampler = startSampler(d.cpus)
		d.startNs = clock.Now()
		d.apply(d.mach.Step(core.Start{Now: d.startNs}), nil)
		return
	}
	if turns := d.plan.HistoryTurns(); turns > 0 {
		say(d.stdout, d.stderr, seedingMsg{Type: "seeding", Turns: turns})
		d.apply(d.mach.Step(core.Seed{Now: clock.Now()}), nil)
		return
	}
	d.start()
}

func (d *driver) start() {
	d.sampler = startSampler(d.cpus)
	effs := d.mach.Step(core.Start{Now: clock.Now()})
	d.startNs, d.beginNs, d.endNs = d.mach.Times()
	if d.plan.Header.Mode == "timed" {
		d.drainAfter(d.endNs)
	}
	say(d.stdout, d.stderr, startedMsg{Type: "started", StartNs: d.startNs, BeginNs: d.beginNs, EndNs: d.endNs})
	d.apply(effs, nil)
}

type trailerDeadlines struct {
	mu      sync.Mutex
	by      int64
	changed chan struct{}
	active  map[*http.ResponseController]int64
}

func (d *driver) trailerDeadline(received int64) int64 {
	by := received + d.plan.Header.TurnTimeoutNs
	if d.trailers.by != 0 {
		return min(by, d.trailers.by)
	}
	return by
}

func (d *driver) drainAfter(end int64) {
	t := &d.trailers
	t.mu.Lock()
	t.by = end + d.plan.Header.DrainNs
	if t.changed != nil {
		close(t.changed)
		t.changed = nil
	}
	var errs []error
	for rc, requestBy := range t.active {
		if t.by < requestBy {
			if err := rc.SetWriteDeadline(clock.At(t.by)); err != nil {
				errs = append(errs, err)
			}
		}
	}
	t.active = nil
	t.mu.Unlock()
	if err := errors.Join(errs...); err != nil {
		d.fail(failure{Phase: "serve", Reason: "shorten trailer write deadline: " + err.Error()})
	}
}

func (d *driver) tick() {
	t := time.NewTicker(100 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-d.stop:
			return
		case <-t.C:
			if !d.post(core.Tick{Now: clock.Now()}) {
				return
			}
		}
	}
}

func (d *driver) apply(effs []core.Effect, request *requestEvent) {
	for _, eff := range effs {
		if d.phase == "stopping" {
			return
		}
		switch e := eff.(type) {
		case core.SubmitAt:
			agent := e.Agent
			time.AfterFunc(time.Duration(e.At-clock.Now()), func() {
				d.post(core.Due{Agent: agent, Now: clock.Now()})
			})
		case core.Submit:
			if d.client == nil {
				d.fail(failure{Phase: "internal", Reason: "submit before the users client attached"})
				return
			}
			row := &userRow{Agent: e.Agent, Turn: e.Turn, DueNs: e.DueNs, History: e.History}
			d.userRows = append(d.userRows, row)
			if d.lv != nil {
				d.lv.submitted(row)
			}
			d.byTurn[[2]int{e.Agent, e.Turn}] = row
			d.pending++
			d.client.Submit(e.Agent, e.Turn, e.Text, func(o users.Outcome) {
				d.events <- userDone{row: row, o: o}
			})
		case core.Reply:
			if request == nil || request.answer == nil {
				d.fail(failure{Phase: "internal", Reason: "reply with no request"})
				return
			}
			row := &callRow{Agent: e.Agent, Turn: e.Turn, Call: e.Call, ResponseID: e.ResponseID, Cutoff: e.Cutoff, Proof: "none", History: e.Step.History}
			if e.Step.Action != nil {
				kind := e.Step.Action.Kind
				row.Kind = &kind
				row.SleepNs = e.Step.Action.SleepNs
			}
			d.calls = append(d.calls, row)
			d.byID[e.ResponseID] = row
			if d.lv != nil {
				d.lv.received(row, request.now)
			}
			if d.pendingCalls == nil {
				d.pendingCalls = make(map[*callRow]struct{})
			}
			d.pendingCalls[row] = struct{}{}
			request.answer <- e
			request = nil
		case core.Proof:
			if row := d.byID[e.ResponseID]; row != nil {
				row.Proof = e.State
			}
		case core.Open:
			d.openLevel(e)
		case core.Measuring:
			d.measuring(e)
		case core.Measured:
			d.closeWindow(e)
		case core.Seeded:
			d.start()
		case core.Drained:
			d.phase = "draining"
			d.drainedNs = e.At
		case core.Fail:
			f := failureFrom(e.Failure)
			if f.Phase == "request" && !e.Explained && request != nil {
				f.Reason += ": " + d.requestDetail(request)
			}
			d.fail(f)
		default:
			d.fail(failure{Phase: "internal", Reason: fmt.Sprintf("unexpected effect %T", eff)})
		}
	}
}

func (d *driver) requestDetail(request *requestEvent) string {
	return request.detail() + d.neighbours(request.parts)
}

func (d *driver) neighbours(parts []core.Part) string {
	var detail string
	var result *callRow
	texts := make(map[string]int)
	for i, part := range parts {
		if part.Result == nil {
			texts[part.Text] = i + 1
			if strings.HasPrefix(part.Text, "[Rui: background Action ") && strings.Contains(part.Text, "reached its final Resolution") {
				detail = " background final"
			}
		} else if id, ok := strings.CutSuffix(part.Result.CallID, "-call"); ok {
			if row := d.byID[id]; row != nil && row.Kind != nil {
				result = row
			}
		}
	}
	var prompt *core.Step
	last := 0
	for _, rows := range d.plan.Agents {
		for i := range rows {
			if at := texts[rows[i].Prompt]; rows[i].Call == 0 && at > last {
				last, prompt = at, &rows[i]
			}
		}
	}
	if prompt != nil {
		c := d.mach.Cursor(prompt.Agent)
		detail += fmt.Sprintf(" prompt agent %d turn %d (now turn %d %s)", prompt.Agent, prompt.Turn, c.Turn, c.State)
	}
	if result != nil {
		c := d.mach.Cursor(result.Agent)
		detail += fmt.Sprintf(" result %s agent %d turn %d call %d (now turn %d %s)", result.ResponseID, result.Agent, result.Turn, result.Call, c.Turn, c.State)
	}
	return detail
}

func (d *driver) fail(f failure) {
	if d.failure != nil {
		fmt.Fprintf(d.stderr, "loadgen run: %s: %s\n", f.Phase, f.Reason)
		return
	}
	d.failure = &f
	if d.phase != "stopping" {
		d.stopRun()
	}
}

func (d *driver) runnerFail(reason string) {
	d.fail(failure{Phase: "runner", Reason: reason})
}

func (d *driver) stopRun() {
	d.phase = "stopping"
	close(d.stop)
	d.closeUsers()
	d.issue(func() any {
		d.shutdown()
		return serverStopped{}
	})
	if d.sampler != nil {
		d.sampler.finish()
	}
	if d.lv != nil && d.lv.window != nil {
		d.lv.window.finish()
	}
}

func (d *driver) closeUsers() {
	if client := d.client; client != nil {
		d.client = nil
		d.issue(func() any { return closedEvent{err: client.Close()} })
	}
}

func (d *driver) reportFailure(f failure) {
	if d.lv != nil && d.lv.level >= 0 {
		level := d.lv.level
		f.Level = &level
	}
	list, total := d.mach.Cursors(50)
	co := cursorsOut{List: []cursorOut{}, Total: total}
	for _, c := range list {
		co.List = append(co.List, cursorOut{Agent: c.Agent, Turn: c.Turn, State: c.State, Owed: c.Owed})
	}
	fo := &failedOut{Type: "failed", failure: f, Cursors: co}
	if err := d.finish("failed", fo, nil); err != nil {
		fmt.Fprintf(d.stderr, "loadgen run: %v\n", err)
	}
	say(d.stdout, d.stderr, fo)
}

func (d *driver) publish() int {
	if d.failure != nil {
		d.reportFailure(*d.failure)
		return 1
	}
	h := assess(d.calls, d.userRows, d.sampler, d.limits())
	if err := d.finish("ok", nil, &h); err != nil {
		fmt.Fprintf(d.stderr, "loadgen run: %v\n", err)
		say(d.stdout, d.stderr, &failedOut{
			Type:    "failed",
			failure: failure{Phase: "ledger", Reason: err.Error()},
			Cursors: cursorsOut{List: []cursorOut{}},
		})
		return 1
	}
	say(d.stdout, d.stderr, finishedMsg{Type: "finished", Status: "ok", Calls: len(d.calls), Health: h.Verdict})
	return 0
}

func (d *driver) finish(status string, fo *failedOut, h *healthOut) error {
	rf := runFile{
		Version:       ledgerVersion,
		Status:        status,
		PlanDigest:    d.plan.Digest,
		HarnessDigest: d.prof.Digest,
		Build:         buildID(),
		Parameters:    parameters{Cpus: d.cpus, Plan: d.planDir, Harness: d.harness},
		StartNs:       d.startNs,
		BeginNs:       d.beginNs,
		EndNs:         d.endNs,
		DrainedNs:     d.drainedNs,
		Calls:         len(d.calls),
		AuxCalls:      len(d.aux),
	}
	if fo != nil {
		rf.Failure = fo
	}
	if h == nil && d.sampler != nil {
		partial := assess(d.calls, d.userRows, d.sampler, d.limits())
		h = &partial
	}
	rf.Health = h
	if d.lv != nil {
		rf.Levels = d.lv.measured
	}
	return writeLedger(d.out, d.calls, d.userRows, d.aux, rf)
}

func (d *driver) limits() limitsOut {
	if d.plan.Header.Mode == "levels" {
		return breakingLimits
	}
	return timingLimits
}
