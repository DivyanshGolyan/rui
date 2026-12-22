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
	titles    int
	tools     []string
	outputs   []string
	protocols map[string]bool
}

var calls = map[string][2]string{
	"shell": {"bash", `{"command":"echo proof-$((6*7))"}`},
	"read":  {"read", `{"filePath":"notes.txt"}`},
	"edit":  {"edit", `{"filePath":"notes.txt","oldString":"before","newString":"after"}`},
}

func (m *model) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
		Input []struct {
			Type    string          `json:"type"`
			Role    string          `json:"role"`
			Output  json.RawMessage `json:"output"`
			Content json.RawMessage `json:"content"`
		} `json:"input"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || r.URL.Path != "/responses" || len(body.Input) == 0 {
		http.Error(w, "unexpected request", http.StatusBadRequest)
		return
	}
	last := body.Input[len(body.Input)-1]
	m.mu.Lock()
	m.responses++
	id := fmt.Sprintf("r%d", m.responses)
	m.protocols[r.Proto] = true
	if len(body.Tools) == 0 {
		m.titles++
	} else {
		m.tools = nil
		for _, t := range body.Tools {
			m.tools = append(m.tools, t.Name)
		}
	}
	if last.Type == "function_call_output" {
		m.outputs = append(m.outputs, string(last.Output))
	}
	m.mu.Unlock()

	item := map[string]any{"type": "message", "id": id + "-m", "status": "completed", "role": "assistant",
		"content": []any{map[string]any{"type": "output_text", "text": "done", "annotations": []any{}}}}
	added := map[string]any{"type": "message", "id": id + "-m", "status": "in_progress", "role": "assistant", "content": []any{}}
	var middle []map[string]any
	var content []struct {
		Text string `json:"text"`
	}
	json.Unmarshal(last.Content, &content)
	call, wanted := [2]string{}, false
	if last.Role == "user" && len(body.Tools) > 0 && len(content) > 0 {
		call, wanted = calls[content[0].Text]
	}
	if wanted {
		item = map[string]any{"type": "function_call", "id": id + "-c", "status": "completed",
			"name": call[0], "call_id": id + "-call", "arguments": call[1]}
		added = item
	} else {
		middle = []map[string]any{{"type": "response.output_text.delta", "item_id": id + "-m",
			"output_index": 0, "content_index": 0, "delta": "done"}}
	}
	events := []map[string]any{
		{"type": "response.created", "response": map[string]any{"id": id, "created_at": 1, "model": "model-a"}},
		{"type": "response.output_item.added", "output_index": 0, "item": added},
	}
	events = append(events, middle...)
	events = append(events,
		map[string]any{"type": "response.output_item.done", "output_index": 0, "item": item},
		map[string]any{"type": "response.completed", "response": map[string]any{"id": id, "status": "completed",
			"model": "model-a", "output": []any{item},
			"usage": map[string]int{"input_tokens": 7, "output_tokens": 11, "total_tokens": 18}}})
	w.Header().Set("content-type", "text/event-stream")
	for _, event := range events {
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

func TestAgentsAgainstServer(t *testing.T) {
	binary := os.Getenv("OPENCODE_BIN")
	if binary == "" {
		t.Skip("OPENCODE_BIN is not set")
	}
	const agents = 3
	turns := []string{"shell", "read", "edit"}
	root := t.TempDir()
	cert, caFile := certificate(t, root)
	fake := &model{protocols: map[string]bool{}}
	srv := httptest.NewUnstartedServer(fake)
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	srv.StartTLS()
	defer srv.Close()

	c := config{ModelURL: srv.URL + "/responses", CAFile: caFile, Model: "model-a",
		WorkDir: filepath.Join(root, "work"), StateDir: filepath.Join(root, "state"),
		Socket: filepath.Join(root, "s")}
	notes := func(agent int) string { return filepath.Join(c.WorkDir, fmt.Sprintf("agent-%d", agent), "notes.txt") }
	for i := range agents {
		if err := os.MkdirAll(filepath.Dir(notes(i)), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(notes(i), []byte(fmt.Sprintf("before agent %d\n", i)), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	data, _ := json.Marshal(c)
	configFile := filepath.Join(root, "config.json")
	if err := os.WriteFile(configFile, data, 0o600); err != nil {
		t.Fatal(err)
	}
	out, stdout := io.Pipe()
	exited := make(chan error, 1)
	go func() {
		err := run([]string{"--config", configFile, "--opencode", binary}, stdout)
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
	conn.SetDeadline(time.Now().Add(2 * time.Minute))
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
	for turn, text := range turns {
		for i := range agents {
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

	got := strings.Join(fake.outputs, "\n")
	for _, want := range []string{"proof-42", "before agent 2", "<type>file</type>", "Edit applied successfully."} {
		if !strings.Contains(got, want) {
			t.Errorf("tool output lacks %q: %s", want, got)
		}
	}
	for i := range agents {
		if edited, err := os.ReadFile(notes(i)); err != nil || string(edited) != fmt.Sprintf("after agent %d\n", i) {
			t.Errorf("agent %d file: %q %v", i, edited, err)
		}
	}
	if !fake.protocols["HTTP/1.1"] || len(fake.protocols) != 1 {
		t.Errorf("protocols: %v", fake.protocols)
	}
	if fake.titles != agents {
		t.Errorf("%d calls without tools for %d sessions", fake.titles, agents)
	}
	t.Logf("tools offered: %v", fake.tools)
}

func TestVersionRunsInTheStateDir(t *testing.T) {
	for _, c := range []struct {
		name, version, want string
	}{
		{"home and tmp exist", `[ "$HOME" = "$PWD/home" ] && [ -d "$HOME" ] && [ -d "$TMPDIR" ] && echo 1.0`, "exited before listening"},
		{"failure", `echo no-such-luck >&2; exit 1`, "no-such-luck"},
	} {
		t.Run(c.name, func(t *testing.T) {
			binary := filepath.Join(t.TempDir(), "opencode")
			script := "#!/bin/sh\nif [ \"$1\" = --version ]; then\n" + c.version + "\nelse\nexit 3\nfi\n"
			if err := os.WriteFile(binary, []byte(script), 0o700); err != nil {
				t.Fatal(err)
			}
			state := filepath.Join(t.TempDir(), "state")
			_, err := startServer(config{ModelURL: "https://127.0.0.1:1/responses", StateDir: state}, binary)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("start: %v, want %q", err, c.want)
			}
		})
	}
}

func TestSessionDirectories(t *testing.T) {
	const work = "/work & files"
	for _, c := range []struct {
		name   string
		shared bool
		dirs   []string
	}{
		{"per agent", false, []string{work + "/agent-0", work + "/agent-1"}},
		{"shared", true, []string{work, work}},
	} {
		t.Run(c.name, func(t *testing.T) {
			requests := make(chan string, 4)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				requests <- r.URL.Path + " " + r.URL.Query().Get("directory")
				if r.URL.Path == "/session" {
					fmt.Fprintf(w, `{"id":"s%d"}`, len(requests))
				}
			}))
			defer server.Close()
			a := newAdapter(work, server.URL, "p", c.shared)
			a.attach(io.Discard)
			for agent := range c.dirs {
				if err := a.open(agent); err != nil {
					t.Fatal(err)
				}
			}
			for agent, dir := range c.dirs {
				if got := <-requests; got != "/session "+dir {
					t.Errorf("agent %d opened %q, want %q", agent, got, dir)
				}
				if err := a.prompt(a.agents[agent], request{Agent: agent}); err != nil {
					t.Fatal(err)
				}
			}
			for agent, dir := range c.dirs {
				if got, want := <-requests, fmt.Sprintf("/session/s%d/prompt_async %s", agent+1, dir); got != want {
					t.Errorf("prompt %q, want %q", got, want)
				}
			}
		})
	}
}

func TestEvents(t *testing.T) {
	status := func(kind string) string {
		return `data: {"payload":{"type":"session.status","properties":{"sessionID":"s","status":{"type":"` + kind + `"}}}}` + "\n"
	}
	const accepted = `{"type":"accepted","agent":3,"turn":2}` + "\n"
	done := `{"type":"settled","agent":3,"turn":2,"status":"done"}` + "\n"
	for _, c := range []struct {
		name  string
		lines []string
		want  string
		fatal string
	}{
		{name: "idle after busy", lines: []string{status("busy"), status("idle")}, want: accepted + done},
		{name: "idle left over from the turn before", lines: []string{status("idle")}, want: accepted},
		{name: "delta that quotes an event", want: accepted, lines: []string{status("busy"),
			`data: {"payload":{"type":"message.part.delta","properties":{"delta":"\"type\":\"session.status\""}}}` + "\n"}},
		{name: "session error", want: accepted + `{"type":"settled","agent":3,"turn":2,"status":"failed","reason":"{\"name\":\"x\"}"}` + "\n",
			lines: []string{`data: {"payload":{"type":"session.error","properties":{"sessionID":"s","error":{"name":"x"}}}}` + "\n", status("idle")}},
		{name: "error outside a turn", fatal: "outside a turn", want: accepted,
			lines: []string{`data: {"payload":{"type":"session.error","properties":{"error":{}}}}` + "\n"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(http.StatusNoContent)
			}))
			defer server.Close()
			var users strings.Builder
			a := newAdapter("/work", server.URL, "p", false)
			a.attach(&users)
			s := &session{id: "s", agent: 3, turn: 2, running: true}
			a.sessions["s"], a.agents[3] = s, s
			if err := a.prompt(s, request{Agent: 3, Turn: 2}); err != nil {
				t.Fatal(err)
			}
			var fatal error
			for _, line := range c.lines {
				if err := a.receive([]byte(line)); err != nil {
					fatal = err
				}
			}
			if (c.fatal == "") != (fatal == nil) || fatal != nil && !strings.Contains(fatal.Error(), c.fatal) {
				t.Fatalf("fatal: %v, want %q", fatal, c.fatal)
			}
			if users.String() != c.want {
				t.Errorf("sent %q, want %q", users.String(), c.want)
			}
		})
	}
}
