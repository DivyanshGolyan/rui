package users

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"

	"harnessbench/loadgen/clock"
)

const openWindow = 32

const closeWait = 5 * time.Second

var errClosed = errors.New("client closed before the harness answered")

func DialLine(socket string) (Client, error) {
	conn, err := net.Dial("unix", socket)
	if err != nil {
		return nil, err
	}
	c := &line{
		conn:    conn,
		opening: map[int]bool{},
		pending: map[key]*waiting{},
		wdone:   make(chan struct{}),
		rdone:   make(chan struct{}),
	}
	c.cond = sync.NewCond(&c.mu)
	go c.write()
	go c.read()
	return c, nil
}

type key struct{ agent, turn int }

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

func (c *line) Prepare(agents int) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	for i := 0; i < agents; i++ {
		for len(c.opening) >= openWindow && c.err == nil {
			c.cond.Wait()
		}
		if c.err != nil {
			return c.err
		}
		c.opening[i] = true
		c.enqueueLocked(item{line: encode(agentMsg{Type: "open", Agent: i})})
	}
	for len(c.opening) > 0 && c.err == nil {
		c.cond.Wait()
	}
	return c.err
}

func (c *line) Submit(agent, turn int, text string, done func(Outcome)) {
	ready := clock.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	o := Outcome{Agent: agent, Turn: turn, ReadyNs: ready}
	if c.err != nil {
		o.Err = c.err.Error()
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
	c.mu.Lock()
	if c.err == nil {
		for _, a := range c.opened {
			c.enqueueLocked(item{line: encode(agentMsg{Type: "close", Agent: a})})
		}
	}
	c.stopping = true
	c.cond.Broadcast()
	c.mu.Unlock()

	timer := time.NewTimer(closeWait)
	defer timer.Stop()
	select {
	case <-c.wdone:
	case <-timer.C:
	}

	c.mu.Lock()
	prior := c.err
	c.mu.Unlock()
	c.fail(errClosed)
	<-c.rdone
	return prior
}

func (c *line) enqueueLocked(it item) {
	c.queue = append(c.queue, it)
	c.cond.Broadcast()
}

func (c *line) write() {
	defer close(c.wdone)
	for {
		c.mu.Lock()
		for len(c.queue) == 0 && !c.stopping && c.err == nil {
			c.cond.Wait()
		}
		if c.err != nil || len(c.queue) == 0 {
			c.mu.Unlock()
			return
		}
		it := c.queue[0]
		c.queue = c.queue[1:]
		if it.p != nil {
			it.p.out.SubmittedNs = clock.Now()
		}
		c.mu.Unlock()
		if _, err := c.conn.Write(it.line); err != nil {
			c.fail(err)
			return
		}
	}
}

func (c *line) read() {
	defer close(c.rdone)
	sc := bufio.NewScanner(c.conn)
	for sc.Scan() {
		now := clock.Now()
		var m message
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			c.fail(fmt.Errorf("harness sent a bad line: %w", err))
			return
		}
		if err := c.answer(m, now); err != nil {
			c.fail(err)
			return
		}
	}
	err := sc.Err()
	if err == nil {
		err = errors.New("harness closed the socket")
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
		w.out.AcceptedNs = now
		if m.Type == "error" {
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

func (c *line) fail(err error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err != nil {
		return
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
}
