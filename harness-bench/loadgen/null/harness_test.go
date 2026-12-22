package null

import (
	"bufio"
	"bytes"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"harnessbench/loadgen/codec/responses"
)

type request struct {
	ev      core.Evidence
	arrived time.Time
	headers time.Time
	ended   time.Time
}

type answerFunc func(ev core.Evidence, responseID string) codec.Reply

type fakeModel struct {
	t      *testing.T
	srv    *httptest.Server
	answer answerFunc
	gate   chan struct{}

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
	scanned, err := responses.Codec{}.Scan(r.Body)
	if err != nil {
		m.t.Errorf("scan request: %v", err)
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	ev := scanned.Latest()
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
	for _, kv := range (responses.Codec{}).Header(id) {
		w.Header().Set(kv[0], kv[1])
	}
	w.WriteHeader(http.StatusOK)
	flusher := w.(http.Flusher)
	for i, e := range events {
		if i == 0 {
			m.stamp(index, func(r *request) { r.headers = time.Now() })
		}
		if i == len(events)-1 {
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

func (m *fakeModel) caFile(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "ca.pem")
	data := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: m.srv.Certificate().Raw})
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func toolThenAnswer(cmd string) answerFunc {
	return func(ev core.Evidence, responseID string) codec.Reply {
		if len(ev.Results) == 0 {
			args, _ := json.Marshal(map[string]string{"cmd": cmd})
			return codec.Reply{ResponseID: responseID, ToolName: "Bash", Arguments: string(args)}
		}
		return codec.Reply{ResponseID: responseID, Text: "done"}
	}
}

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

type hostMsg struct {
	Type   string `json:"type"`
	Agent  int    `json:"agent"`
	Turn   int    `json:"turn"`
	Reason string `json:"reason"`
	Status string `json:"status"`
}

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

func startNull(t *testing.T, m *fakeModel, extra ...string) *nullProc {
	t.Helper()
	// POSIX: sockaddr_un.sun_path is short (108 bytes on Linux), so the socket path must stay short.
	dir, err := os.MkdirTemp("", "nl")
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

func (p *nullProc) silent() {
	p.t.Helper()
	select {
	case m := <-p.lines:
		p.t.Fatalf("got %+v, want no more lines", m)
	default:
	}
}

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

func (p *nullProc) finish() int {
	p.conn.Close()
	return p.wait()
}

func (p *nullProc) wait() int {
	p.once.Do(func() { p.code = <-p.done })
	return p.code
}

func replyEvents(r codec.Reply) [][]byte {
	s := responses.NewStream(r)
	events := make([][]byte, s.Len())
	for k := range events {
		events[k] = s.Append(nil, k)
	}
	return events
}
