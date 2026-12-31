package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const (
	toolPrompt = "USE-TOOL"
	failPrompt = "FAIL"
)

type model struct {
	directory string
	mu        sync.Mutex
	calls     int
	results   []string
}

type requestItem struct {
	Type    string          `json:"type"`
	Role    string          `json:"role"`
	Output  json.RawMessage `json:"output"`
	Content json.RawMessage `json:"content"`
}

func (m *model) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Input []requestItem `json:"input"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || len(body.Input) == 0 {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	last := body.Input[len(body.Input)-1]
	m.mu.Lock()
	m.calls++
	id := "r" + strconv.Itoa(m.calls)
	if last.Type == "function_call_output" {
		m.results = append(m.results, string(last.Output))
	}
	m.mu.Unlock()
	if strings.Contains(string(last.Content), failPrompt) {
		http.Error(w, `{"error":{"message":"refused","type":"invalid_request_error","code":"invalid_prompt"}}`, http.StatusBadRequest)
		return
	}
	var args map[string]string
	if last.Type != "function_call_output" && strings.Contains(string(last.Content), toolPrompt) {
		args = map[string]string{"operation": "open", "directory": m.directory}
	} else if last.Type == "function_call_output" {
		var text string
		var opened struct{ ID, Directory string }
		if json.Unmarshal(last.Output, &text) == nil && json.Unmarshal([]byte(text), &opened) == nil && opened.Directory == m.directory && opened.ID != "" {
			args = map[string]string{"operation": "run", "id": opened.ID, "cmd": "pwd; echo proof-" + id, "description": "Check the working directory"}
		}
	}
	var item map[string]any
	if args != nil {
		data, _ := json.Marshal(args)
		item = map[string]any{"type": "function_call", "id": id + "-c", "status": "completed", "name": "shell", "call_id": id + "-call", "arguments": string(data)}
	} else {
		item = map[string]any{"type": "message", "id": id + "-m", "status": "completed", "role": "assistant", "phase": "final_answer",
			"content": []any{map[string]any{"type": "output_text", "text": "ok", "annotations": []any{}}}}
	}
	w.Header().Set("content-type", "text/event-stream")
	for _, event := range []map[string]any{
		{"type": "response.output_item.added", "output_index": 0, "item": item},
		{"type": "response.output_item.done", "output_index": 0, "item": item},
		{"type": "response.completed", "response": map[string]any{"id": id, "status": "completed", "model": "gpt-6-sol",
			"output": []any{item}, "usage": map[string]any{"input_tokens": 7, "output_tokens": 11, "total_tokens": 18}}},
	} {
		data, _ := json.Marshal(event)
		fmt.Fprintf(w, "data: %s\n\n", data)
	}
	io.WriteString(w, "data: [DONE]\n\n")
}

func certificate(t *testing.T, dir string) (tls.Certificate, string) {
	t.Helper()
	newKey := func() *ecdsa.PrivateKey {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return key
	}
	caKey, leafKey := newKey(), newKey()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test ca"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "localhost"},
		NotBefore: ca.NotBefore, NotAfter: ca.NotAfter, DNSNames: []string{"localhost"},
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)}, KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, ca, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caFile := filepath.Join(dir, "ca.pem")
	if err := os.WriteFile(caFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0o600); err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}, caFile
}

func ruiBinary(t *testing.T) string {
	t.Helper()
	if path := os.Getenv("RUI_BIN"); path != "" {
		return path
	}
	path, err := exec.LookPath("rui")
	if err != nil {
		t.Skip("no rui binary: set RUI_BIN or add rui to PATH")
	}
	return path
}

type session struct {
	t        *testing.T
	fake     *model
	cmd      *exec.Cmd
	conn     net.Conn
	lines    *bufio.Scanner
	stderr   *strings.Builder
	finished chan error
}

func start(t *testing.T, agents int) *session {
	t.Helper()
	rui := ruiBinary(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	cert, caFile := certificate(t, dir)
	fake := &model{directory: filepath.Join(dir, "work", "agent-1")}
	server := httptest.NewUnstartedServer(fake)
	server.EnableHTTP2 = true
	server.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	server.StartTLS()
	t.Cleanup(server.Close)

	cfg := config{
		ModelURL: strings.Replace(server.URL, "127.0.0.1", "localhost", 1) + "/responses",
		CAFile:   caFile, Model: "gpt-6-sol", Agents: agents,
		StateDir: filepath.Join(dir, "state"),
		Socket:   filepath.Join(dir, "adapter.sock"),
	}
	for _, d := range []string{fake.directory, cfg.StateDir} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	data, _ := json.Marshal(cfg)
	configPath := filepath.Join(dir, "config.json")
	if err := os.WriteFile(configPath, data, 0o600); err != nil {
		t.Fatal(err)
	}
	binary := filepath.Join(dir, "rui-adapter")
	if out, err := exec.Command("go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	s := &session{t: t, fake: fake, stderr: &strings.Builder{}, finished: make(chan error, 1)}
	s.cmd = exec.Command(binary, "--config", configPath, "--rui", rui, "--shell")
	s.cmd.Stderr = s.stderr
	stdout, err := s.cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := s.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		s.cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-s.finished:
		case <-time.After(10 * time.Second):
			s.cmd.Process.Kill()
		}
		if t.Failed() {
			t.Log(s.stderr.String())
		}
	})
	ready, err := bufio.NewReader(stdout).ReadString('\n')
	go func() {
		s.finished <- s.cmd.Wait()
		close(s.finished)
	}()
	if err != nil || ready != "{\"type\":\"ready\"}\n" {
		t.Fatalf("readiness %q: %v", ready, err)
	}
	s.conn, err = net.Dial("unix", cfg.Socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.conn.Close() })
	s.conn.SetDeadline(time.Now().Add(60 * time.Second))
	s.lines = bufio.NewScanner(s.conn)
	return s
}

func (s *session) send(line string) {
	s.t.Helper()
	if _, err := io.WriteString(s.conn, line+"\n"); err != nil {
		s.t.Fatal(err)
	}
}

func (s *session) receive() output {
	s.t.Helper()
	if !s.lines.Scan() {
		s.t.Fatalf("adapter closed the socket: %v", s.lines.Err())
	}
	var m output
	if err := json.Unmarshal(s.lines.Bytes(), &m); err != nil {
		s.t.Fatal(err)
	}
	return m
}

func (s *session) turn(agents, turn int, text func(int) string, status string) {
	s.t.Helper()
	for a := range agents {
		s.send(fmt.Sprintf(`{"type":"submit","agent":%d,"turn":%d,"text":%q}`, a, turn, text(a)))
	}
	seen := map[int]string{}
	for settled := 0; settled < agents; {
		m := s.receive()
		switch {
		case m.Type == "accepted" && seen[m.Agent] == "":
			seen[m.Agent] = m.Type
		case m.Type == "settled" && seen[m.Agent] == "accepted" && *m.Turn == turn:
			if m.Status != status {
				s.t.Fatalf("agent %d turn %d settled %s (%s), want %s", m.Agent, turn, m.Status, m.Reason, status)
			}
			seen[m.Agent] = m.Type
			settled++
		default:
			s.t.Fatalf("agent %d: unexpected %+v after %q", m.Agent, m, seen[m.Agent])
		}
	}
}

func (s *session) open(agents int) {
	s.t.Helper()
	for a := range agents {
		s.send(fmt.Sprintf(`{"type":"open","agent":%d}`, a))
	}
	for range agents {
		if m := s.receive(); m.Type != "opened" {
			s.t.Fatalf("got %+v, want opened", m)
		}
	}
}

func (s *session) closeAll(agents int) {
	s.t.Helper()
	for a := range agents {
		s.send(fmt.Sprintf(`{"type":"close","agent":%d}`, a))
	}
	select {
	case err := <-s.finished:
		if err != nil {
			s.t.Fatalf("adapter exit: %v", err)
		}
	case <-time.After(30 * time.Second):
		s.t.Fatal("adapter did not exit after the last close")
	}
}

func TestTurnsSettleAndToolsRun(t *testing.T) {
	const agents = 3
	s := start(t, agents)
	s.open(agents)
	plain := func(int) string { return "hello" }
	s.turn(agents, 0, plain, "done")
	s.turn(agents, 1, func(a int) string {
		if a == 1 {
			return toolPrompt
		}
		return "again"
	}, "done")
	s.fake.mu.Lock()
	results := append([]string(nil), s.fake.results...)
	s.fake.mu.Unlock()
	if len(results) != 2 {
		t.Fatalf("want open and run results, got %q", results)
	}
	for _, want := range []string{"Bash succeeded. Exit code: 0.", "proof-", s.fake.directory} {
		if !strings.Contains(results[1], want) {
			t.Errorf("tool result lacks %q: %s", want, results[1])
		}
	}
	s.turn(agents, 2, func(int) string { return failPrompt }, "failed")
	s.closeAll(agents)
}

func TestHostExitFailsTheAdapter(t *testing.T) {
	s := start(t, 1)
	s.open(1)
	out, err := exec.Command("pkill", "-KILL", "-P", strconv.Itoa(s.cmd.Process.Pid)).CombinedOutput()
	if err != nil {
		t.Fatalf("pkill: %v %s", err, out)
	}
	select {
	case err := <-s.finished:
		if err == nil || !strings.Contains(s.stderr.String(), "signal: killed") {
			t.Fatalf("exit %v, stderr %s", err, s.stderr.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("adapter outlived its host")
	}
}
