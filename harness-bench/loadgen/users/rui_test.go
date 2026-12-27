package users

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"sort"
	"sync"
	"testing"
	"time"

	"harnessbench/loadgen/clock"
)

type ruiRequest struct {
	method string
	path   string
	header http.Header
	body   []byte
	raw    []byte
}

type ruiReply struct {
	status int
	body   string
}

type ruiHost struct {
	socket string
	answer func(ruiRequest) ruiReply

	mu      sync.Mutex
	reqs    []ruiRequest
	held    int
	maxHeld int
}

func newRuiHost(t *testing.T, answer func(ruiRequest) ruiReply) *ruiHost {
	t.Helper()
	socket := filepath.Join(t.TempDir(), "host.sock")
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	h := &ruiHost{socket: socket, answer: answer}
	go h.serve(ln)
	return h
}

func (h *ruiHost) serve(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go h.handle(conn)
	}
}

func (h *ruiHost) handle(conn net.Conn) {
	defer conn.Close()
	var seen bytes.Buffer
	br := bufio.NewReader(io.TeeReader(conn, &seen))
	httpReq, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	body, err := io.ReadAll(httpReq.Body)
	if err != nil {
		return
	}
	req := ruiRequest{
		method: httpReq.Method,
		path:   httpReq.URL.Path,
		header: httpReq.Header,
		body:   body,
		raw:    append([]byte(nil), seen.Bytes()...),
	}

	h.mu.Lock()
	h.reqs = append(h.reqs, req)
	h.held++
	if h.held > h.maxHeld {
		h.maxHeld = h.held
	}
	h.mu.Unlock()

	reply := h.answer(req)

	h.mu.Lock()
	h.held--
	h.mu.Unlock()
	if reply.status == 0 {
		return
	}
	fmt.Fprintf(conn, "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
		reply.status, http.StatusText(reply.status), len(reply.body), reply.body)
}

func (h *ruiHost) requests() []ruiRequest {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]ruiRequest(nil), h.reqs...)
}

func (h *ruiHost) maxHeldAtOnce() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.maxHeld
}

func accepted(req ruiRequest) ruiReply {
	var sent struct {
		Key string `json:"key"`
	}
	_ = json.Unmarshal(req.body, &sent)
	return ruiReply{200, `{"answer":{"status":"accepted","session":"session-` + sent.Key + `"}}`}
}

func ruiTestConfig(socket string) RuiConfig {
	return RuiConfig{
		Socket:        socket,
		Store:         "store-1",
		WireVersion:   "7",
		Configuration: json.RawMessage(`{"model":"m"}`),
	}
}

func awaitRuiOutcome(t *testing.T, ch <-chan Outcome) Outcome {
	t.Helper()
	select {
	case o := <-ch:
		return o
	case <-time.After(30 * time.Second):
		t.Fatal("no outcome within 30 s")
	}
	return Outcome{}
}

const wantRuiConfigure = "POST /v1/configure HTTP/1.1\r\n" +
	"Content-Type: application/json\r\n" +
	"X-Rui-Wire-Version: 7\r\n" +
	"Content-Length: 106\r\n\r\n" +
	`{"version":"7","kind":"configure","store":"store-1","key":"c0","session":"","configuration":{"model":"m"}}`

const wantRuiMessage = "POST /v1/message HTTP/1.1\r\n" +
	"Content-Type: application/json\r\n" +
	"X-Rui-Wire-Version: 7\r\n" +
	"X-Rui-Environment-Bytes: 0\r\n" +
	"Content-Length: 127\r\n\r\n" +
	`{"version":"7","kind":"message","store":"store-1","key":"m0-4","session":"session-c0","text":{"state":"value","value":"hello"}}`

func TestRuiOpenConfiguresEveryAgent(t *testing.T) {
	host := newRuiHost(t, accepted)
	c := NewRui(ruiTestConfig(host.socket))
	if err := c.Open(0, 3); err != nil {
		t.Fatal(err)
	}

	var keys []string
	for _, r := range host.requests() {
		if r.method != "POST" || r.path != "/v1/configure" {
			t.Errorf("request %s %s, want POST /v1/configure", r.method, r.path)
		}
		if got := r.header.Get("X-Rui-Wire-Version"); got != "7" {
			t.Errorf("X-Rui-Wire-Version = %q, want 7", got)
		}
		if _, ok := r.header["X-Rui-Environment-Bytes"]; ok {
			t.Error("configure sent X-Rui-Environment-Bytes")
		}
		var got struct {
			Version       string          `json:"version"`
			Kind          string          `json:"kind"`
			Store         string          `json:"store"`
			Key           string          `json:"key"`
			Session       *string         `json:"session"`
			Configuration json.RawMessage `json:"configuration"`
		}
		if err := json.Unmarshal(r.body, &got); err != nil {
			t.Fatal(err)
		}
		if got.Version != "7" || got.Kind != "configure" || got.Store != "store-1" {
			t.Errorf("body header fields = %+v", got)
		}
		if got.Session == nil || *got.Session != "" {
			t.Errorf("configure session = %v, want \"\"", got.Session)
		}
		if string(got.Configuration) != `{"model":"m"}` {
			t.Errorf("configuration = %s, want the given raw JSON", got.Configuration)
		}
		keys = append(keys, got.Key)
	}
	sort.Strings(keys)
	if fmt.Sprint(keys) != "[c0 c1 c2]" {
		t.Errorf("configure keys = %v, want [c0 c1 c2]", keys)
	}
	if err := c.Close(); err != nil {
		t.Errorf("Close = %v", err)
	}
}

func TestRuiRequestBytesArePinned(t *testing.T) {
	host := newRuiHost(t, accepted)
	c := NewRui(ruiTestConfig(host.socket))
	if err := c.Open(0, 1); err != nil {
		t.Fatal(err)
	}
	ch := make(chan Outcome, 1)
	c.Submit(0, 4, "hello", func(o Outcome) { ch <- o })
	o := awaitRuiOutcome(t, ch)
	if o.Err != "" {
		t.Fatalf("submit failed: %s", o.Err)
	}

	reqs := host.requests()
	if len(reqs) != 2 {
		t.Fatalf("got %d requests, want 2", len(reqs))
	}
	if string(reqs[0].raw) != wantRuiConfigure {
		t.Errorf("configure bytes:\n%q\nwant:\n%q", reqs[0].raw, wantRuiConfigure)
	}
	if string(reqs[1].raw) != wantRuiMessage {
		t.Errorf("message bytes:\n%q\nwant:\n%q", reqs[1].raw, wantRuiMessage)
	}
}

func TestRuiSubmitUsesTheAgentSessionAndTimes(t *testing.T) {
	host := newRuiHost(t, accepted)
	c := NewRui(ruiTestConfig(host.socket))
	if err := c.Open(0, 3); err != nil {
		t.Fatal(err)
	}
	ch := make(chan Outcome, 1)
	c.Submit(1, 4, "hello", func(o Outcome) { ch <- o })
	o := awaitRuiOutcome(t, ch)

	if o.Agent != 1 || o.Turn != 4 || o.Err != "" {
		t.Fatalf("outcome = %+v, want agent 1 turn 4 without error", o)
	}
	if o.SubmittedNs <= 0 || o.SubmittedNs > o.AcceptedNs {
		t.Errorf("SubmittedNs = %d, AcceptedNs = %d, want 0 < SubmittedNs <= AcceptedNs",
			o.SubmittedNs, o.AcceptedNs)
	}
	if err := c.Close(); err != nil {
		t.Errorf("Close = %v", err)
	}
}

func TestRuiRefusedRequestsFail(t *testing.T) {
	cases := []struct {
		name  string
		reply ruiReply
		want  string
	}{
		{"rejected", ruiReply{200, `{"answer":{"status":"rejected"}}`}, "rejected"},
		{"server error", ruiReply{500, `{"error":"boom"}`}, "500"},
		{"not json", ruiReply{200, "not json"}, "not json"},
		{"closed without answer", ruiReply{0, ""}, "EOF"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Run("prepare", func(t *testing.T) {
				host := newRuiHost(t, func(ruiRequest) ruiReply { return tc.reply })
				err := NewRui(ruiTestConfig(host.socket)).Open(0, 1)
				if err == nil || !contains(err.Error(), tc.want) {
					t.Fatalf("Open error = %v, want one containing %q", err, tc.want)
				}
			})
			t.Run("submit", func(t *testing.T) {
				host := newRuiHost(t, func(req ruiRequest) ruiReply {
					if req.path == "/v1/configure" {
						return accepted(req)
					}
					return tc.reply
				})
				c := NewRui(ruiTestConfig(host.socket))
				if err := c.Open(0, 2); err != nil {
					t.Fatal(err)
				}
				ch := make(chan Outcome, 1)
				c.Submit(1, 4, "hello", func(o Outcome) { ch <- o })
				o := awaitRuiOutcome(t, ch)
				if !contains(o.Err, "agent 1 turn 4") || !contains(o.Err, tc.want) {
					t.Fatalf("Err = %q, want agent 1 turn 4 and %q", o.Err, tc.want)
				}
			})
		})
	}
}

func contains(s, sub string) bool {
	return bytes.Contains([]byte(s), []byte(sub))
}

func TestRuiConfigurationStopsOnRejection(t *testing.T) {
	const agents = 512
	arrivals := make(chan struct{}, agents)
	reject := make(chan struct{})
	host := newRuiHost(t, func(req ruiRequest) ruiReply {
		arrivals <- struct{}{}
		<-reject
		return ruiReply{400, `{"error":"declined"}`}
	})
	c := NewRui(ruiTestConfig(host.socket))
	opened := make(chan error, 1)
	go func() { opened <- c.Open(0, agents) }()
	for range 32 {
		<-arrivals
	}
	close(reject)
	if err := <-opened; err == nil || !contains(err.Error(), "declined") {
		t.Errorf("Open returned %v", err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if got := len(host.requests()); got != 32 || host.maxHeldAtOnce() != 32 {
		t.Errorf("Host received %d requests, held %d concurrently, want only the first 32", got, host.maxHeldAtOnce())
	}
}

func TestRuiCloseSettlesActiveAndQueuedMessages(t *testing.T) {
	for _, abort := range []bool{false, true} {
		t.Run(fmt.Sprintf("abort=%t", abort), func(t *testing.T) {
			const capacity, n = 32, 100
			arrived := make(chan struct{}, n)
			gate := make(chan struct{})
			release := sync.OnceFunc(func() { close(gate) })
			defer release()
			host := newRuiHost(t, func(req ruiRequest) ruiReply {
				if req.path == "/v1/message" {
					arrived <- struct{}{}
					<-gate
				}
				return accepted(req)
			})
			c := NewRui(ruiTestConfig(host.socket))
			if err := c.Open(0, 1); err != nil {
				t.Fatal(err)
			}
			out := make(chan Outcome, n)
			submit := func(turn int) { c.Submit(0, turn, "hello", func(o Outcome) { out <- o }) }
			for turn := range capacity {
				submit(turn)
			}
			for range capacity {
				<-arrived
			}
			before := clock.Now()
			for turn := capacity; turn < n; turn++ {
				submit(turn)
			}
			if abort {
				if err := c.Close(); err != nil || len(out) != n {
					t.Errorf("Close returned %v with %d of %d outcomes", err, len(out), n)
				}
			}
			released := clock.Now()
			release()
			seen := map[int]bool{}
			for range n {
				o := awaitRuiOutcome(t, out)
				if seen[o.Turn] || o.Turn < 0 || o.Turn >= n || (o.Err != "") != abort {
					t.Errorf("unexpected outcome %+v", o)
				}
				seen[o.Turn] = true
				if abort && o.AcceptedNs != 0 {
					t.Errorf("no Host answer, got acceptance at %d", o.AcceptedNs)
				}
				if o.Turn < capacity {
					if o.SubmittedNs < o.ReadyNs || o.SubmittedNs > before {
						t.Errorf("Host received message before %d, unexpected times %+v", before, o)
					}
					continue
				}
				if o.ReadyNs < before || o.ReadyNs >= released {
					t.Errorf("ready at %d, want between %d and %d", o.ReadyNs, before, released)
				}
				if abort && o.SubmittedNs != 0 {
					t.Errorf("queued message dispatched at %d after close", o.SubmittedNs)
				}
				if !abort && (o.SubmittedNs < released || o.AcceptedNs < o.SubmittedNs) {
					t.Errorf("released at %d, unexpected dispatch times %+v", released, o)
				}
			}
			if !abort {
				if err := c.Close(); err != nil {
					t.Fatal(err)
				}
			}
			want := n - capacity
			if abort {
				want = 0
			}
			if len(arrived) != want || host.maxHeldAtOnce() != capacity || len(out) != 0 {
				t.Errorf("later Host requests %d, want %d, maximum held %d, extra outcomes %d", len(arrived), want, host.maxHeldAtOnce(), len(out))
			}
		})
	}
}
