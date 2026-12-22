package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"sync"
	"time"
)

const idleConn = 2 * time.Second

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

type session struct {
	id       string
	query    string
	agent    int
	turn     int
	running  bool
	accepted bool
	busy     bool
	settled  *reply
}

type adapter struct {
	workDir       string
	sharedProject bool
	base          string
	password      string
	client        *http.Client
	fatal         chan error

	writeMu sync.Mutex
	users   io.Writer

	mu       sync.Mutex
	agents   map[int]*session
	sessions map[string]*session
	opening  int
}

func newAdapter(workDir, base, password string, sharedProject bool) *adapter {
	return &adapter{
		workDir: workDir, sharedProject: sharedProject, base: base, password: password,
		client: &http.Client{Transport: &http.Transport{MaxIdleConnsPerHost: 256, IdleConnTimeout: idleConn}},
		fatal:  make(chan error, 1),
		agents: map[int]*session{}, sessions: map[string]*session{},
	}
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

func (a *adapter) send(r reply) error {
	line, err := json.Marshal(r)
	if err != nil {
		return err
	}
	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	_, err = a.users.Write(append(line, '\n'))
	return err
}

func (a *adapter) do(method, path string, body any) (*http.Response, error) {
	var data io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		data = bytes.NewReader(encoded)
	}
	r, err := http.NewRequest(method, a.base+path, data)
	if err != nil {
		return nil, err
	}
	r.SetBasicAuth("opencode", a.password)
	if body != nil {
		r.Header.Set("content-type", "application/json")
	}
	response, err := a.client.Do(r)
	if err != nil {
		return nil, err
	}
	if response.StatusCode/100 != 2 {
		defer response.Body.Close()
		message, _ := io.ReadAll(io.LimitReader(response.Body, 2048))
		return nil, fmt.Errorf("%s %s: %s %s", method, path, response.Status, message)
	}
	return response, nil
}

func finish(response *http.Response) {
	io.Copy(io.Discard, response.Body)
	response.Body.Close()
}

func (a *adapter) handle(m request) (done bool, err error) {
	switch m.Type {
	case "open":
		a.mu.Lock()
		a.opening++
		a.mu.Unlock()
		go func() {
			if err := a.open(m.Agent); err != nil {
				a.fail(fmt.Errorf("open agent %d: %w", m.Agent, err))
			}
		}()
		return false, nil
	case "submit":
		return false, a.submit(m)
	case "close":
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.agents[m.Agent] == nil {
			return false, fmt.Errorf("close of agent %d, which is not open", m.Agent)
		}
		delete(a.agents, m.Agent)
		return len(a.agents) == 0 && a.opening == 0, nil
	}
	return false, fmt.Errorf("generator sent unknown line type %q", m.Type)
}

func (a *adapter) open(agent int) error {
	dir := a.workDir
	if !a.sharedProject {
		dir = filepath.Join(dir, fmt.Sprintf("agent-%d", agent))
	}
	query := "?directory=" + url.QueryEscape(dir)
	response, err := a.do("POST", "/session"+query, struct{}{})
	if err != nil {
		return err
	}
	defer finish(response)
	var created struct {
		ID string `json:"id"`
	}
	if err := json.NewDecoder(response.Body).Decode(&created); err != nil {
		return err
	}
	a.mu.Lock()
	if created.ID == "" || a.sessions[created.ID] != nil || a.agents[agent] != nil {
		a.mu.Unlock()
		return errors.New("did not get its own session")
	}
	s := &session{id: created.ID, query: query, agent: agent}
	a.sessions[s.id], a.agents[agent] = s, s
	a.opening--
	a.mu.Unlock()
	return a.send(reply{Type: "opened", Agent: agent})
}

func (a *adapter) submit(m request) error {
	a.mu.Lock()
	s := a.agents[m.Agent]
	if s == nil || s.running {
		a.mu.Unlock()
		return fmt.Errorf("submit for agent %d, which is not open and idle", m.Agent)
	}
	s.turn, s.running, s.accepted, s.busy, s.settled = m.Turn, true, false, false, nil
	a.mu.Unlock()
	go func() {
		if err := a.prompt(s, m); err != nil {
			a.fail(err)
		}
	}()
	return nil
}

func (a *adapter) prompt(s *session, m request) error {
	response, err := a.do("POST", "/session/"+s.id+"/prompt_async"+s.query,
		map[string]any{"parts": []map[string]string{{"type": "text", "text": m.Text}}})
	a.mu.Lock()
	defer a.mu.Unlock()
	if err != nil {
		s.running = false
		return a.send(reply{Type: "error", Agent: m.Agent, Turn: &m.Turn, Reason: err.Error()})
	}
	finish(response)
	s.accepted = true
	if err := a.send(reply{Type: "accepted", Agent: m.Agent, Turn: &m.Turn}); err != nil {
		return err
	}
	return a.settle(s)
}

func (a *adapter) settle(s *session) error {
	if !s.accepted || s.settled == nil {
		return nil
	}
	settled := *s.settled
	s.settled, s.running, s.accepted = nil, false, false
	return a.send(settled)
}
