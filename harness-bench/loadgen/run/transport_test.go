package run

import (
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func TestTransports(t *testing.T) {
	cases := []struct {
		name       string
		tls, http2 bool
		client     bool
		proto      string
		scheme     string
	}{
		{name: "h2 offered and taken", tls: true, http2: true, client: true, proto: "HTTP/2.0", scheme: "https://localhost:"},
		{name: "h2 offered to an http/1.1 client", tls: true, http2: true, proto: "HTTP/1.1", scheme: "https://localhost:"},
		{name: "http/1.1 only", tls: true, client: true, proto: "HTTP/1.1", scheme: "https://localhost:"},
		{name: "plain", proto: "HTTP/1.1", scheme: "http://127.0.0.1:"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			planDir := writePlan(t, dir, 2, 1, testSleep)
			prof := writeProfile(t, dir, map[string]any{"transport": map[string]any{"tls": tc.tls, "http2": tc.http2, "max_streams": 100}})
			out := filepath.Join(dir, "out")
			s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
			listening := s.expect("listening")
			url, ca := fmt.Sprint(listening["url"]), fmt.Sprint(listening["ca_file"])
			if !strings.HasPrefix(url, tc.scheme) || (ca != "") != tc.tls {
				t.Fatalf("listening = %v", listening)
			}
			host := startFakeHost(t, dir, url, ca, "")
			if !tc.client {
				host.client.Transport.(*http.Transport).ForceAttemptHTTP2 = false
			}
			s.send(map[string]any{"type": "attach", "users": map[string]any{"socket": host.sock}})
			s.expect("prepared")
			s.send(map[string]any{"type": "go"})
			s.expect("started")
			s.expect("drained")
			s.send(map[string]any{"type": "seal"})
			s.expect("finished")
			if code := s.end(); code != 0 {
				t.Fatalf("exit %d; stderr: %s", code, s.stderr.String())
			}
			for _, c := range readRows[callOut](t, filepath.Join(out, "calls.ndjson")) {
				if c.HTTP != tc.proto {
					t.Fatalf("call over %s, want %s", c.HTTP, tc.proto)
				}
			}
		})
	}
}

func TestThousandsOfHTTP1Connections(t *testing.T) {
	const n = 3000
	dir := t.TempDir()
	planDir := writePlan(t, dir, 1, 1, testSleep)
	prof := writeProfile(t, dir)
	d, err := newDriver(planDir, prof, filepath.Join(dir, "out"), "", 2, io.Discard, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.shutdown)
	var release sync.WaitGroup
	release.Add(n)
	d.srv.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		release.Done()
		release.Wait()
		_, _ = io.WriteString(w, r.Proto)
	})
	pem, err := os.ReadFile(d.caFile)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(pem)
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}}
	defer client.CloseIdleConnections()
	var wg sync.WaitGroup
	errs := make(chan string, n)
	for range n {
		wg.Add(1)
		go func() {
			defer wg.Done()
			resp, err := client.Get(d.url)
			if err != nil {
				errs <- err.Error()
				release.Done()
				return
			}
			defer resp.Body.Close()
			if body, _ := io.ReadAll(resp.Body); string(body) != "HTTP/1.1" {
				errs <- "served over " + string(body)
			}
		}()
	}
	wg.Wait()
	close(errs)
	for e := range errs {
		t.Fatal(e)
	}
}
