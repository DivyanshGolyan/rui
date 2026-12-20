package users

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

// wire is a line the client sends, as the fake host reads it.
type wire struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	Text  string `json:"text"`
}

// hostLog is what the fake host saw. Read it only after ended is closed.
type hostLog struct {
	mu      sync.Mutex
	maxHeld int          // most opens and submits it held unanswered at once
	opened  map[int]bool // agents it saw opened
	closes  int          // close lines it read
	ended   chan struct{}
}

// fakeHost serves the line protocol on a unix socket in t.TempDir(). It holds
// opens and submits until batch of them are waiting, or 50 ms pass with none
// arriving, then answers them in reverse order. verdict returns the reason a
// submit is rejected, or "" to accept it; nil accepts everything. If dropAfter
// is more than 0, the host closes the connection on the dropAfter-th submit,
// before answering anything.
func fakeHost(t *testing.T, batch int, verdict func(agent, turn int) string, dropAfter int) (string, *hostLog) {
	t.Helper()
	sock := filepath.Join(t.TempDir(), "users.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	log := &hostLog{opened: map[int]bool{}, ended: make(chan struct{})}
	go func() {
		defer close(log.ended)
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		lines := make(chan wire, 1024)
		go func() {
			defer close(lines)
			sc := bufio.NewScanner(conn)
			for sc.Scan() {
				var w wire
				if json.Unmarshal(sc.Bytes(), &w) == nil {
					lines <- w
				}
			}
		}()
		var held []wire
		submits := 0
		flush := func() {
			for i := len(held) - 1; i >= 0; i-- {
				conn.Write([]byte(answer(held[i], verdict)))
			}
			held = held[:0]
		}
		for {
			var idle <-chan time.Time
			if len(held) > 0 {
				idle = time.After(50 * time.Millisecond)
			}
			select {
			case w, ok := <-lines:
				if !ok {
					flush()
					return
				}
				if w.Type == "close" {
					log.mu.Lock()
					log.closes++
					log.mu.Unlock()
					continue
				}
				if w.Type == "submit" {
					submits++
					if submits == dropAfter {
						return
					}
				}
				held = append(held, w)
				log.mu.Lock()
				if w.Type == "open" {
					log.opened[w.Agent] = true
				}
				if len(held) > log.maxHeld {
					log.maxHeld = len(held)
				}
				log.mu.Unlock()
				if len(held) >= batch {
					flush()
				}
			case <-idle:
				flush()
			}
		}
	}()
	return sock, log
}

// answer is the host's line for one held message.
func answer(w wire, verdict func(agent, turn int) string) string {
	if w.Type == "open" {
		return fmt.Sprintf(`{"type":"opened","agent":%d}`+"\n", w.Agent)
	}
	reason := ""
	if verdict != nil {
		reason = verdict(w.Agent, w.Turn)
	}
	if reason == "" {
		return fmt.Sprintf(`{"type":"accepted","agent":%d,"turn":%d}`+"\n", w.Agent, w.Turn)
	}
	quoted, _ := json.Marshal(reason) // a string cannot fail to encode
	return fmt.Sprintf(`{"type":"error","agent":%d,"turn":%d,"reason":%s}`+"\n", w.Agent, w.Turn, quoted)
}

func dial(t *testing.T, sock string) Client {
	t.Helper()
	c, err := DialLine(sock)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func recvOutcome(t *testing.T, ch <-chan Outcome) Outcome {
	t.Helper()
	select {
	case o := <-ch:
		return o
	case <-time.After(5 * time.Second):
		t.Fatal("no outcome within 5 s")
	}
	return Outcome{}
}

func waitEnded(t *testing.T, log *hostLog) {
	t.Helper()
	select {
	case <-log.ended:
	case <-time.After(5 * time.Second):
		t.Fatal("fake host did not see the connection end")
	}
}

func TestPrepareKeepsAtMost32OpensUnanswered(t *testing.T) {
	// The host waits for 33 lines, so a client that sends more than 32 opens
	// before any answer shows up as 33 held.
	sock, log := fakeHost(t, openWindow+1, nil, 0)
	c := dial(t, sock)
	if err := c.Prepare(100); err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	if err := c.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	waitEnded(t, log)
	log.mu.Lock()
	defer log.mu.Unlock()
	if log.maxHeld != openWindow {
		t.Errorf("host held %d unanswered opens at once, want %d", log.maxHeld, openWindow)
	}
	if len(log.opened) != 100 {
		t.Errorf("host opened %d agents, want 100", len(log.opened))
	}
	if log.closes != 100 {
		t.Errorf("host read %d close lines, want 100", log.closes)
	}
}

func TestAnswersInAnyOrder(t *testing.T) {
	sock, log := fakeHost(t, 3, nil, 0)
	c := dial(t, sock)
	if err := c.Prepare(3); err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	outs := make(chan Outcome, 3)
	for a := 0; a < 3; a++ {
		c.Submit(a, 0, fmt.Sprintf("hello from agent %d", a), func(o Outcome) { outs <- o })
	}
	got := map[int]Outcome{}
	for range 3 {
		o := recvOutcome(t, outs)
		got[o.Agent] = o
	}
	if err := c.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	waitEnded(t, log)
	for a := 0; a < 3; a++ {
		o, ok := got[a]
		if !ok || o.Turn != 0 || o.Err != "" {
			t.Fatalf("agent %d outcome = %+v, want accepted turn 0", a, o)
		}
		if o.SubmittedNs == 0 || o.SubmittedNs > o.AcceptedNs {
			t.Errorf("agent %d submitted %d, accepted %d: want submitted <= accepted", a, o.SubmittedNs, o.AcceptedNs)
		}
	}
	// The host answered in reverse, so the acknowledgements were read in the
	// order 2, 1, 0 although the messages were written 0, 1, 2.
	if !(got[2].AcceptedNs <= got[1].AcceptedNs && got[1].AcceptedNs <= got[0].AcceptedNs) {
		t.Errorf("accepted times %d, %d, %d: want reverse submit order", got[0].AcceptedNs, got[1].AcceptedNs, got[2].AcceptedNs)
	}
}

func TestErrorAnswerFailsOnlyThatMessage(t *testing.T) {
	verdict := func(agent, turn int) string {
		if agent == 1 {
			return "no such agent"
		}
		return ""
	}
	sock, log := fakeHost(t, 2, verdict, 0)
	c := dial(t, sock)
	if err := c.Prepare(2); err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	outs := make(chan Outcome, 2)
	c.Submit(0, 0, "first", func(o Outcome) { outs <- o })
	c.Submit(1, 0, "second", func(o Outcome) { outs <- o })
	got := map[int]Outcome{}
	for range 2 {
		o := recvOutcome(t, outs)
		got[o.Agent] = o
	}
	if got[1].Err != "no such agent" {
		t.Errorf("agent 1 Err = %q, want the harness reason", got[1].Err)
	}
	if got[0].Err != "" {
		t.Errorf("agent 0 Err = %q, want accepted", got[0].Err)
	}
	if err := c.Close(); err != nil {
		t.Errorf("Close after a rejected message: %v", err)
	}
	waitEnded(t, log)
}

func TestHostClosingSocketFailsPendingSubmits(t *testing.T) {
	// The host closes on the second submit without answering either one.
	sock, log := fakeHost(t, 2, nil, 2)
	c := dial(t, sock)
	if err := c.Prepare(2); err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	outs := make(chan Outcome, 3)
	c.Submit(0, 0, "first", func(o Outcome) { outs <- o })
	c.Submit(1, 0, "second", func(o Outcome) { outs <- o })
	for range 2 {
		if o := recvOutcome(t, outs); o.Err == "" {
			t.Errorf("agent %d answered without Err after the host closed the socket", o.Agent)
		}
	}
	// After the failure every new submit is answered with the same error.
	c.Submit(0, 1, "after the failure", func(o Outcome) { outs <- o })
	if o := recvOutcome(t, outs); o.Err == "" {
		t.Errorf("submit after the failure has no Err")
	}
	if err := c.Close(); err == nil {
		t.Errorf("Close after a lost socket returned nil, want the failure")
	}
	waitEnded(t, log)
}
