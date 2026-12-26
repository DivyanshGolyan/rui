package run

import (
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMalformedRequestRedaction(t *testing.T) {
	for _, tc := range []struct{ wire, route, body, problem, forbidden string }{
		{"openai-responses", "/responses", `"SECRET"`, "not a JSON object", "SECRET"},
		{"openai-responses", "/responses", `{"input":[@]}`, "invalid syntax at byte", "@"},
		{"anthropic-messages", "/v1/messages", `{"messages":"SECRET"}`, "messages is not an array", "SECRET"},
		{"anthropic-messages", "/v1/messages", `{"messages":987654321e999}`, "messages is not an array", "987654321"},
		{"openai-chat", "/chat/completions", `{"messages":"SECRET"}`, "messages is not an array", "SECRET"},
	} {
		t.Run(tc.wire+"/"+tc.problem, func(t *testing.T) {
			dir := t.TempDir()
			out := filepath.Join(dir, "out")
			prof := writeProfile(t, dir, map[string]any{"wire": tc.wire, "route": tc.route})
			s := startSession(t, "--plan", writePlan(t, dir, 1, 1, testSleep), "--harness", prof, "--out", out, "--cpus", "2")
			listening := s.expect("listening")
			client := trusting(t, fmt.Sprint(listening["ca_file"]))
			body := tc.body + strings.Repeat(" ", 8192)
			resp, err := client.Post(fmt.Sprint(listening["url"]), "application/json", strings.NewReader(body))
			if err != nil {
				t.Fatal(err)
			}
			resp.Body.Close()
			if resp.StatusCode != http.StatusBadRequest {
				t.Fatalf("status %d", resp.StatusCode)
			}
			reason := fmt.Sprint(s.expect("failed")["reason"])
			s.end()
			if saved := readRun(t, out).Failure; saved == nil || saved.Reason != reason {
				t.Fatal("run.json and control failure differ")
			}
			digest := fmt.Sprintf("body sha256=%x", sha256.Sum256([]byte(body)))
			if strings.Contains(reason, tc.forbidden) || !strings.Contains(reason, tc.problem) ||
				!strings.Contains(reason, "POST "+tc.route) || !strings.Contains(reason, digest) {
				t.Errorf("unexpected malformed request diagnostic %q", reason)
			}
		})
	}
}

func TestAuxCalls(t *testing.T) {
	const route = "/v1/messages?beta=true"
	aux := []any{
		map[string]any{"name": "count", "match": map[string]any{"path": "/v1/messages/count_tokens"}, "max_per_agent": 5},
		map[string]any{"name": "models", "match": map[string]any{"path": "/v1/models"}, "max_per_agent": 1},
		map[string]any{"name": "root", "match": map[string]any{"path": "/"}, "max_per_agent": 1},
		map[string]any{"name": "title", "match": map[string]any{"path": "/v1/messages", "no_tools": true}, "reply_text": "A title", "max_per_agent": 1},
	}
	const call = `{"model":"small","messages":[{"role":"user","content":"agent 0 turn 0"}]}`
	cases := []struct {
		name, method, path, body string
		want                     []string
		status                   int
	}{
		{name: "count", method: "POST", path: "/v1/messages/count_tokens?beta=true", body: call, want: []string{`{"input_tokens":`}, status: 200},
		{name: "models", method: "GET", path: "/v1/models", want: []string{`"data":[{`, `"id":"model-a"`}, status: 200},
		{name: "head", method: "HEAD", path: "/", status: 200},
		{name: "title", method: "POST", path: route, body: call, want: []string{`"text":"A title"`, `"model":"small"`, `"stop_reason":"end_turn"`}, status: 200},
		{name: "streamed title", method: "POST", path: "/v1/messages", body: `{"stream":true,` + call[1:], want: []string{"event: message_stop", `"text":"A ti"`}, status: 200},
	}
	dir := t.TempDir()
	planDir := writePlan(t, dir, 2, 1, testSleep)
	prof := writeProfile(t, dir, map[string]any{"wire": "anthropic-messages", "route": route, "aux": aux})
	out := filepath.Join(dir, "out")
	s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
	listening := s.expect("listening")
	client := trusting(t, fmt.Sprint(listening["ca_file"]))
	base := strings.TrimSuffix(fmt.Sprint(listening["url"]), route)
	send := func(method, path, body string) (int, string) {
		req, err := http.NewRequest(method, base+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		got, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatal(err)
		}
		return resp.StatusCode, string(got)
	}
	for _, tc := range cases {
		status, got := send(tc.method, tc.path, tc.body)
		for _, want := range tc.want {
			if status != tc.status || !strings.Contains(got, want) {
				t.Errorf("%s: %d %s, want %s", tc.name, status, got, want)
			}
		}
	}
	body := `{"model":"SECRET","tools":[1],"x":"` + strings.Repeat("y", 400) + `"}`
	if status, _ := send("POST", "/api/SECRET?key=SECRET", body); status != 404 {
		t.Errorf("undeclared call: %d", status)
	}
	f := s.expect("failed")
	reason := fmt.Sprint(f["reason"])
	for _, want := range []string{
		fmt.Sprintf("undeclared call POST undeclared path sha256=%x", sha256.Sum256([]byte("/api/SECRET"))),
		"tools 1", fmt.Sprintf("body sha256=%x", sha256.Sum256([]byte(body))),
	} {
		if !strings.Contains(reason, want) {
			t.Errorf("reason %q lacks %q", reason, want)
		}
	}
	if strings.Contains(reason, "SECRET") || len(reason) > 600 {
		t.Errorf("reason is %d bytes", len(reason))
	}
	s.end()
	if r := readRun(t, out); r.Calls != 0 || r.AuxCalls != len(cases) {
		t.Errorf("run.json calls %d aux %d", r.Calls, r.AuxCalls)
	}
	rows, err := os.ReadFile(filepath.Join(out, "aux.ndjson"))
	if err != nil || strings.Count(string(rows), "\n") != len(cases) || strings.Contains(string(rows), "?beta") {
		t.Errorf("aux.ndjson %v: %s", err, rows)
	}
}

func TestAuxOverLimit(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 1, 1, testSleep)
	prof := writeProfile(t, dir, map[string]any{"aux": []any{
		map[string]any{"name": "root", "match": map[string]any{"path": "/"}, "max_per_agent": 1}}})
	s := startSession(t, "--plan", planDir, "--harness", prof, "--out", filepath.Join(dir, "out"), "--cpus", "2")
	listening := s.expect("listening")
	client := trusting(t, fmt.Sprint(listening["ca_file"]))
	for range 2 {
		resp, err := client.Head(strings.TrimSuffix(fmt.Sprint(listening["url"]), "responses"))
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
	}
	if f := s.expect("failed"); !strings.Contains(fmt.Sprint(f["reason"]), `aux "root" called more than 1 times`) {
		t.Fatalf("failed = %v", f)
	}
	s.end()
}

func trusting(t *testing.T, caFile string) *http.Client {
	t.Helper()
	pem, err := os.ReadFile(caFile)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(pem)
	return &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}}
}
