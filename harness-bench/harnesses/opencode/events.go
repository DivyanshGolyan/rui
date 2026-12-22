package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

var (
	statusEvent = []byte(`"type":"session.status"`)
	errorEvent  = []byte(`"type":"session.error"`)
	dataPrefix  = []byte("data:")
)

type event struct {
	Payload struct {
		Type       string `json:"type"`
		Properties struct {
			SessionID string `json:"sessionID"`
			Status    struct {
				Type string `json:"type"`
			} `json:"status"`
			Error json.RawMessage `json:"error"`
		} `json:"properties"`
	} `json:"payload"`
}

func (a *adapter) subscribe() (io.ReadCloser, error) {
	response, err := a.do("GET", "/global/event", nil)
	if err != nil {
		return nil, err
	}
	return response.Body, nil
}

func (a *adapter) readEvents(stream io.Reader) {
	lines := bufio.NewReaderSize(stream, 64<<10)
	var long []byte
	for {
		line, err := lines.ReadSlice('\n')
		if errors.Is(err, bufio.ErrBufferFull) {
			long = append(long, line...)
			continue
		}
		if err != nil {
			a.fail(fmt.Errorf("event stream: %w", err))
			return
		}
		if len(long) > 0 {
			long = append(long, line...)
			line, long = long, long[:0]
		}
		if err := a.receive(line); err != nil {
			a.fail(err)
		}
	}
}

func (a *adapter) receive(line []byte) error {
	if !bytes.Contains(line, statusEvent) && !bytes.Contains(line, errorEvent) {
		return nil
	}
	data, found := bytes.CutPrefix(line, dataPrefix)
	if !found {
		return fmt.Errorf("unexpected event line: %.200s", line)
	}
	var e event
	if err := json.Unmarshal(data, &e); err != nil {
		return fmt.Errorf("bad event: %w", err)
	}
	p := e.Payload.Properties
	a.mu.Lock()
	defer a.mu.Unlock()
	s := a.sessions[p.SessionID]
	switch e.Payload.Type {
	case "session.status":
		if s == nil || !s.running || s.settled != nil {
			return nil
		}
		switch p.Status.Type {
		case "busy":
			s.busy = true
		case "idle":
			if !s.busy {
				return nil
			}
			return a.finishTurn(s, "done", "")
		}
	case "session.error":
		if s == nil || !s.running {
			return fmt.Errorf("session error outside a turn: %s", p.Error)
		}
		if s.settled == nil {
			return a.finishTurn(s, "failed", string(p.Error))
		}
	}
	return nil
}

func (a *adapter) finishTurn(s *session, status, reason string) error {
	turn := s.turn
	s.settled = &reply{Type: "settled", Agent: s.agent, Turn: &turn, Status: status, Reason: reason}
	return a.settle(s)
}
