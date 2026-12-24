package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"sync"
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

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type envelope struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
	Result json.RawMessage `json:"result"`
	Error  *rpcError       `json:"error"`
}

type answer func(result json.RawMessage, failure *rpcError) error

type thread struct {
	id       string
	agent    int
	turn     int
	running  bool
	accepted bool
	failure  string
	settled  *reply
}

type adapter struct {
	workDir string
	fatal   chan error

	writeMu sync.Mutex
	server  io.Writer
	users   io.Writer

	mu      sync.Mutex
	nextID  int
	pending map[int]answer
	agents  map[int]*thread
	threads map[string]*thread
}

func newAdapter(workDir string, server io.Writer) *adapter {
	return &adapter{workDir: workDir, server: server, fatal: make(chan error, 1),
		pending: map[int]answer{}, agents: map[int]*thread{}, threads: map[string]*thread{}}
}

func (a *adapter) attach(users io.Writer) {
	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	a.users = users
}

func (a *adapter) fail(err error) {
	select {
	case a.fatal <- err:
	default:
	}
}

func (a *adapter) write(toServer bool, v any) error {
	line, err := json.Marshal(v)
	if err != nil {
		return err
	}
	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	w := a.users
	if toServer {
		w = a.server
	}
	_, err = w.Write(append(line, '\n'))
	return err
}

func (a *adapter) call(method string, params any, then answer) error {
	a.mu.Lock()
	a.nextID++
	id := a.nextID
	a.pending[id] = then
	a.mu.Unlock()
	return a.write(true, map[string]any{"id": id, "method": method, "params": params})
}

func (a *adapter) initialize() error {
	done := make(chan struct{})
	err := a.call("initialize", map[string]any{
		"clientInfo":   map[string]string{"name": "bench", "version": "1.0.0"},
		"capabilities": map[string]any{"optOutNotificationMethods": optOut},
	}, func(_ json.RawMessage, failure *rpcError) error {
		if failure != nil {
			return fmt.Errorf("initialize: %s", failure.Message)
		}
		close(done)
		return nil
	})
	if err != nil {
		return err
	}
	<-done
	return a.write(true, map[string]string{"method": "initialized"})
}

func (a *adapter) handle(m request) (done bool, err error) {
	switch m.Type {
	case "open":
		return false, a.open(m.Agent)
	case "submit":
		return false, a.submit(m)
	case "close":
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.agents[m.Agent] == nil {
			return false, fmt.Errorf("close of agent %d, which is not open", m.Agent)
		}
		delete(a.agents, m.Agent)
		return len(a.agents) == 0, nil
	}
	return false, fmt.Errorf("generator sent unknown line type %q", m.Type)
}

func (a *adapter) open(agent int) error {
	a.mu.Lock()
	if a.agents[agent] != nil {
		a.mu.Unlock()
		return fmt.Errorf("agent %d is already open", agent)
	}
	a.agents[agent] = &thread{agent: agent}
	a.mu.Unlock()
	return a.write(false, reply{Type: "opened", Agent: agent})
}

func (a *adapter) submit(m request) error {
	a.mu.Lock()
	t := a.agents[m.Agent]
	if t == nil || t.running {
		a.mu.Unlock()
		return fmt.Errorf("submit for agent %d, which is not open and idle", m.Agent)
	}
	*t = thread{id: t.id, agent: t.agent, turn: m.Turn, running: true}
	started := t.id != ""
	a.mu.Unlock()
	if started {
		return a.startTurn(t, m)
	}
	return a.startThread(t, m)
}

func (a *adapter) startThread(t *thread, m request) error {
	params := map[string]any{
		"cwd":            filepath.Join(a.workDir, fmt.Sprintf("agent-%d", m.Agent)),
		"approvalPolicy": "never",
		"sandbox":        "danger-full-access",
		"ephemeral":      false,
	}
	return a.call("thread/start", params, func(result json.RawMessage, failure *rpcError) error {
		if failure != nil {
			return fmt.Errorf("thread/start for agent %d: %s", m.Agent, failure.Message)
		}
		var started struct {
			Thread struct {
				ID string `json:"id"`
			} `json:"thread"`
			ApprovalPolicy any `json:"approvalPolicy"`
			Sandbox        struct {
				Type string `json:"type"`
			} `json:"sandbox"`
		}
		if err := json.Unmarshal(result, &started); err != nil {
			return err
		}
		if started.ApprovalPolicy != "never" || started.Sandbox.Type != "dangerFullAccess" {
			return fmt.Errorf("agent %d got approval policy %v and sandbox %q", m.Agent, started.ApprovalPolicy, started.Sandbox.Type)
		}
		a.mu.Lock()
		if started.Thread.ID == "" || a.threads[started.Thread.ID] != nil {
			a.mu.Unlock()
			return fmt.Errorf("agent %d did not get its own thread", m.Agent)
		}
		t.id = started.Thread.ID
		a.threads[t.id] = t
		a.mu.Unlock()
		return a.startTurn(t, m)
	})
}

func (a *adapter) startTurn(t *thread, m request) error {
	params := map[string]any{
		"threadId": t.id,
		"input":    []map[string]string{{"type": "text", "text": m.Text}},
	}
	return a.call("turn/start", params, func(_ json.RawMessage, failure *rpcError) error {
		a.mu.Lock()
		defer a.mu.Unlock()
		if failure != nil {
			t.running = false
			return a.write(false, reply{Type: "error", Agent: m.Agent, Turn: &m.Turn, Reason: failure.Message})
		}
		t.accepted = true
		if err := a.write(false, reply{Type: "accepted", Agent: m.Agent, Turn: &m.Turn}); err != nil {
			return err
		}
		return a.settle(t)
	})
}

func (a *adapter) settle(t *thread) error {
	if !t.accepted || t.settled == nil {
		return nil
	}
	settled := *t.settled
	t.settled, t.running, t.accepted = nil, false, false
	return a.write(false, settled)
}

func (a *adapter) readServer(out io.Reader) {
	lines := bufio.NewReader(out)
	for {
		line, err := lines.ReadBytes('\n')
		if err != nil {
			if !errors.Is(err, io.EOF) {
				a.fail(fmt.Errorf("app server output: %w", err))
			}
			return
		}
		if err := a.receive(line); err != nil {
			a.fail(err)
		}
	}
}

func (a *adapter) receive(line []byte) error {
	var e envelope
	if err := json.Unmarshal(line, &e); err != nil {
		return fmt.Errorf("app server sent a bad line: %w", err)
	}
	switch {
	case e.Method == "":
		var id int
		if err := json.Unmarshal(e.ID, &id); err != nil {
			return fmt.Errorf("app server answered an unknown request: %s", line)
		}
		a.mu.Lock()
		then := a.pending[id]
		delete(a.pending, id)
		a.mu.Unlock()
		if then == nil {
			return fmt.Errorf("app server answered an unknown request: %s", line)
		}
		return then(e.Result, e.Error)
	case e.ID != nil:
		return fmt.Errorf("app server asked for %s, which an unattended run cannot answer: %s", e.Method, e.Params)
	case e.Method == "turn/completed":
		return a.turnCompleted(e.Params)
	case e.Method == "error":
		var p struct {
			ThreadID string `json:"threadId"`
			Error    struct {
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := json.Unmarshal(e.Params, &p); err != nil {
			return err
		}
		return a.turnFailed(p.ThreadID, p.Error.Message)
	case e.Method == "model/rerouted":
		var p struct {
			ThreadID  string `json:"threadId"`
			FromModel string `json:"fromModel"`
			ToModel   string `json:"toModel"`
		}
		if err := json.Unmarshal(e.Params, &p); err != nil {
			return err
		}
		return a.turnFailed(p.ThreadID, fmt.Sprintf("model rerouted from %s to %s", p.FromModel, p.ToModel))
	}
	return nil
}

func (a *adapter) turnFailed(id, reason string) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	t := a.threads[id]
	if t == nil || !t.running {
		return fmt.Errorf("outside a turn: %s", reason)
	}
	if t.failure == "" {
		t.failure = reason
	}
	return nil
}

func (a *adapter) turnCompleted(params json.RawMessage) error {
	var p struct {
		ThreadID string `json:"threadId"`
		Turn     struct {
			Status string `json:"status"`
			Error  *struct {
				Message string `json:"message"`
			} `json:"error"`
		} `json:"turn"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	t := a.threads[p.ThreadID]
	if t == nil || !t.running || t.settled != nil {
		return fmt.Errorf("turn completed on thread %s, which has no running turn", p.ThreadID)
	}
	turn := t.turn
	settled := &reply{Type: "settled", Agent: t.agent, Turn: &turn, Status: "done"}
	if p.Turn.Status != "completed" || t.failure != "" {
		settled.Status, settled.Reason = "failed", t.failure
		if settled.Reason == "" && p.Turn.Error != nil {
			settled.Reason = p.Turn.Error.Message
		}
		if settled.Reason == "" {
			settled.Reason = "turn " + p.Turn.Status
		}
	}
	t.settled = settled
	return a.settle(t)
}
