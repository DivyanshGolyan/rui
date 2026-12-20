package run

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"

	"rui/tests/loadgen/clock"
	"rui/tests/loadgen/core"
	"rui/tests/loadgen/users"
)

// Events the driver loop receives. Handlers and goroutines send these with post;
// only the loop goroutine touches driver state.
type (
	attachedEvent struct {
		client users.Client
		err    error
	}
	requestEvent struct {
		req    core.Request
		answer chan core.Reply
	}
	replyDone struct {
		id         string
		t          timing
		dispatchNs int64
		ev         core.Event
	}
	userDone struct {
		row *userRow
		o   users.Outcome
	}
	failEvent struct {
		f failure
	}
)

// driver owns the run: the machine, the ledger rows and the control channel.
type driver struct {
	plan    *core.Plan
	prof    *core.Profile
	mach    *core.Machine
	planDir string
	harness string
	out     string
	cpus    int
	stdout  io.Writer
	stderr  io.Writer
	srv     *http.Server
	url     string
	caFile  string

	events   chan any
	stop     chan struct{}
	stopOnce sync.Once
	result   int    // -1 until the run ends; then the exit code
	phase    string // idle, attaching, prepared, running

	client   users.Client
	sampler  *sampler
	calls    []*callRow
	byID     map[string]*callRow
	userRows []*userRow

	drained                            bool
	drainedNs, startNs, beginNs, endNs int64
}

// post hands e to the loop. It returns false once the run has stopped.
func (d *driver) post(e any) bool {
	select {
	case d.events <- e:
		return true
	case <-d.stop:
		return false
	}
}

// loop handles events until the run ends and returns the exit code.
func (d *driver) loop() int {
	for d.result < 0 {
		d.handle(<-d.events)
	}
	return d.result
}

func (d *driver) handle(e any) {
	switch e := e.(type) {
	case ctlMsg:
		d.control(e)
	case ctlBad:
		d.runnerFail(e.reason)
	case ctlEOF:
		d.runnerFail("runner closed stdin before seal")
	case attachedEvent:
		d.attached(e)
	case requestEvent:
		d.apply(d.mach.Step(e.req), e.answer)
	case replyDone:
		row := d.byID[e.id]
		if row == nil {
			d.fail(failure{Phase: "internal", Reason: "reply for unknown response " + e.id})
			return
		}
		row.timing = e.t
		row.dispatchNs = e.dispatchNs
		if e.ev != nil {
			d.apply(d.mach.Step(e.ev), nil)
		}
	case userDone:
		e.row.SubmittedNs = e.o.SubmittedNs
		e.row.AcceptedNs = e.o.AcceptedNs
		var ev core.Event = core.Accepted{Agent: e.row.Agent, Turn: e.row.Turn, Now: e.o.AcceptedNs}
		if e.o.Err != "" {
			ev = core.Rejected{Agent: e.row.Agent, Turn: e.row.Turn, Reason: e.o.Err}
		}
		d.apply(d.mach.Step(ev), nil)
	case failEvent:
		d.fail(e.f)
	case core.ArgsWriting:
		if row := d.byID[e.ResponseID]; row != nil {
			now := e.Now
			row.ArgsNs = &now
		}
		d.apply(d.mach.Step(e), nil)
	case core.Event:
		d.apply(d.mach.Step(e), nil)
	default:
		d.fail(failure{Phase: "internal", Reason: fmt.Sprintf("unexpected message %T", e)})
	}
}

// control applies one runner message to the run's phase.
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
		go d.attach(dial)
	case "go":
		if d.phase != "prepared" {
			d.runnerFail("go before the generator was prepared")
			return
		}
		d.phase = "running"
		d.goRun()
	case "seal":
		if d.phase != "running" {
			d.runnerFail("seal before go")
			return
		}
		d.seal()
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

// usersDialer reads the attach message's users object, shaped by the harness
// profile's users kind, and returns how to open that client. Opening runs off the loop.
func (d *driver) usersDialer(raw json.RawMessage) (func() (users.Client, error), error) {
	switch d.prof.Users {
	case "line":
		var l struct {
			Socket string `json:"socket"`
		}
		if err := json.Unmarshal(raw, &l); err != nil || l.Socket == "" {
			return nil, errors.New("attach needs one users socket before go")
		}
		return func() (users.Client, error) { return users.DialLine(l.Socket) }, nil
	case "rui":
		var cfg users.RuiConfig
		if err := json.Unmarshal(raw, &cfg); err != nil || cfg.Socket == "" {
			return nil, errors.New("attach needs one rui socket before go")
		}
		return func() (users.Client, error) { return users.NewRui(cfg), nil }, nil
	}
	return nil, fmt.Errorf("users %q is not built yet", d.prof.Users)
}

// attach opens the users client and prepares the agents. It runs off the loop.
func (d *driver) attach(dial func() (users.Client, error)) {
	client, err := dial()
	if err == nil {
		if perr := client.Prepare(len(d.plan.Agents)); perr != nil {
			_ = client.Close()
			client, err = nil, perr
		}
	}
	if !d.post(attachedEvent{client: client, err: err}) && client != nil {
		_ = client.Close()
	}
}

func (d *driver) attached(e attachedEvent) {
	if e.err != nil {
		d.fail(failure{Phase: "attach", Reason: e.err.Error()})
		return
	}
	d.client = e.client
	d.phase = "prepared"
	say(d.stdout, d.stderr, preparedMsg{Type: "prepared", Agents: len(d.plan.Agents)})
}

// goRun starts the machine and the sampler, then reports the start times.
func (d *driver) goRun() {
	d.sampler = startSampler(d.cpus)
	effs := d.mach.Step(core.Start{Now: clock.Now()})
	d.startNs, d.beginNs, d.endNs = d.mach.Times()
	say(d.stdout, d.stderr, startedMsg{Type: "started", StartNs: d.startNs, BeginNs: d.beginNs, EndNs: d.endNs})
	go d.tick()
	d.apply(effs, nil)
}

// tick feeds the machine a clock tick every 100 ms so deadlines fire on time.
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

// apply carries out machine effects in order. answer is the pending request
// that a Reply effect must answer, or nil when no request is waiting.
func (d *driver) apply(effs []core.Effect, answer chan core.Reply) {
	for _, eff := range effs {
		if d.result >= 0 {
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
			row := &userRow{Agent: e.Agent, Turn: e.Turn, DueNs: e.DueNs}
			d.userRows = append(d.userRows, row)
			d.client.Submit(e.Agent, e.Turn, e.Text, func(o users.Outcome) {
				d.post(userDone{row: row, o: o})
			})
		case core.Reply:
			row := &callRow{Agent: e.Agent, Turn: e.Turn, Call: e.Call, ResponseID: e.ResponseID, Cutoff: e.Cutoff, Proof: "none"}
			if e.Step.Action != nil {
				kind := e.Step.Action.Kind
				row.Kind = &kind
				row.SleepNs = e.Step.Action.SleepNs
			}
			d.calls = append(d.calls, row)
			d.byID[e.ResponseID] = row
			if answer == nil {
				d.fail(failure{Phase: "internal", Reason: "reply with no request"})
				return
			}
			select {
			case answer <- e:
			default:
				d.fail(failure{Phase: "internal", Reason: "two replies for one request"})
				return
			}
			answer = nil
		case core.Proof:
			if row := d.byID[e.ResponseID]; row != nil {
				row.Proof = e.State
			}
		case core.Drained:
			d.drained = true
			d.drainedNs = e.At
			d.sampler.finish()
			say(d.stdout, d.stderr, drainedMsg{Type: "drained", AtNs: e.At})
		case core.Fail:
			d.fail(failureFrom(e.Failure))
		default:
			d.fail(failure{Phase: "internal", Reason: fmt.Sprintf("unexpected effect %T", eff)})
		}
	}
}

// fail ends the run with a failed status, unless it has already ended.
func (d *driver) fail(f failure) {
	if d.result >= 0 {
		return
	}
	d.result = 1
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

func (d *driver) runnerFail(reason string) {
	d.fail(failure{Phase: "runner", Reason: reason})
}

// seal ends a drained run: it writes the ledger and reports the health verdict.
func (d *driver) seal() {
	if !d.drained {
		d.fail(failure{Phase: "runner", Reason: "runner sealed before the run drained"})
		return
	}
	h := assess(d.calls, d.userRows, d.sampler)
	d.result = 0
	if err := d.finish("ok", nil, &h); err != nil {
		d.result = 1
		fmt.Fprintf(d.stderr, "loadgen run: %v\n", err)
		say(d.stdout, d.stderr, &failedOut{
			Type:    "failed",
			failure: failure{Phase: "ledger", Reason: err.Error()},
			Cursors: cursorsOut{List: []cursorOut{}},
		})
		return
	}
	say(d.stdout, d.stderr, finishedMsg{Type: "finished", Status: "ok", Calls: len(d.calls), Health: h.Verdict})
}

// finish stops the handlers, writes the ledger and closes the users client.
// Server shutdown happens in Main, after the loop returns.
func (d *driver) finish(status string, fo *failedOut, h *healthOut) error {
	d.stopOnce.Do(func() { close(d.stop) })
	if d.sampler != nil {
		d.sampler.finish()
	}
	rf := runFile{
		Version:       1,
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
		AuxCalls:      0,
	}
	if fo != nil {
		rf.Failure = fo
	}
	if h != nil {
		rf.Health = h
	}
	err := writeLedger(d.out, d.calls, d.userRows, rf)
	if d.client != nil {
		if cerr := d.client.Close(); cerr != nil {
			fmt.Fprintf(d.stderr, "loadgen run: close users: %v\n", cerr)
		}
		d.client = nil
	}
	return err
}
