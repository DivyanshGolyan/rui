package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
)

const (
	window        = 32
	maxInputBytes = 4 << 20
)

type state int

const (
	idle state = iota
	submitting
	waiting
)

type agent struct {
	id      int
	session string
	line    *watchLine
	slot    int

	turn    int
	state   state
	reading bool
	again   bool
}

type input struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	Text  string `json:"text"`
}

type output struct {
	Type   string `json:"type"`
	Agent  int    `json:"agent"`
	Turn   *int   `json:"turn,omitempty"`
	Status string `json:"status,omitempty"`
	Reason string `json:"reason,omitempty"`
}

type adapter struct {
	cfg      config
	host     *host
	listener net.Listener
	lines    []*watchLine
	done     chan error
	stopping atomic.Bool

	opens, posts, reads chan struct{}

	mu       sync.Mutex
	agents   map[int]*agent
	sessions map[string]*agent
	closed   int
	turns    int
	observes int

	writeMu sync.Mutex
	conn    net.Conn
}

func newAdapter(cfg config, h *host) *adapter {
	return &adapter{
		cfg: cfg, host: h,
		done:     make(chan error, 1),
		opens:    make(chan struct{}, window),
		posts:    make(chan struct{}, window),
		reads:    make(chan struct{}, window),
		agents:   map[int]*agent{},
		sessions: map[string]*agent{},
	}
}

func (a *adapter) listen() error {
	for range lineCount(a.cfg.Agents) {
		line, err := dialLine(a.host)
		if err != nil {
			return err
		}
		a.lines = append(a.lines, line)
		go func() {
			err := line.read(a.changed, func(sessions []string) {
				for _, s := range sessions {
					a.changed(s)
				}
			})
			if !a.stopping.Load() {
				a.fail(fmt.Errorf("watch line: %w", err))
			}
		}()
	}
	listener, err := net.Listen("unix", a.cfg.Socket)
	if err != nil {
		return err
	}
	a.listener = listener
	return nil
}

func (a *adapter) close() {
	a.stopping.Store(true)
	if a.listener != nil {
		a.listener.Close()
	}
	for _, l := range a.lines {
		l.conn.Close()
	}
}

func (a *adapter) report(w io.Writer, cpu int64) {
	a.mu.Lock()
	defer a.mu.Unlock()
	perTurn := int64(0)
	if a.turns > 0 {
		perTurn = cpu / int64(a.turns)
	}
	fmt.Fprintf(w, "rui-adapter: agents=%d turns=%d observes=%d cpu_us=%d cpu_us_per_turn=%d\n",
		len(a.agents), a.turns, a.observes, cpu, perTurn)
}

func (a *adapter) fail(err error) {
	select {
	case a.done <- err:
	default:
	}
}

func (a *adapter) finish() {
	a.fail(nil)
}

func (a *adapter) send(m output) {
	b, err := json.Marshal(m)
	if err != nil {
		a.fail(err)
		return
	}
	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	if _, err := a.conn.Write(append(b, '\n')); err != nil {
		a.fail(fmt.Errorf("write to generator: %w", err))
	}
}

func (a *adapter) serveGenerator() {
	conn, err := a.listener.Accept()
	if err != nil {
		if !a.stopping.Load() {
			a.fail(err)
		}
		return
	}
	a.writeMu.Lock()
	a.conn = conn
	a.writeMu.Unlock()
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 64*1024), maxInputBytes)
	for lines.Scan() {
		var m input
		if err := json.Unmarshal(lines.Bytes(), &m); err != nil {
			a.fail(fmt.Errorf("generator sent a bad line: %w", err))
			return
		}
		switch m.Type {
		case "open":
			a.opens <- struct{}{}
			go func() {
				defer func() { <-a.opens }()
				a.open(m.Agent)
			}()
		case "submit":
			a.submit(m)
		case "close":
			a.mu.Lock()
			a.closed++
			last := a.closed == a.cfg.Agents
			a.mu.Unlock()
			if last {
				a.finish()
				return
			}
		default:
			a.fail(fmt.Errorf("generator sent unknown line type %q", m.Type))
			return
		}
	}
	a.mu.Lock()
	all := a.closed > 0 && a.closed == len(a.agents)
	a.mu.Unlock()
	if all {
		a.finish()
		return
	}
	a.fail(errors.Join(errors.New("generator closed the socket before the last close"), lines.Err()))
}

func (a *adapter) open(id int) {
	if id < 0 || id >= a.cfg.Agents {
		a.fail(fmt.Errorf("open: agent %d is outside 0..%d", id, a.cfg.Agents-1))
		return
	}
	workspace, err := filepath.Abs(filepath.Join(a.cfg.WorkDir, "agent-"+strconv.Itoa(id)))
	if err == nil {
		err = os.MkdirAll(workspace, 0o755)
	}
	var reply commandReply
	if err == nil {
		err = a.host.post("/v1/configure", configureRequest{
			envelope: a.host.envelope("configure"),
			Key:      "c" + strconv.Itoa(id),
			Configuration: configuration{
				Workspace: workspace, Connection: "codex", Model: a.cfg.Model,
				Tools: []string{"bash"}, PermissionMode: "bypass", Effort: "medium",
			},
		}, &reply)
	}
	if err == nil && (reply.Answer.Status != "accepted" || reply.Answer.Session == "") {
		err = fmt.Errorf("host answered %q", reply.Answer.Status)
	}
	if err != nil {
		a.fail(fmt.Errorf("open agent %d: %w", id, err))
		return
	}
	line := a.lines[id/watchPerLine]
	ag := &agent{id: id, session: reply.Answer.Session, line: line}
	ag.slot = line.add(ag.session)
	a.mu.Lock()
	a.agents[id] = ag
	a.sessions[ag.session] = ag
	a.mu.Unlock()
	a.send(output{Type: "opened", Agent: id})
}

func (a *adapter) submit(m input) {
	a.mu.Lock()
	ag := a.agents[m.Agent]
	busy := ag == nil || ag.state != idle
	if !busy {
		ag.state, ag.turn, ag.again = submitting, m.Turn, false
	}
	a.mu.Unlock()
	if busy {
		a.send(output{Type: "error", Agent: m.Agent, Turn: &m.Turn, Reason: "agent is not open and idle"})
		return
	}
	go a.post(ag, m)
}

func messageKey(agent, turn int) string {
	return "m" + strconv.Itoa(agent) + "-" + strconv.Itoa(turn)
}

func (a *adapter) post(ag *agent, m input) {
	a.posts <- struct{}{}
	var reply commandReply
	err := ag.line.ensureWatched(ag.slot)
	if err == nil {
		err = a.host.post("/v1/message", messageRequest{
			envelope: a.host.envelope("message"),
			Key:      messageKey(m.Agent, m.Turn),
			Session:  ag.session,
			Text:     textValue{State: "value", Value: m.Text},
		}, &reply)
	}
	<-a.posts
	if err == nil && reply.Answer.Status != "accepted" {
		err = fmt.Errorf("host answered %q", reply.Answer.Status)
	}
	if err != nil {
		a.mu.Lock()
		ag.state = idle
		a.mu.Unlock()
		a.send(output{Type: "error", Agent: m.Agent, Turn: &m.Turn, Reason: err.Error()})
		return
	}
	a.send(output{Type: "accepted", Agent: m.Agent, Turn: &m.Turn})
	a.mu.Lock()
	ag.state = waiting
	check := ag.again
	ag.reading = check
	a.mu.Unlock()
	if check {
		a.observe(ag)
	}
}

func (a *adapter) changed(session string) {
	a.mu.Lock()
	ag := a.sessions[session]
	start := false
	if ag != nil && ag.state != idle {
		if ag.state == submitting || ag.reading {
			ag.again = true
		} else {
			ag.reading, start = true, true
		}
	}
	a.mu.Unlock()
	if start {
		go a.observe(ag)
	}
}

func (a *adapter) observe(ag *agent) {
	for {
		a.mu.Lock()
		ag.again = false
		turn := ag.turn
		a.observes++
		a.mu.Unlock()

		var reply observeReply
		a.reads <- struct{}{}
		err := a.host.post("/v1/observe-command", observeRequest{
			envelope: a.host.envelope("observe_command"),
			Key:      messageKey(ag.id, turn),
		}, &reply)
		<-a.reads
		if err != nil {
			if !a.stopping.Load() {
				a.fail(fmt.Errorf("observe agent %d turn %d: %w", ag.id, turn, err))
			}
			return
		}

		settled := settlement(reply)
		a.mu.Lock()
		if settled != nil {
			ag.state, ag.reading = idle, false
			a.turns++
			a.mu.Unlock()
			settled.Agent, settled.Turn = ag.id, &turn
			a.send(*settled)
			return
		}
		if !ag.again {
			ag.reading = false
			a.mu.Unlock()
			return
		}
		a.mu.Unlock()
	}
}

func settlement(reply observeReply) *output {
	o := reply.Observation
	switch o.State {
	case "queued", "processing":
		return nil
	case "completed":
		return &output{Type: "settled", Status: "done"}
	}
	reason := o.Result.Code
	if reason == "" {
		reason = o.Code
	}
	if reason == "" {
		reason = o.State
	}
	if reason == "" {
		reason = o.Status
	}
	return &output{Type: "settled", Status: "failed", Reason: reason}
}
