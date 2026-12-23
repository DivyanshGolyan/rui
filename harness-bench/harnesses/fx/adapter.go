package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"sync"
	"time"
)

type request struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	Text  string `json:"text"`
}

type reply struct {
	Type   string `json:"type"`
	Agent  int    `json:"agent"`
	Turn   *int   `json:"turn,omitempty"`
	Status string `json:"status,omitempty"`
	Reason string `json:"reason,omitempty"`
}

type envelope struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
	Result json.RawMessage `json:"result"`
	Error  *struct {
		Message string `json:"message"`
	} `json:"error"`
}

const (
	initializeID = iota + 1
	newSessionID
)

type agent struct {
	number   int
	cwd      string
	process  *process
	session  string
	nextID   int
	turn     int
	running  bool
	accepted bool
	failure  string
	closed   bool
	dead     error
	done     chan struct{}
}

type adapter struct {
	workDir string
	spawn   spawn
	fatal   chan error

	mu     sync.Mutex
	users  io.Writer
	agents map[int]*agent
	open   int
	all    []*agent
}

func newAdapter(workDir string, spawn spawn) *adapter {
	return &adapter{workDir: workDir, spawn: spawn, fatal: make(chan error, 1), agents: map[int]*agent{}}
}

func (a *adapter) attach(users io.Writer) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.users = users
}

func (a *adapter) fail(err error) {
	select {
	case a.fatal <- err:
	default:
	}
}

func writeLine(w io.Writer, v any) error {
	line, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = w.Write(append(line, '\n'))
	return err
}

func (g *agent) call(id int, method string, params any) error {
	return writeLine(g.process.stdin, map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
}

func (a *adapter) handle(m request) (done bool, err error) {
	switch m.Type {
	case "open":
		return false, a.start(m.Agent)
	case "submit":
		return false, a.submit(m)
	case "close":
		a.mu.Lock()
		defer a.mu.Unlock()
		g := a.agents[m.Agent]
		if g == nil {
			return false, fmt.Errorf("close of agent %d, which is not open", m.Agent)
		}
		delete(a.agents, m.Agent)
		g.closed = true
		a.open--
		g.process.stdin.Close()
		return a.open == 0, nil
	}
	return false, fmt.Errorf("generator sent unknown line type %q", m.Type)
}

func (a *adapter) start(number int) error {
	cwd := filepath.Join(a.workDir, fmt.Sprintf("agent-%d", number))
	p, err := a.spawn(number, cwd)
	if err != nil {
		return fmt.Errorf("start fx for agent %d: %w", number, err)
	}
	g := &agent{number: number, cwd: cwd, process: p, nextID: newSessionID, done: make(chan struct{})}
	a.mu.Lock()
	if a.agents[number] != nil {
		a.mu.Unlock()
		return fmt.Errorf("open of agent %d, which is already open", number)
	}
	a.agents[number] = g
	a.all = append(a.all, g)
	a.open++
	a.mu.Unlock()
	go a.read(g)
	return g.call(initializeID, "initialize", map[string]any{"protocolVersion": 1, "clientCapabilities": map[string]any{}})
}

func (a *adapter) submit(m request) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	g := a.agents[m.Agent]
	if g == nil || g.session == "" || g.running {
		return fmt.Errorf("submit for agent %d, which is not open and idle", m.Agent)
	}
	if g.dead != nil {
		return writeLine(a.users, reply{Type: "error", Agent: m.Agent, Turn: &m.Turn, Reason: g.dead.Error()})
	}
	g.nextID++
	g.turn, g.running, g.accepted, g.failure = m.Turn, true, false, ""
	err := g.call(g.nextID, "session/prompt", map[string]any{
		"sessionId": g.session,
		"prompt":    []map[string]string{{"type": "text", "text": m.Text}},
	})
	if err != nil {
		g.failure = fmt.Sprintf("write to fx: %v", err)
		g.process.cmd.Process.Kill()
	}
	return nil
}

func (a *adapter) read(g *agent) {
	defer close(g.done)
	lines := bufio.NewReader(g.process.out)
	var broken error
	for {
		line, err := lines.ReadBytes('\n')
		if err != nil {
			if !errors.Is(err, io.EOF) {
				broken = err
			}
			break
		}
		if err := a.receive(g, line); err != nil {
			a.fail(fmt.Errorf("agent %d: %w", g.number, err))
		}
	}
	if broken != nil {
		g.process.cmd.Process.Kill()
	}
	status := errors.Join(broken, g.process.cmd.Wait())
	if err := a.exited(g, status); err != nil {
		a.fail(err)
	}
}

func (a *adapter) exited(g *agent, status error) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if g.closed {
		if status != nil {
			return fmt.Errorf("agent %d: fx: %w\n%s", g.number, status, g.process.lastWords())
		}
		return nil
	}
	how := "exit status 0"
	if status != nil {
		how = status.Error()
	}
	g.dead = fmt.Errorf("fx exited: %s: %s", how, g.process.lastWords())
	if g.session == "" {
		return fmt.Errorf("agent %d did not open: %w", g.number, g.dead)
	}
	if !g.running {
		return nil
	}
	g.running = false
	if !g.accepted {
		return writeLine(a.users, reply{Type: "error", Agent: g.number, Turn: &g.turn, Reason: g.dead.Error()})
	}
	return writeLine(a.users, reply{Type: "settled", Agent: g.number, Turn: &g.turn, Status: "failed", Reason: g.dead.Error()})
}

func (a *adapter) receive(g *agent, line []byte) error {
	var e envelope
	if err := json.Unmarshal(line, &e); err != nil {
		return fmt.Errorf("fx sent a bad line: %w", err)
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	switch {
	case e.Method == "":
		return a.answered(g, e, line)
	case e.ID != nil:
		return fmt.Errorf("fx asked for %s, which an unattended run cannot answer: %s", e.Method, e.Params)
	case e.Method == "session/update":
		return a.updated(g, e.Params)
	}
	return nil
}

func (a *adapter) updated(g *agent, params json.RawMessage) error {
	var p struct {
		SessionID string `json:"sessionId"`
		Update    struct {
			Kind string `json:"sessionUpdate"`
			Meta struct {
				Fx struct {
					Recovery *struct {
						Message string `json:"message"`
					} `json:"modelResponseRecovery"`
				} `json:"fx"`
			} `json:"_meta"`
		} `json:"update"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return err
	}
	if !g.running || p.SessionID != g.session || p.Update.Kind == "available_commands_update" {
		return nil
	}
	if r := p.Update.Meta.Fx.Recovery; r != nil && g.failure == "" {
		g.failure = "fx is retrying a model call: " + r.Message
	}
	return a.accept(g)
}

func (a *adapter) accept(g *agent) error {
	if g.accepted {
		return nil
	}
	g.accepted = true
	return writeLine(a.users, reply{Type: "accepted", Agent: g.number, Turn: &g.turn})
}

func (a *adapter) answered(g *agent, e envelope, line []byte) error {
	var id int
	if err := json.Unmarshal(e.ID, &id); err != nil {
		return fmt.Errorf("fx answered an unknown request: %s", line)
	}
	switch {
	case id == initializeID && g.session == "":
		if e.Error != nil {
			return fmt.Errorf("initialize: %s", e.Error.Message)
		}
		return g.call(newSessionID, "session/new", map[string]any{"cwd": g.cwd, "mcpServers": []any{}})
	case id == newSessionID && g.session == "":
		if e.Error != nil {
			return fmt.Errorf("session/new: %s", e.Error.Message)
		}
		var started struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(e.Result, &started); err != nil {
			return err
		}
		if started.SessionID == "" {
			return errors.New("session/new gave no session")
		}
		g.session = started.SessionID
		return writeLine(a.users, reply{Type: "opened", Agent: g.number})
	case id == g.nextID && g.running:
		return a.promptAnswered(g, e)
	}
	return fmt.Errorf("fx answered an unknown request: %s", line)
}

func (a *adapter) promptAnswered(g *agent, e envelope) error {
	settled := reply{Type: "settled", Agent: g.number, Turn: &g.turn, Status: "done"}
	if e.Error != nil {
		g.running = false
		if !g.accepted {
			return writeLine(a.users, reply{Type: "error", Agent: g.number, Turn: &g.turn, Reason: e.Error.Message})
		}
		settled.Status, settled.Reason = "failed", e.Error.Message
		return writeLine(a.users, settled)
	}
	var result struct {
		StopReason string `json:"stopReason"`
	}
	if err := json.Unmarshal(e.Result, &result); err != nil {
		return err
	}
	if err := a.accept(g); err != nil {
		return err
	}
	g.running = false
	if result.StopReason != "end_turn" && g.failure == "" {
		g.failure = "stop reason " + result.StopReason
	}
	if g.failure != "" {
		settled.Status, settled.Reason = "failed", g.failure
	}
	return writeLine(a.users, settled)
}

func (a *adapter) drain() error {
	late := time.After(stopWait)
	for _, g := range a.all {
		select {
		case <-g.done:
		case <-late:
			return fmt.Errorf("agent %d: fx did not stop", g.number)
		}
	}
	select {
	case err := <-a.fatal:
		return err
	default:
		return nil
	}
}

func (a *adapter) stop() {
	a.mu.Lock()
	all := a.all
	a.mu.Unlock()
	for _, g := range all {
		select {
		case <-g.done:
		default:
			g.process.cmd.Process.Kill()
			<-g.done
		}
	}
}
