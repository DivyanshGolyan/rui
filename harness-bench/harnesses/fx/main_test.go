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
	"sync/atomic"
	"testing"
	"time"
)

func write(t *testing.T, dir, name, data string, mode os.FileMode) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte(data), mode); err != nil {
		t.Fatal(err)
	}
	return path
}

func mkdir(dir, name string) error { return os.MkdirAll(filepath.Join(dir, name), 0o700) }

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
	file := write(t, dir, "ca.pem", string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})), 0o600)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, file
}

func TestAgentsAgainstFx(t *testing.T) {
	fx := os.Getenv("FX_BIN")
	if fx == "" {
		t.Skip("FX_BIN is not set")
	}
	const agents, turns = 2, 2
	root := t.TempDir()
	cert, caFile := certificate(t, root)
	var calls atomic.Int64
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.URL.Path != "/responses" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
		id := fmt.Sprintf("r%d", calls.Add(1))
		item := map[string]any{"type": "message", "id": id + "-m", "status": "completed", "role": "assistant",
			"content": []any{map[string]any{"type": "output_text", "text": "done", "annotations": []any{}}}}
		w.Header().Set("content-type", "text/event-stream")
		for _, event := range []map[string]any{
			{"type": "response.output_item.added", "output_index": 0, "item": item},
			{"type": "response.output_item.done", "output_index": 0, "item": item},
			{"type": "response.completed", "response": map[string]any{"id": id, "status": "completed", "output": []any{item},
				"usage": map[string]int{"input_tokens": 7, "output_tokens": 11, "total_tokens": 18}}},
		} {
			data, _ := json.Marshal(event)
			fmt.Fprintf(w, "data: %s\n\n", data)
		}
	}))
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	srv.StartTLS()
	defer srv.Close()

	c := config{ModelURL: srv.URL + "/responses", CAFile: caFile, Model: "model-a",
		WorkDir: filepath.Join(root, "work"), StateDir: filepath.Join(root, "state"),
		Socket: filepath.Join(root, "s"), Agents: agents}
	for i := range agents {
		if err := mkdir(c.WorkDir, fmt.Sprintf("agent-%d", i)); err != nil {
			t.Fatal(err)
		}
	}
	data, _ := json.Marshal(c)
	args := []string{"--config", write(t, root, "config.json", string(data), 0o600), "--fx", fx}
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
	receive := func(want string) int {
		var r reply
		if err := replies.Decode(&r); err != nil {
			t.Fatal(err)
		}
		if r.Type != want || r.Type == "settled" && r.Status != "done" {
			t.Fatalf("got %+v %s, want %s", r, strings.TrimSpace(r.Reason), want)
		}
		return r.Agent
	}
	for i := range agents {
		send(request{Type: "open", Agent: i})
		receive("opened")
	}
	for turn := range turns {
		for i := range agents {
			send(request{Type: "submit", Agent: i, Turn: turn, Text: "hello"})
			receive("accepted")
			receive("settled")
		}
	}
	for i := range agents {
		send(request{Type: "close", Agent: i})
	}
	if err := <-exited; err != nil {
		t.Fatal(err)
	}
	if calls.Load() != agents*turns {
		t.Errorf("%d model calls, want %d", calls.Load(), agents*turns)
	}
}
