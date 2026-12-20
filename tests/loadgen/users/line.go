package users

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"

	"rui/tests/loadgen/clock"
)

// openWindow is the most opens the harness may have unanswered at once.
const openWindow = 32

// closeWait bounds how long Close waits for queued lines to be written.
const closeWait = 5 * time.Second

var errClosed = errors.New("client closed before the harness answered")

// DialLine connects to a harness that speaks the users line protocol (contract section 6).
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

// waiting is a submit that is queued or written and not yet answered.
type waiting struct {
	out  Outcome
	done func(Outcome)
}

// item is one queued line. p is set for a submit, whose time is taken just
// before its bytes are written.
type item struct {
	line []byte
	p    *waiting
}

// line is the Client for the line protocol. Every field below mu is guarded by
// it; cond is signalled on every change the writer or Prepare waits for.
type line struct {
	conn net.Conn
	cond *sync.Cond

	mu       sync.Mutex
	queue    []item
	opening  map[int]bool // opens queued or written, not yet opened
	opened   []int        // agents the harness has opened
	pending  map[key]*waiting
	stopping bool  // Close has queued its last line
	err      error // the first failure, or errClosed; sticky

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

// message is any line the harness sends.
type message struct {
	Type   string `json:"type"`
	Agent  int    `json:"agent"`
	Turn   int    `json:"turn"`
	Reason string `json:"reason"`
}

func encode(v any) []byte {
	b, err := json.Marshal(v) // plain structs of strings and ints: cannot fail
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
	c.mu.Lock()
	defer c.mu.Unlock()
	o := Outcome{Agent: agent, Turn: turn}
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
	c.fail(errClosed) // answers what is still waiting and closes the socket
	<-c.rdone
	return prior
}

func (c *line) enqueueLocked(it item) {
	c.queue = append(c.queue, it)
	c.cond.Broadcast()
}

// write is the only goroutine that writes to the socket, so lines never interleave.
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

// read is the only goroutine that reads from the socket.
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

// answer applies one line from the harness.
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

// fail makes err the sticky error: every waiting submit is answered with it and
// the socket is closed. Only the first failure counts.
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
