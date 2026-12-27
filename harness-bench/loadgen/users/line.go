package users

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"sync"
	"time"

	"harnessbench/loadgen/clock"
)

const openWindow = 32

const maxLineBytes = 1 << 20

const closeWait = 5 * time.Second

var (
	errClosed     = errors.New("client closed before the harness answered")
	errPeerClosed = errors.New("harness closed the socket")
)

func DialLine(socket string, settled func(Settlement)) (Client, error) {
	conn, err := net.Dial("unix", socket)
	if err != nil {
		return nil, err
	}
	c := &line{
		conn:    conn,
		opening: map[int]bool{},
		pending: map[key]*waiting{},
		settled: settled,
		turns:   map[key]turnState{},
		wdone:   make(chan struct{}),
		rdone:   make(chan struct{}),
	}
	c.cond = sync.NewCond(&c.mu)
	go c.write()
	go c.read()
	return c, nil
}

type key struct{ agent, turn int }

type turnState int

const (
	turnUnsettled turnState = iota + 1
	turnSettled
)

type waiting struct {
	out  Outcome
	done func(Outcome)
}

type item struct {
	line []byte
	p    *waiting
}

type line struct {
	conn net.Conn
	cond *sync.Cond

	mu       sync.Mutex
	queue    []item
	opening  map[int]bool
	opened   []int
	pending  map[key]*waiting
	stopping bool
	err      error

	settled func(Settlement)
	turns   map[key]turnState

	wdone, rdone chan struct{}
}

type agentMsg struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
}

type submitMsg struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	Text  string `json:"text"`
}

type message struct {
	Type   string `json:"type"`
	Status string `json:"status"`
	Agent  int    `json:"agent"`
	Turn   int    `json:"turn"`
	Reason string `json:"reason"`
}

func encode(v any) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return append(b, '\n')
}

func (c *line) admissionErrorLocked() error {
	if c.err != nil {
		return c.err
	}
	if c.stopping {
		return errClosed
	}
	return nil
}

func (c *line) Open(from, to int) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	for {
		if err := c.admissionErrorLocked(); err != nil {
			return err
		}
		for from < to && len(c.opening) < openWindow {
			c.opening[from] = true
			c.enqueueLocked(item{line: encode(agentMsg{Type: "open", Agent: from})})
			from++
		}
		if len(c.opening) == 0 {
			return nil
		}
		c.cond.Wait()
	}
}

func (c *line) Submit(agent, turn int, text string, done func(Outcome)) {
	ready := clock.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	o := Outcome{Agent: agent, Turn: turn, ReadyNs: ready}
	if err := c.admissionErrorLocked(); err != nil {
		o.Err = err.Error()
		go done(o)
		return
	}
	w := &waiting{out: o, done: done}
	c.pending[key{agent, turn}] = w
	c.enqueueLocked(item{
		line: encode(submitMsg{Type: "submit", Agent: agent, Turn: turn, Text: text}),
		p:    w,
	})
}

func (c *line) Close() error {
	return c.closeWithTimeout(time.After(closeWait))
}

func (c *line) closeWithTimeout(timeout <-chan time.Time) error {
	c.mu.Lock()
	c.stopping = true
	c.cond.Broadcast()
	c.mu.Unlock()

	select {
	case <-c.wdone:
		c.fail(errClosed)
	case <-timeout:
		c.fail(fmt.Errorf("write close messages: %w", os.ErrDeadlineExceeded))
		<-c.wdone
	}
	<-c.rdone
	if c.err == errClosed {
		return nil
	}
	return c.err
}

func (c *line) enqueueLocked(it item) {
	c.queue = append(c.queue, it)
	c.cond.Broadcast()
}

func (c *line) nextLine() []byte {
	c.mu.Lock()
	defer c.mu.Unlock()
	for c.err == nil {
		switch {
		case len(c.queue) > 0:
			it := c.queue[0]
			c.queue = c.queue[1:]
			if it.p != nil {
				it.p.out.SubmittedNs = clock.Now()
			}
			return it.line
		case c.stopping && len(c.opened) > 0:
			agent := c.opened[0]
			c.opened = c.opened[1:]
			return encode(agentMsg{Type: "close", Agent: agent})
		case c.stopping && len(c.opening) == 0:
			return nil
		default:
			c.cond.Wait()
		}
	}
	return nil
}

func (c *line) write() {
	defer close(c.wdone)
	for {
		data := c.nextLine()
		if data == nil {
			return
		}
		if _, err := c.conn.Write(data); err != nil {
			c.fail(err)
			return
		}
	}
}

func (c *line) read() {
	defer close(c.rdone)
	sc := bufio.NewScanner(c.conn)
	sc.Buffer(make([]byte, 0, 64<<10), maxLineBytes+1)
	for sc.Scan() {
		now := clock.Now()
		var m message
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			c.fail(fmt.Errorf("harness sent a bad line: %w", err))
			return
		}
		if m.Type == "settled" && c.settled != nil {
			err := c.settle(m, now)
			if err != nil {
				c.fail(err)
				return
			}
			continue
		}
		if err := c.answer(m, now); err != nil {
			c.fail(err)
			return
		}
	}
	err := sc.Err()
	if err == nil {
		err = errPeerClosed
	}
	c.fail(err)
}

func (c *line) answer(m message, now int64) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch m.Type {
	case "opened":
		if !c.opening[m.Agent] {
			return fmt.Errorf("harness opened agent %d, which was not being opened", m.Agent)
		}
		delete(c.opening, m.Agent)
		c.opened = append(c.opened, m.Agent)
		c.cond.Broadcast()
	case "accepted", "error":
		k := key{m.Agent, m.Turn}
		w, ok := c.pending[k]
		if !ok {
			return fmt.Errorf("harness answered turn %d of agent %d, which was not submitted", m.Turn, m.Agent)
		}
		delete(c.pending, k)
		if m.Type == "accepted" {
			w.out.AcceptedNs = now
			if c.settled != nil {
				c.turns[k] = turnUnsettled
			}
		} else {
			w.out.Err = m.Reason
			if w.out.Err == "" {
				w.out.Err = "rejected"
			}
		}
		go w.done(w.out)
	default:
		return fmt.Errorf("harness sent unknown line type %q", m.Type)
	}
	return nil
}

func (c *line) settle(m message, now int64) error {
	k := key{m.Agent, m.Turn}
	s := Settlement{Agent: m.Agent, Turn: m.Turn, At: now}
	c.mu.Lock()
	_, submitting := c.pending[k]
	state := c.turns[k]
	var violation error
	switch {
	case submitting:
		violation = fmt.Errorf("harness settled turn %d of agent %d before accepting it", m.Turn, m.Agent)
	case state == turnSettled:
		violation = fmt.Errorf("harness settled turn %d of agent %d twice", m.Turn, m.Agent)
	case state != turnUnsettled:
		violation = fmt.Errorf("harness settled turn %d of agent %d, which was not submitted", m.Turn, m.Agent)
	case m.Status == "failed":
		violation = fmt.Errorf("harness settled turn %d of agent %d as failed: %s", m.Turn, m.Agent, m.Reason)
	case m.Status != "done":
		violation = fmt.Errorf("harness settled turn %d of agent %d with unknown status %q", m.Turn, m.Agent, m.Status)
	default:
		c.turns[k] = turnSettled
	}
	c.mu.Unlock()
	if violation != nil {
		s.Err = violation.Error()
	}
	c.settled(s)
	return violation
}

func (c *line) fail(err error) {
	for _, s := range c.close(err) {
		c.settled(s)
	}
}

func (c *line) close(err error) (lost []Settlement) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err != nil || (c.stopping && len(c.opening) == 0 && err == errPeerClosed) {
		return nil
	}
	if !c.stopping {
		for k, state := range c.turns {
			if state == turnUnsettled {
				lost = append(lost, Settlement{Agent: k.agent, Turn: k.turn,
					Err: fmt.Sprintf("turn %d of agent %d never settled: %v", k.turn, k.agent, err)})
			}
		}
	}
	c.err = err
	c.queue = nil
	for k, w := range c.pending {
		delete(c.pending, k)
		w.out.Err = err.Error()
		go w.done(w.out)
	}
	c.cond.Broadcast()
	c.conn.Close()
	return lost
}
