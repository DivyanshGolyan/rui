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
		wdone:   make(chan struct{}),
		rdone:   make(chan struct{}),
	}
	c.cond = sync.NewCond(&c.mu)
	go c.write()
	go c.read(settled)
	return c, nil
}

type key struct{ agent, turn int }

type waiting struct {
	out  Outcome
	done func(Outcome)
}

func (w *waiting) key() key { return key{w.out.Agent, w.out.Turn} }

func (w *waiting) reject(err error) {
	w.out.Err = err.Error()
	go w.done(w.out)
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
	w := &waiting{out: Outcome{Agent: agent, Turn: turn, ReadyNs: ready}, done: done}
	if err := c.admissionErrorLocked(); err != nil {
		w.reject(err)
		return
	}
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

func (c *line) nextLine() item {
	c.mu.Lock()
	defer c.mu.Unlock()
	for c.err == nil {
		switch {
		case len(c.queue) > 0:
			it := c.queue[0]
			c.queue = c.queue[1:]
			if it.p != nil {
				it.p.out.SubmittedNs = clock.Now()
				c.pending[it.p.key()] = it.p
			}
			return it
		case c.stopping && len(c.opened) > 0:
			agent := c.opened[0]
			c.opened = c.opened[1:]
			return item{line: encode(agentMsg{Type: "close", Agent: agent})}
		case c.stopping && len(c.opening) == 0:
			return item{}
		default:
			c.cond.Wait()
		}
	}
	return item{}
}

func (c *line) write() {
	defer close(c.wdone)
	for {
		it := c.nextLine()
		if it.line == nil {
			return
		}
		n, err := c.conn.Write(it.line)
		if err == nil {
			continue
		}
		reason := c.fail(err)
		if it.p != nil && n < len(it.line) {
			if w := c.takePending(it.p.key()); w != nil {
				w.reject(reason)
			}
		}
		return
	}
}

func (c *line) takePending(k key) *waiting {
	c.mu.Lock()
	defer c.mu.Unlock()
	w := c.pending[k]
	delete(c.pending, k)
	return w
}

type lineReader struct {
	*line
	settled        func(Settlement)
	outstanding    map[key]bool
	settledThrough map[int]int
}

func (c *line) read(settled func(Settlement)) {
	defer close(c.rdone)
	r := lineReader{
		line:           c,
		settled:        settled,
		outstanding:    map[key]bool{},
		settledThrough: map[int]int{},
	}
	reason := c.fail(r.receive())
	c.mu.Lock()
	pending := c.pending
	c.pending = nil
	c.mu.Unlock()
	for _, w := range pending {
		w.reject(reason)
	}
	for k := range r.outstanding {
		settled(Settlement{Agent: k.agent, Turn: k.turn,
			Err: fmt.Sprintf("turn %d of agent %d never settled: %v", k.turn, k.agent, reason)})
	}
}

func (c *lineReader) receive() error {
	sc := bufio.NewScanner(c.conn)
	sc.Buffer(make([]byte, 0, 64<<10), maxLineBytes+1)
	for sc.Scan() {
		now := clock.Now()
		var m message
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			return fmt.Errorf("harness sent a bad line: %w", err)
		}
		if m.Type == "settled" && c.settled != nil {
			if err := c.settle(m, now); err != nil {
				return err
			}
		} else if err := c.answer(m, now); err != nil {
			return err
		}
	}
	if err := sc.Err(); err != nil {
		return err
	}
	return errPeerClosed
}

func (c *lineReader) answer(m message, now int64) error {
	switch m.Type {
	case "opened":
		c.mu.Lock()
		defer c.mu.Unlock()
		if !c.opening[m.Agent] {
			return fmt.Errorf("harness opened agent %d, which was not being opened", m.Agent)
		}
		delete(c.opening, m.Agent)
		c.opened = append(c.opened, m.Agent)
		c.cond.Broadcast()
	case "accepted", "error":
		k := key{m.Agent, m.Turn}
		w := c.takePending(k)
		if w == nil {
			return fmt.Errorf("harness answered turn %d of agent %d, which was not submitted", m.Turn, m.Agent)
		}
		if m.Type == "accepted" {
			w.out.AcceptedNs = now
			if c.settled != nil {
				c.outstanding[k] = true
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

func (c *lineReader) settle(m message, now int64) error {
	k := key{m.Agent, m.Turn}
	var violation error
	if c.outstanding[k] {
		delete(c.outstanding, k)
		c.settledThrough[m.Agent] = m.Turn
		switch m.Status {
		case "done":
		case "failed":
			violation = fmt.Errorf("harness settled turn %d of agent %d as failed: %s", m.Turn, m.Agent, m.Reason)
		default:
			violation = fmt.Errorf("harness settled turn %d of agent %d with unknown status %q", m.Turn, m.Agent, m.Status)
		}
	} else {
		violation = c.unexpectedSettlement(k)
	}
	s := Settlement{Agent: m.Agent, Turn: m.Turn, At: now}
	if violation != nil {
		s.Err = violation.Error()
	}
	c.settled(s)
	return violation
}

func (c *lineReader) unexpectedSettlement(k key) error {
	c.mu.Lock()
	_, submitting := c.pending[k]
	c.mu.Unlock()
	if submitting {
		return fmt.Errorf("harness settled turn %d of agent %d before accepting it", k.turn, k.agent)
	}
	if last, ok := c.settledThrough[k.agent]; ok && k.turn >= 0 && k.turn <= last {
		return fmt.Errorf("harness settled turn %d of agent %d twice", k.turn, k.agent)
	}
	return fmt.Errorf("harness settled turn %d of agent %d, which was not submitted", k.turn, k.agent)
}

func (c *line) fail(err error) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err != nil {
		return c.err
	}
	for _, it := range c.queue {
		if it.p != nil {
			it.p.reject(err)
		}
	}
	c.queue = nil
	if c.stopping && len(c.opening) == 0 && err == errPeerClosed {
		return err
	}
	c.err = err
	c.cond.Broadcast()
	c.conn.Close()
	return err
}
