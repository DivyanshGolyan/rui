package null

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"sync"
)

// inbound is one line the generator sends.
type inbound struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	Text  string `json:"text"`
}

type opened struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
}

type accepted struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
}

type errorLine struct {
	Type   string `json:"type"`
	Agent  int    `json:"agent"`
	Turn   int    `json:"turn"`
	Reason string `json:"reason"`
}

// writer is the only goroutine that writes to the socket, so lines never interleave.
type writer struct {
	lines chan writeReq
}

type writeReq struct {
	line []byte
	done chan error
}

func newWriter() *writer {
	return &writer{lines: make(chan writeReq)}
}

func (w *writer) run(ctx context.Context, out io.Writer) {
	for {
		select {
		case <-ctx.Done():
			return
		case req := <-w.lines:
			_, err := out.Write(req.line)
			req.done <- err
		}
	}
}

// send writes one line and returns once the write has finished.
func (w *writer) send(ctx context.Context, msg any) error {
	line, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	req := writeReq{line: append(line, '\n'), done: make(chan error, 1)}
	select {
	case w.lines <- req:
	case <-ctx.Done():
		return ctx.Err()
	}
	return <-req.done
}

// session is the state of one generator connection.
type session struct {
	ctx    context.Context
	w      *writer
	cfg    config
	turns  sync.WaitGroup
	agents map[int]*agent
}

// serve handles the generator connection until it closes, then waits for its turns to end.
func serve(c net.Conn, cfg config) error {
	ctx, cancel := context.WithCancel(context.Background())
	s := &session{ctx: ctx, w: newWriter(), cfg: cfg, agents: map[int]*agent{}}
	go s.w.run(ctx, c)
	defer func() {
		cancel()
		s.turns.Wait()
	}()
	dec := json.NewDecoder(c)
	for {
		var m inbound
		err := dec.Decode(&m)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read socket: %w", err)
		}
		if err := s.handle(m); err != nil {
			return err
		}
	}
}

func (s *session) send(msg any) error {
	return s.w.send(s.ctx, msg)
}

// handle answers one generator line. Turns run in their own goroutines and never write to the socket.
func (s *session) handle(m inbound) error {
	switch m.Type {
	case "open":
		if s.agents[m.Agent] == nil {
			s.openAgent(m.Agent)
		}
		return s.send(opened{Type: "opened", Agent: m.Agent})
	case "submit":
		a := s.agents[m.Agent]
		if a == nil {
			return s.send(errorLine{Type: "error", Agent: m.Agent, Turn: m.Turn,
				Reason: fmt.Sprintf("agent %d is not open", m.Agent)})
		}
		if err := s.send(accepted{Type: "accepted", Agent: m.Agent, Turn: m.Turn}); err != nil {
			return err
		}
		if s.cfg.fault.on("drop-agent", m.Agent) {
			return nil
		}
		s.turns.Add(1)
		go s.runTurn(a, m.Turn, m.Text)
		return nil
	case "close":
		if a := s.agents[m.Agent]; a != nil {
			a.cancel()
			delete(s.agents, m.Agent)
		}
		return nil
	default:
		return fmt.Errorf("unknown message type %q", m.Type)
	}
}
