package responses

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestScanSamples(t *testing.T) {
	samples := []struct {
		file    string
		results int
	}{
		{"body-0001.json", 0},
		{"body-0002.json", 1},
		{"body-0003.json", 2},
		{"body-0004.json", 3},
	}
	for _, s := range samples {
		t.Run(s.file, func(t *testing.T) {
			data, err := os.ReadFile(filepath.Join("testdata", s.file))
			if err != nil {
				t.Fatal(err)
			}
			ev, err := Scan(bytes.NewReader(data))
			if err != nil {
				t.Fatalf("Scan: %v", err)
			}
			const wantText = "Turn 0: re-run the affected tests for agent-0 and summarize any failures along with the modules they belong to."
			if ev.UserText != wantText {
				t.Errorf("UserText = %q, want %q", ev.UserText, wantText)
			}
			if len(ev.Results) != s.results {
				t.Fatalf("got %d results, want %d", len(ev.Results), s.results)
			}
			for i, r := range ev.Results {
				if want := fmt.Sprintf("r%d-call", i+1); r.CallID != want {
					t.Errorf("result %d CallID = %q, want %q", i, r.CallID, want)
				}
				if !strings.HasPrefix(r.Output, "Bash succeeded. Exit code: 0.") {
					t.Errorf("result %d Output = %.40q, want Bash success prefix", i, r.Output)
				}
			}
			if ev.Bytes != len(data) {
				t.Errorf("Bytes = %d, want %d", ev.Bytes, len(data))
			}
		})
	}
}

func TestScan(t *testing.T) {
	const user1 = `{"role":"user","content":[{"type":"input_text","text":"first"}]}`
	const user2 = `{"role":"user","content":[{"type":"input_text","text":"second"}]}`
	tests := []struct {
		name    string
		body    string
		want    Evidence // Bytes is set from body by the test
		wantErr string   // substring of the expected error; "" means success
	}{
		{
			name: "results before the last user item are dropped",
			body: `{"input":[` + user1 + `,{"type":"function_call_output","call_id":"c0","output":"old"},` +
				user2 + `,{"type":"function_call_output","call_id":"c1","output":"new"}]}`,
			want: Evidence{UserText: "second", Results: []Result{{CallID: "c1", Output: "new"}}},
		},
		{
			name: "echoed function_call item is ignored",
			body: `{"input":[` + user1 + `,{"type":"function_call","call_id":"c1","name":"bash","arguments":"{}"},` +
				`{"type":"function_call_output","call_id":"c1","output":"ok"}]}`,
			want: Evidence{UserText: "first", Results: []Result{{CallID: "c1", Output: "ok"}}},
		},
		{
			name: "non-string output keeps its raw JSON text",
			body: `{"input":[` + user1 + `,{"type":"function_call_output","call_id":"c1","output":{"ok": true}},` +
				`{"type":"function_call_output","call_id":"c2","output":3}]}`,
			want: Evidence{UserText: "first", Results: []Result{{CallID: "c1", Output: `{"ok": true}`}, {CallID: "c2", Output: "3"}}},
		},
		{
			name: "user text is the first input_text part",
			body: `{"input":[{"role":"user","content":[{"type":"input_image","image_url":"x"},` +
				`{"type":"input_text","text":"hi"},{"type":"input_text","text":"later"}]}]}`,
			want: Evidence{UserText: "hi"},
		},
		{
			name: "user item without input_text has empty text",
			body: `{"input":[{"role":"user","content":[]}]}`,
			want: Evidence{UserText: ""},
		},
		{
			name: "other top-level keys are skipped and trailing newline is counted",
			body: `{"model":"m","tools":[{"name":"bash"}],"input":[` + user1 + `]}` + "\n",
			want: Evidence{UserText: "first"},
		},
		{
			name:    "not an object",
			body:    `[]`,
			wantErr: "not a JSON object",
		},
		{
			name:    "not JSON",
			body:    `nope`,
			wantErr: "not a JSON object",
		},
		{
			name:    "no input array",
			body:    `{"model":"m"}`,
			wantErr: "no input array",
		},
		{
			name:    "input is not an array",
			body:    `{"input":"x"}`,
			wantErr: "input is not an array",
		},
		{
			name:    "two input arrays",
			body:    `{"input":[],"input":[]}`,
			wantErr: "two input arrays",
		},
		{
			name:    "no user item",
			body:    `{"input":[{"type":"function_call_output","call_id":"c1","output":"x"}]}`,
			wantErr: "no user item",
		},
		{
			name:    "user content is not a list",
			body:    `{"input":[{"role":"user","content":"hi"}]}`,
			wantErr: "input item 0",
		},
		{
			name:    "truncated body",
			body:    `{"input":[{"role":"user"`,
			wantErr: "EOF",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			ev, err := Scan(strings.NewReader(tc.body))
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("error = %v, want one containing %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("Scan: %v", err)
			}
			want := tc.want
			want.Bytes = len(tc.body)
			if !reflect.DeepEqual(ev, want) {
				t.Errorf("Scan = %+v, want %+v", ev, want)
			}
		})
	}
}

func BenchmarkScan(b *testing.B) {
	data, err := os.ReadFile(filepath.Join("testdata", "body-0004.json"))
	if err != nil {
		b.Fatal(err)
	}
	b.SetBytes(int64(len(data)))
	for range b.N {
		if _, err := Scan(bytes.NewReader(data)); err != nil {
			b.Fatal(err)
		}
	}
}
