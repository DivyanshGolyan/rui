package users

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type wire struct {
	Type  string `json:"type"`
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	Text  string `json:"text"`
}

type hostLog struct {
	mu      sync.Mutex
	maxHeld int
	opened  map[int]bool
	closes  int
	ended   chan struct{}
}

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
	quoted, _ := json.Marshal(reason)
	return fmt.Sprintf(`{"type":"error","agent":%d,"turn":%d,"reason":%s}`+"\n", w.Agent, w.Turn, quoted)
}

func dial(t *testing.T, sock string) Client {
	t.Helper()
	c, err := DialLine(sock, nil)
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

type closeConn struct {
	net.Conn
	write func([]byte) (int, error)
}

func (c closeConn) Write(p []byte) (int, error) { return c.write(p) }

func closingLine(t *testing.T, agents ...int) (*line, net.Conn) {
	t.Helper()
	conn, peer := net.Pipe()
	t.Cleanup(func() { peer.Close() })
	c := &line{conn: conn, opening: map[int]bool{}, opened: agents, pending: map[key]*waiting{}, wdone: make(chan struct{}), rdone: make(chan struct{})}
	c.cond = sync.NewCond(&c.mu)
	return c, peer
}

func TestSettlementDuringWriteFailure(t *testing.T) {
	c, peer := closingLine(t, 0, 1, 2, 3, 4, 5, 6)
	started, resume := make(chan struct{}), make(chan struct{})
	got := make(chan Settlement, 4)
	go c.read(func(s Settlement) {
		if s.Agent == 0 {
			close(started)
			<-resume
		}
		got <- s
	})
	go c.write()
	var results [7]chan Outcome
	submit := func(a int) {
		out := make(chan Outcome, 1)
		results[a] = out
		var answered atomic.Bool
		c.Submit(a, 0, "go", func(o Outcome) {
			if answered.Swap(true) {
				t.Errorf("duplicate outcome for agent %d: %+v", a, o)
				return
			}
			out <- o
		})
	}
	outcome := func(a int) Outcome {
		t.Helper()
		o := recvOutcome(t, results[a])
		if o.Agent != a || o.Turn != 0 || o.ReadyNs == 0 {
			t.Errorf("submission %d = %+v", a, o)
		}
		if (o.AcceptedNs != 0) != (o.Err == "") || (o.SubmittedNs == 0) != (a == 6) {
			t.Errorf("wrong submission timestamps %+v", o)
		}
		return o
	}
	dec := json.NewDecoder(peer)
	for a := range 5 {
		submit(a)
		var w wire
		if err := dec.Decode(&w); err != nil || w.Agent != a {
			t.Fatalf("submit %d = %+v, err = %v", a, w, err)
		}
		if a < 2 {
			if _, err := io.WriteString(peer, answer(w, nil)); err != nil {
				t.Fatal(err)
			}
			if o := outcome(a); o.Err != "" {
				t.Fatal(o)
			}
		}
	}
	if _, err := io.WriteString(peer, `{"type":"settled","agent":0,"turn":0,"status":"done"}
{"type":"accepted","agent":2,"turn":0}
{"type":"error","agent":3,"turn":0,"reason":"busy"}
{"type":"settled","agent":1,"turn":0,"status":"done"}
`); err != nil {
		t.Fatal(err)
	}
	<-started
	submit(5)
	if _, err := io.ReadFull(peer, make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	submit(6)
	peer.Close()
	partial, queued := outcome(5), outcome(6)
	close(resume)
	err := c.Close()
	accepted, rejected, unanswered := outcome(2), outcome(3), outcome(4)
	if err == nil || partial.Err != err.Error() || queued.Err != err.Error() || unanswered.Err != err.Error() {
		t.Errorf("Close = %v, partial = %+v, queued = %+v, unanswered = %+v", err, partial, queued, unanswered)
	}
	if accepted.Err != "" || rejected.Err != "busy" {
		t.Errorf("buffered acceptance = %+v, rejection = %+v", accepted, rejected)
	}
	close(got)
	var agents []int
	for s := range got {
		if s.Agent == 2 {
			if s.Turn != 0 || s.At != 0 || !strings.Contains(s.Err, "never settled") {
				t.Errorf("missing settlement %+v", s)
			}
		} else if s.Err != "" || s.At == 0 || s.Turn != 0 {
			t.Errorf("unexpected settlement %+v", s)
		}
		agents = append(agents, s.Agent)
	}
	slices.Sort(agents)
	if !slices.Equal(agents, []int{0, 1, 2}) {
		t.Errorf("settled agents %v, want 0, 1 and 2 once each", agents)
	}
}

func TestCloseRequiresAllLinesWritten(t *testing.T) {
	for _, tt := range []struct {
		name   string
		agents []int
	}{
		{"peer exits after last close", []int{0}},
		{"peer exits before last close", []int{0, 1}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			c, peer := closingLine(t, tt.agents...)
			conn := c.conn
			c.conn = closeConn{conn, func(p []byte) (int, error) {
				n, err := conn.Write(p)
				<-c.rdone
				return n, err
			}}
			go c.read(nil)
			go c.write()
			done := make(chan error, 1)
			go func() { done <- c.Close() }()
			var msg wire
			if err := json.NewDecoder(peer).Decode(&msg); err != nil || msg.Type != "close" || msg.Agent != 0 {
				t.Fatalf("first close = %+v, err = %v", msg, err)
			}
			peer.Close()
			if err := <-done; (err == nil) != (len(tt.agents) == 1) {
				t.Fatalf("Close after writing one of %d lines = %v", len(tt.agents), err)
			}
		})
	}
}

func TestCloseRequiresWriterToDrain(t *testing.T) {
	c, _ := closingLine(t, 0, 1)
	timeout := make(chan time.Time)
	conn := c.conn
	c.conn = closeConn{conn, func(p []byte) (int, error) {
		close(timeout)
		return conn.Write(p)
	}}
	go c.read(nil)
	go c.write()
	if err := c.closeWithTimeout(timeout); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("Close with a blocked writer = %v, want deadline exceeded", err)
	}
	for worker, done := range map[string]<-chan struct{}{"reader": c.rdone, "writer": c.wdone} {
		select {
		case <-done:
		default:
			t.Errorf("%s still running after Close", worker)
		}
	}
}

func TestCloseDrainsOpensInFlight(t *testing.T) {
	const ready, inFlight = 2, 32
	const admitted = ready + inFlight
	c, peer := closingLine(t)
	go c.read(nil)
	go c.write()
	opened := make(chan error, 1)
	go func() { opened <- c.Open(0, admitted+1) }()
	dec := json.NewDecoder(peer)
	for agent := range admitted {
		var msg wire
		if err := dec.Decode(&msg); err != nil || msg.Type != "open" || msg.Agent != agent {
			t.Fatalf("open %d = %+v, err = %v", agent, msg, err)
		}
		if agent < ready {
			if _, err := io.WriteString(peer, answer(msg, nil)); err != nil {
				t.Fatal(err)
			}
		}
	}
	closed := make(chan error, 1)
	go func() { closed <- c.Close() }()
	var first wire
	if err := dec.Decode(&first); err != nil || first.Type != "close" || first.Agent < 0 || first.Agent >= ready {
		t.Fatalf("first close = %+v, err = %v", first, err)
	}
	late := make(chan Outcome, 1)
	c.Submit(0, 0, "after close", func(o Outcome) { late <- o })
	for agent := admitted - 1; agent >= ready; agent-- {
		if _, err := io.WriteString(peer, answer(wire{Type: "open", Agent: agent}, nil)); err != nil {
			t.Fatal(err)
		}
	}
	seen := map[int]bool{first.Agent: true}
	for {
		var msg wire
		if err := dec.Decode(&msg); err == io.EOF {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		if msg.Type != "close" || msg.Agent < 0 || msg.Agent >= admitted || seen[msg.Agent] {
			t.Errorf("unexpected message during close: %+v", msg)
			continue
		}
		seen[msg.Agent] = true
	}
	if err := <-opened; !errors.Is(err, errClosed) {
		t.Errorf("Open = %v, want interrupted open", err)
	}
	if err := <-closed; err != nil || len(seen) != admitted {
		t.Errorf("Close = %v, got closes for %d of %d agents", err, len(seen), admitted)
	}
	if o := recvOutcome(t, late); o.Err == "" || o.ReadyNs == 0 || o.SubmittedNs != 0 || o.AcceptedNs != 0 {
		t.Errorf("submit during close = %+v", o)
	}
}

func TestCloseRequiresAnswersToIssuedOpens(t *testing.T) {
	for _, peerExits := range []bool{false, true} {
		t.Run(fmt.Sprintf("peerExits=%t", peerExits), func(t *testing.T) {
			c, peer := closingLine(t, 0)
			go c.read(nil)
			go c.write()
			opened := make(chan error, 1)
			go func() { opened <- c.Open(1, 2) }()
			dec := json.NewDecoder(peer)
			var msg wire
			if err := dec.Decode(&msg); err != nil || msg.Type != "open" || msg.Agent != 1 {
				t.Fatalf("open = %+v, err = %v", msg, err)
			}
			timeout := make(chan time.Time)
			closed := make(chan error, 1)
			go func() { closed <- c.closeWithTimeout(timeout) }()
			if err := dec.Decode(&msg); err != nil || msg.Type != "close" || msg.Agent != 0 {
				t.Fatalf("close = %+v, err = %v", msg, err)
			}
			want := os.ErrDeadlineExceeded
			if peerExits {
				want = errPeerClosed
				peer.Close()
			} else {
				close(timeout)
			}
			if err := <-closed; !errors.Is(err, want) {
				t.Errorf("Close = %v, want %v", err, want)
			}
			if err := <-opened; err == nil {
				t.Error("Open succeeded without an answer")
			}
		})
	}
}

func TestOpenKeepsAtMost32OpensUnanswered(t *testing.T) {
	sock, log := fakeHost(t, openWindow+1, nil, 0)
	c := dial(t, sock)
	if err := c.Open(0, 100); err != nil {
		t.Fatalf("Open: %v", err)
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
	if err := c.Open(0, 3); err != nil {
		t.Fatalf("Open: %v", err)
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
		if o.ReadyNs == 0 || o.ReadyNs > o.SubmittedNs || o.SubmittedNs > o.AcceptedNs {
			t.Errorf("agent %d ready %d, submitted %d, accepted %d: want ready <= submitted <= accepted", a, o.ReadyNs, o.SubmittedNs, o.AcceptedNs)
		}
	}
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
	if err := c.Open(0, 2); err != nil {
		t.Fatalf("Open: %v", err)
	}
	outs := make(chan Outcome, 2)
	c.Submit(0, 0, "first", func(o Outcome) { outs <- o })
	c.Submit(1, 0, "second", func(o Outcome) { outs <- o })
	got := map[int]Outcome{}
	for range 2 {
		o := recvOutcome(t, outs)
		got[o.Agent] = o
	}
	if o := got[1]; o.ReadyNs == 0 || o.SubmittedNs < o.ReadyNs || o.AcceptedNs != 0 {
		t.Errorf("rejected message timestamps = %+v", o)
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
	sock, log := fakeHost(t, 2, nil, 2)
	c := dial(t, sock)
	if err := c.Open(0, 2); err != nil {
		t.Fatalf("Open: %v", err)
	}
	outs := make(chan Outcome, 3)
	c.Submit(0, 0, "first", func(o Outcome) { outs <- o })
	c.Submit(1, 0, "second", func(o Outcome) { outs <- o })
	for range 2 {
		if o := recvOutcome(t, outs); o.Err == "" {
			t.Errorf("agent %d answered without Err after the host closed the socket", o.Agent)
		}
	}
	c.Submit(0, 1, "after the failure", func(o Outcome) { outs <- o })
	if o := recvOutcome(t, outs); o.Err == "" {
		t.Errorf("submit after the failure has no Err")
	}
	if err := c.Close(); err == nil {
		t.Errorf("Close after a lost socket returned nil, want the failure")
	}
	waitEnded(t, log)
}

func scriptedHost(t *testing.T, reply func(wire) string) (string, <-chan struct{}) {
	t.Helper()
	sock := filepath.Join(t.TempDir(), "users.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	ended := make(chan struct{})
	t.Cleanup(func() { ln.Close() })
	go func() {
		defer close(ended)
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		sc := bufio.NewScanner(conn)
		for sc.Scan() {
			var w wire
			if json.Unmarshal(sc.Bytes(), &w) != nil {
				return
			}
			switch w.Type {
			case "open":
				io.WriteString(conn, answer(w, nil))
			case "submit":
				io.WriteString(conn, reply(w))
			}
		}
	}()
	return sock, ended
}

func TestSettled(t *testing.T) {
	const (
		accepted = `{"type":"accepted","agent":0,"turn":0}`
		done     = `{"type":"settled","agent":0,"turn":0,"status":"done"}`
	)
	long := `{"type":"settled","agent":0,"turn":0,"status":"done","reason":"` + strings.Repeat("x", maxLineBytes-70) + `"}`
	tests := []struct {
		name  string
		lines []string
		errs  []string
	}{
		{"done", []string{accepted, done}, []string{""}},
		{"a line of nearly 1 MiB", []string{accepted, long}, []string{""}},
		{"failed without reason", []string{accepted, `{"type":"settled","agent":0,"turn":0,"status":"failed"}`},
			[]string{"harness settled turn 0 of agent 0 as failed"}},
		{"failed", []string{accepted, `{"type":"settled","agent":0,"turn":0,"status":"failed","reason":"boom"}`},
			[]string{"harness settled turn 0 of agent 0 as failed: boom"}},
		{"before accepted", []string{done}, []string{"harness settled turn 0 of agent 0 before accepting it"}},
		{"twice", []string{accepted, done, done}, []string{"", "harness settled turn 0 of agent 0 twice"}},
		{"never submitted", []string{accepted, `{"type":"settled","agent":0,"turn":7,"status":"done"}`},
			[]string{"harness settled turn 7 of agent 0, which was not submitted", "turn 0 of agent 0 never settled"}},
		{"unknown status", []string{accepted, `{"type":"settled","agent":0,"turn":0}`},
			[]string{`harness settled turn 0 of agent 0 with unknown status ""`}},
		{"socket lost while unsettled", []string{accepted, "not json"}, []string{"turn 0 of agent 0 never settled"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := make(chan Settlement, 8)
			sock, ended := scriptedHost(t, func(wire) string { return strings.Join(tt.lines, "\n") + "\n" })
			c, err := DialLine(sock, func(s Settlement) { got <- s })
			if err != nil {
				t.Fatal(err)
			}
			if err := c.Open(0, 1); err != nil {
				t.Fatal(err)
			}
			c.Submit(0, 0, "go", func(Outcome) {})
			for _, want := range tt.errs {
				select {
				case s := <-got:
					if s.Agent != 0 || (want == "") != (s.Err == "") || !strings.Contains(s.Err, want) {
						t.Fatalf("settlement %+v, want error %q", s, want)
					}
				case <-time.After(5 * time.Second):
					t.Fatal("no settlement within 5 s")
				}
			}
			failed := tt.errs[len(tt.errs)-1] != ""
			if failed {
				<-ended
			}
			if err := c.Close(); (err != nil) != failed {
				t.Errorf("Close = %v, want failure %t", err, failed)
			}
			close(got)
			for extra := range got {
				t.Errorf("extra settlement %+v", extra)
			}
		})
	}
}

func TestSettlementHistory(t *testing.T) {
	const turns = 64
	for _, tt := range []struct {
		name, last, diagnostic string
		missing                []int
	}{
		{"close", "", "", []int{0}},
		{"earlier turn", `{"type":"settled","agent":0,"turn":0,"status":"done"}`, "settled turn 0 of agent 0 twice", []int{0, 1}},
		{"negative turn", `{"type":"settled","agent":0,"turn":-1,"status":"done"}`, "turn -1 of agent 0, which was not submitted", []int{0, 1}},
		{"future turn", `{"type":"settled","agent":0,"turn":65,"status":"done"}`, "turn 65 of agent 0, which was not submitted", []int{0, 1}},
		{"failed", `{"type":"settled","agent":1,"turn":64,"status":"failed","reason":"offline"}`, "as failed: offline", []int{0}},
		{"unknown", `{"type":"settled","agent":1,"turn":64,"status":"other"}`, `unknown status "other"`, []int{0}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			sock, ended := scriptedHost(t, func(w wire) string {
				reply := answer(w, nil)
				if w.Turn < turns {
					return reply + fmt.Sprintf(`{"type":"settled","agent":%d,"turn":%d,"status":"done"}`+"\n", w.Agent, w.Turn)
				}
				if w.Agent == 1 {
					return reply + tt.last + "\n"
				}
				return reply
			})
			got := make(chan Settlement, 8)
			c, err := DialLine(sock, func(s Settlement) { got <- s })
			if err != nil {
				t.Fatal(err)
			}
			if err := c.Open(0, 2); err != nil {
				t.Fatal(err)
			}
			accepted := make(chan Outcome, 1)
			submit := func(a, n int) {
				c.Submit(a, n, "go", func(o Outcome) { accepted <- o })
				if o := recvOutcome(t, accepted); o.Err != "" || o.Agent != a || o.Turn != n {
					t.Fatal(o)
				}
			}
			for n := range turns {
				for a := range 2 {
					submit(a, n)
					if s := <-got; s.Agent != a || s.Turn != n || s.Err != "" || s.At == 0 {
						t.Fatalf("settlement %+v, want agent %d turn %d done", s, a, n)
					}
				}
			}
			submit(0, turns)
			if tt.last != "" {
				submit(1, turns)
				<-ended
				if s := <-got; s.At == 0 || !strings.Contains(s.Err, tt.diagnostic) {
					t.Fatalf("settlement %+v, want %q", s, tt.diagnostic)
				}
			}
			if err := c.Close(); (err != nil) != (tt.last != "") {
				t.Errorf("Close = %v", err)
			}
			close(got)
			var missing []int
			for s := range got {
				if s.Turn != turns || s.At != 0 || !strings.Contains(s.Err, "never settled") {
					t.Errorf("unexpected settlement %+v", s)
				}
				missing = append(missing, s.Agent)
			}
			slices.Sort(missing)
			if !slices.Equal(missing, tt.missing) {
				t.Errorf("agents with missing settlements %v, want %v", missing, tt.missing)
			}
		})
	}
}

func TestSettledIsUnknownWithoutSettlement(t *testing.T) {
	sock, _ := scriptedHost(t, func(wire) string { return `{"type":"settled","agent":0,"turn":0,"status":"done"}` + "\n" })
	c := dial(t, sock)
	defer c.Close()
	if err := c.Open(0, 1); err != nil {
		t.Fatal(err)
	}
	outs := make(chan Outcome, 1)
	c.Submit(0, 0, "go", func(o Outcome) { outs <- o })
	if o := recvOutcome(t, outs); !strings.Contains(o.Err, "unknown line type") {
		t.Fatalf("outcome %+v, want the settled line refused", o)
	}
}
