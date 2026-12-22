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
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type model struct {
	mu        sync.Mutex
	responses int
	tools     json.RawMessage
	outputs   []string
	protocols map[string]bool
}

func (m *model) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Tools json.RawMessage `json:"tools"`
		Input []struct {
			Type    string          `json:"type"`
			CallID  string          `json:"call_id"`
			Output  json.RawMessage `json:"output"`
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"input"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || r.URL.Path != "/responses" || len(body.Input) == 0 {
		http.Error(w, "unexpected request", http.StatusBadRequest)
		return
	}
	m.mu.Lock()
	m.responses++
	id := fmt.Sprintf("r%d", m.responses)
	m.tools = body.Tools
	m.protocols[r.Proto] = true
	last := body.Input[len(body.Input)-1]
	if last.Type == "function_call_output" {
		m.outputs = append(m.outputs, string(last.Output))
	}
	m.mu.Unlock()

	item := map[string]any{"type": "message", "id": id + "-m", "status": "completed", "role": "assistant",
		"content": []any{map[string]any{"type": "output_text", "text": "done", "annotations": []any{}}}}
	if last.Type == "message" && len(last.Content) > 0 && strings.HasPrefix(last.Content[0].Text, "shell ") {
		args, _ := json.Marshal(map[string]any{"cmd": strings.TrimPrefix(last.Content[0].Text, "shell "), "login": false})
		item = map[string]any{"type": "function_call", "id": id + "-c", "status": "completed",
			"name": "exec_command", "call_id": id + "-call", "arguments": string(args)}
	}
	w.Header().Set("content-type", "text/event-stream")
	w.Header().Set("openai-model", "model-a-served")
	for _, event := range []map[string]any{
		{"type": "response.output_item.done", "output_index": 0, "item": item},
		{"type": "response.completed", "response": map[string]any{"id": id, "status": "completed",
			"model": "model-a-served", "output": []any{item},
			"usage": map[string]int{"input_tokens": 7, "output_tokens": 11, "total_tokens": 18}}},
	} {
		data, _ := json.Marshal(event)
		fmt.Fprintf(w, "data: %s\n\n", data)
	}
	io.WriteString(w, "data: [DONE]\n\n")
}

func certificate(t *testing.T, dir string) (tls.Certificate, string) {
	t.Helper()
	must := func(err error) {
		if err != nil {
			t.Fatal(err)
		}
	}
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(err)
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test ca"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	must(err)
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(err)
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "localhost"},
		NotBefore: ca.NotBefore, NotAfter: ca.NotAfter, IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, leaf, ca, &key.PublicKey, caKey)
	must(err)
	file := filepath.Join(dir, "ca.pem")
	must(os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0o600))
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, file
}

func TestAgentsAgainstAppServer(t *testing.T) {
	codex := os.Getenv("CODEX_BIN")
	if codex == "" {
		t.Skip("CODEX_BIN is not set")
	}
	const agents, turns = 3, 2
	root := t.TempDir()
	cert, caFile := certificate(t, root)
	fake := &model{protocols: map[string]bool{}}
	srv := httptest.NewUnstartedServer(fake)
	srv.EnableHTTP2 = true
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	srv.StartTLS()
	defer srv.Close()

	c := config{ModelURL: srv.URL + "/responses", CAFile: caFile, Model: "model-a-served",
		WorkDir: filepath.Join(root, "work"), StateDir: filepath.Join(root, "state"),
		Socket: filepath.Join(root, "s"), Agents: agents}
	for i := range agents {
		dir := filepath.Join(c.WorkDir, fmt.Sprintf("agent-%d", i))
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	data, _ := json.Marshal(c)
	configFile := filepath.Join(root, "config.json")
	if err := os.WriteFile(configFile, data, 0o600); err != nil {
		t.Fatal(err)
	}
	args := []string{"--config", configFile, "--codex", codex}
	if path := os.Getenv("CODEX_CATALOG"); path != "" {
		args = append(args, "--catalog", path)
	}
	out, stdout := io.Pipe()
	exited := make(chan error, 1)
	go func() {
		err := run(args, stdout)
		stdout.CloseWithError(io.EOF)
		exited <- err
	}()
	if line, err := bufio.NewReader(out).ReadString('\n'); line != `{"type":"ready"}`+"\n" {
		t.Fatalf("no ready line: %q %v %v", line, err, <-exited)
	}
	conn, err := net.Dial("unix", c.Socket)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(time.Minute))
	replies := json.NewDecoder(conn)
	send := func(r request) {
		if err := json.NewEncoder(conn).Encode(r); err != nil {
			t.Fatal(err)
		}
	}
	receive := func() (r reply) {
		if err := replies.Decode(&r); err != nil {
			select {
			case exit := <-exited:
				t.Fatalf("adapter exited: %v", exit)
			case <-time.After(time.Second):
				t.Fatal(err)
			}
		}
		return r
	}
	for i := range agents {
		send(request{Type: "open", Agent: i})
	}
	for range agents {
		if r := receive(); r.Type != "opened" {
			t.Fatalf("want opened, got %+v", r)
		}
	}
	for turn := range turns {
		for i := range agents {
			text := fmt.Sprintf("say %d %d", i, turn)
			if i == 1 && turn == 0 {
				text = "shell echo proof-$((6*7))"
			}
			send(request{Type: "submit", Agent: i, Turn: turn, Text: text})
		}
		state := map[int]string{}
		for range 2 * agents {
			r := receive()
			switch {
			case r.Type == "accepted" && state[r.Agent] == "":
			case r.Type == "settled" && state[r.Agent] == "accepted" && r.Status == "done":
			default:
				t.Fatalf("turn %d: unexpected %+v after %q", turn, r, state[r.Agent])
			}
			if *r.Turn != turn {
				t.Fatalf("turn %d: got turn %d", turn, *r.Turn)
			}
			state[r.Agent] = r.Type
		}
	}
	for i := range agents {
		send(request{Type: "close", Agent: i})
	}
	select {
	case err := <-exited:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("adapter did not exit")
	}

	if len(fake.outputs) != 1 || !strings.Contains(fake.outputs[0], "Process exited with code 0") || !strings.Contains(fake.outputs[0], "proof-42") {
		t.Errorf("tool output: %q", fake.outputs)
	}
	if !fake.protocols["HTTP/2.0"] || len(fake.protocols) != 1 {
		t.Errorf("protocols: %v", fake.protocols)
	}
	var offered []struct{ Type, Name string }
	if err := json.Unmarshal(fake.tools, &offered); err != nil {
		t.Fatal(err)
	}
	t.Logf("tools offered: %v", offered)
	rollouts, _ := filepath.Glob(filepath.Join(c.StateDir, "home/sessions/*/*/*/rollout-*.jsonl"))
	if len(rollouts) != agents {
		t.Errorf("saved %d conversations for %d agents", len(rollouts), agents)
	}
}
