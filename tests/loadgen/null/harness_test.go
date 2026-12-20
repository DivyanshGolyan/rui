package null

import (
	"bufio"
	"bytes"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"rui/tests/loadgen/codec/responses"
)

// request is one request the fake model received, with the times the server saw it.
type request struct {
	ev      responses.Evidence
	arrived time.Time
	headers time.Time // when the first event of the reply was flushed
	ended   time.Time // when the last event of the reply was flushed
}

// answerFunc builds the reply to a request. responseID is the id the fake model gives that reply.
type answerFunc func(ev responses.Evidence, responseID string) responses.Reply

// fakeModel is an HTTP/2 model over TLS that records every request it receives.
type fakeModel struct {
	t      *testing.T
	srv    *httptest.Server
	answer answerFunc
	gate   chan struct{} // when set, each request waits until it closes before it is answered

	mu    sync.Mutex
	reqs  []request
	conns int
}

func newFakeModel(t *testing.T, answer answerFunc, gate chan struct{}) *fakeModel {
	t.Helper()
	m := &fakeModel{t: t, answer: answer, gate: gate}
	m.srv = httptest.NewUnstartedServer(m)
	m.srv.EnableHTTP2 = true
	m.srv.Config.HTTP2 = &http.HTTP2Config{MaxConcurrentStreams: 100}
	m.srv.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			m.mu.Lock()
			m.conns++
			m.mu.Unlock()
		}
	}
	m.srv.StartTLS()
	t.Cleanup(m.srv.Close)
	return m
}

func (m *fakeModel) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	ev, err := responses.Scan(r.Body)
	if err != nil {
		m.t.Errorf("scan request: %v", err)
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	m.mu.Lock()
	index := len(m.reqs)
	m.reqs = append(m.reqs, request{ev: ev, arrived: time.Now()})
	m.mu.Unlock()
	if m.gate != nil {
		select {
		case <-m.gate:
		case <-time.After(2 * time.Second):
		}
	}
	id := fmt.Sprintf("r%d", index+1)
	events := replyEvents(m.answer(ev, id))
	for _, kv := range responses.Header(id) {
		w.Header().Set(kv[0], kv[1])
	}
	w.WriteHeader(http.StatusOK)
	flusher := w.(http.Flusher)
	for i, e := range events {
		if i == 0 {
			m.stamp(index, func(r *request) { r.headers = time.Now() })
		}
		if i == len(events)-1 {
			// Stamped before the last event leaves, so the client cannot see it first.
			m.stamp(index, func(r *request) { r.ended = time.Now() })
		}
		_, _ = w.Write(e)
		flusher.Flush()
		time.Sleep(time.Millisecond)
	}
}

func (m *fakeModel) stamp(index int, f func(*request)) {
	m.mu.Lock()
	defer m.mu.Unlock()
	f(&m.reqs[index])
}

// requests returns the requests received so far, in arrival order.
func (m *fakeModel) requests() []request {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]request(nil), m.reqs...)
}

func (m *fakeModel) connections() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.conns
}

// waitRequests waits until at least n requests have arrived and returns them all.
func (m *fakeModel) waitRequests(n int, timeout time.Duration) []request {
	m.t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		reqs := m.requests()
		if len(reqs) >= n {
			return reqs
		}
		if time.Now().After(deadline) {
			m.t.Fatalf("got %d requests, want %d", len(reqs), n)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// caFile writes the model's certificate as the CA file the generator trusts.
func (m *fakeModel) caFile(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "ca.pem")
	data := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: m.srv.Certificate().Raw})
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// toolThenAnswer makes the first request of a turn ask for a Bash call running cmd, and answers
// every later request with a final answer.
func toolThenAnswer(cmd string) answerFunc {
	return func(ev responses.Evidence, responseID string) responses.Reply {
		if len(ev.Results) == 0 {
			args, _ := json.Marshal(map[string]string{"cmd": cmd})
			return responses.Reply{ResponseID: responseID, ToolName: "Bash", Arguments: string(args)}
		}
		return responses.Reply{ResponseID: responseID, Text: "done"}
	}
}

// requestsFor returns the requests of agent, found by the "agent N" user text, in arrival order.
func requestsFor(reqs []request, agent int) []request {
	text := fmt.Sprintf("agent %d", agent)
	var out []request
	for _, r := range reqs {
		if r.ev.UserText == text {
			out = append(out, r)
		}
	}
	return out
}

// hostMsg is one line the host sends back to the generator.
type hostMsg struct {
	Type   string `json:"type"`
	Agent  int    `json:"agent"`
	Turn   int    `json:"turn"`
	Reason string `json:"reason"`
}

// nullProc runs Main in a goroutine and plays the generator on its socket.
type nullProc struct {
	t      *testing.T
	conn   net.Conn
	enc    *json.Encoder
	lines  chan hostMsg
	done   chan int
	once   sync.Once
	code   int
	stderr *bytes.Buffer
}

// startNull runs loadgen null against m with extra flags and returns once it is listening.
func startNull(t *testing.T, m *fakeModel, extra ...string) *nullProc {
	t.Helper()
	dir, err := os.MkdirTemp("", "nl") // a short path: unix socket names have a length limit
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "s")
	args := append([]string{"--socket", sock, "--url", m.srv.URL, "--ca", m.caFile(t)}, extra...)
	pr, pw := io.Pipe()
	stderr := &bytes.Buffer{}
	done := make(chan int, 1)
	go func() {
		code := Main(args, pw, stderr)
		pw.Close()
		done <- code
	}()
	got, err := bufio.NewReader(pr).ReadString('\n')
	if err != nil {
		t.Fatalf("no ready line: %v", err)
	}
	if got != ready+"\n" {
		t.Fatalf("ready line is %q", got)
	}
	conn, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	p := &nullProc{t: t, conn: conn, enc: json.NewEncoder(conn), lines: make(chan hostMsg, 4096), done: done, stderr: stderr}
	go func() {
		defer close(p.lines)
		dec := json.NewDecoder(conn)
		for {
			var m hostMsg
			if dec.Decode(&m) != nil {
				return
			}
			p.lines <- m
		}
	}()
	t.Cleanup(func() {
		conn.Close()
		p.wait()
	})
	return p
}

func (p *nullProc) send(v any) {
	p.t.Helper()
	if err := p.enc.Encode(v); err != nil {
		p.t.Fatalf("send: %v", err)
	}
}

func (p *nullProc) open(agent int) {
	p.send(map[string]any{"type": "open", "agent": agent})
}

func (p *nullProc) submit(agent, turn int, text string) {
	p.send(map[string]any{"type": "submit", "agent": agent, "turn": turn, "text": text})
}

// next returns the next line from the host, failing the test if none comes soon.
func (p *nullProc) next() hostMsg {
	p.t.Helper()
	select {
	case m, ok := <-p.lines:
		if !ok {
			p.t.Fatal("host closed the socket")
		}
		return m
	case <-time.After(5 * time.Second):
		p.t.Fatal("no line from host within 5s")
	}
	return hostMsg{}
}

// openAll opens agents 0 to n-1 and checks each is opened.
func (p *nullProc) openAll(n int) {
	p.t.Helper()
	for a := range n {
		p.open(a)
	}
	for range n {
		if m := p.next(); m.Type != "opened" {
			p.t.Fatalf("got %+v, want opened", m)
		}
	}
}

// submitAll gives agents 0 to n-1 a first turn each and checks each is accepted.
func (p *nullProc) submitAll(n int) {
	p.t.Helper()
	for a := range n {
		p.submit(a, 0, fmt.Sprintf("agent %d", a))
	}
	for range n {
		if m := p.next(); m.Type != "accepted" {
			p.t.Fatalf("got %+v, want accepted", m)
		}
	}
}

// finish closes the generator side and returns the exit code.
func (p *nullProc) finish() int {
	p.conn.Close()
	return p.wait()
}

func (p *nullProc) wait() int {
	p.once.Do(func() { p.code = <-p.done })
	return p.code
}

// replyEvents returns every SSE event of r, as the generator would write them.
func replyEvents(r responses.Reply) [][]byte {
	s := responses.NewStream(r)
	events := make([][]byte, s.Len())
	for k := range events {
		events[k] = s.Append(nil, k)
	}
	return events
}
