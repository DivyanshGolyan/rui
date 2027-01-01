package core

import (
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

const ruiProfile = `{"version": 1, "name": "rui", "wire": "openai-responses",
 "transport": {"tls": true, "http2": true, "max_streams": 100},
 "route": "/responses",
 "tools": {
  "shell": {"name": "bash", "arguments": "{\"cmd\":${command},\"timeout_ms\":null,\"description\":${description}}", "result_contains": "Bash succeeded. Exit code: 0."},
  "skill": {"name": "skill", "arguments": "{\"operation\":\"invoke\",\"name\":\"demo\"}"},
  "read_transcript": {"name": "read_transcript", "arguments": "{\"kinds\":[\"received\"],\"limit\":2}"}},
 "aux": [],
 "users": "rui"}
`

const shellTool = `"shell":{"name":"bash","arguments":"{\"cmd\":${command}}","result_contains":"Exit code: 0."}`

const minimalProfile = `{"version":1,"name":"rui","wire":"openai-responses","transport":{"tls":true,"http2":true,"max_streams":100},"route":"/responses","tools":{` + shellTool + `},"aux":[],"users":"rui"}`

func mustAction(t *testing.T, obj string) *Action {
	t.Helper()
	a, err := parseAction(json.RawMessage(obj))
	if err != nil {
		t.Fatalf("parseAction(%s): %v", obj, err)
	}
	return a
}

func loadRuiProfile(t *testing.T) *Profile {
	t.Helper()
	path := filepath.Join(t.TempDir(), "rui.json")
	if err := os.WriteFile(path, []byte(ruiProfile), 0o644); err != nil {
		t.Fatal(err)
	}
	p, err := LoadProfile(path)
	if err != nil {
		t.Fatalf("LoadProfile: %v", err)
	}
	return p
}

func TestLoadProfileRui(t *testing.T) {
	p := loadRuiProfile(t)
	want := &Profile{
		Name: "rui", Wire: "openai-responses", Route: url.URL{Path: "/responses"}, Users: "rui",
		TLS: true, HTTP2: true, MaxStreams: 100,
		Tools: map[string]Tool{
			"shell": {
				Name:           "bash",
				Arguments:      `{"cmd":${command},"timeout_ms":null,"description":${description}}`,
				ResultContains: "Bash succeeded. Exit code: 0.",
			},
			"skill":           {Name: "skill", Arguments: `{"operation":"invoke","name":"demo"}`},
			"read_transcript": {Name: "read_transcript", Arguments: `{"kinds":["received"],"limit":2}`},
		},
		Digest: digestOf(ruiProfile),
	}
	if !reflect.DeepEqual(p, want) {
		t.Errorf("profile = %+v, want %+v", p, want)
	}
}

func TestRenderShell(t *testing.T) {
	shell := loadRuiProfile(t).Tools["shell"]
	tests := []struct{ name, action, want string }{
		{
			name:   "ampersand and single quote",
			action: `{"kind":"shell","command":"sleep 5.0 && printf '%016d' 0","description":"Generate test output","sleep_ns":0,"output_bytes":0}`,
			want:   `{"cmd":"sleep 5.0 && printf '%016d' 0","timeout_ms":null,"description":"Generate test output"}`,
		},
		{
			name:   "double quote, angle brackets and ampersand unescaped",
			action: `{"kind":"shell","command":"echo \"hi\" <b>&</b>","description":"x","sleep_ns":0,"output_bytes":0}`,
			want:   `{"cmd":"echo \"hi\" <b>&</b>","timeout_ms":null,"description":"x"}`,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := shell.Render(mustAction(t, tt.action), "")
			if err != nil {
				t.Fatalf("Render: %v", err)
			}
			if got != tt.want {
				t.Errorf("Render = %s, want %s", got, tt.want)
			}
		})
	}
}

func TestRenderLiteralAndNumber(t *testing.T) {
	p := loadRuiProfile(t)
	got, err := p.Tools["skill"].Render(mustAction(t, `{"kind":"skill","sleep_ns":0,"output_bytes":0}`), "")
	if err != nil {
		t.Fatalf("Render skill: %v", err)
	}
	if want := `{"operation":"invoke","name":"demo"}`; got != want {
		t.Errorf("skill Render = %s, want %s", got, want)
	}
	number := Tool{Name: "n", Arguments: `{"n":${n}}`}
	got, err = number.Render(mustAction(t, `{"kind":"n","n":12345678901234567890,"sleep_ns":0,"output_bytes":0}`), "")
	if err != nil {
		t.Fatalf("Render number: %v", err)
	}
	if want := `{"n":12345678901234567890}`; got != want {
		t.Errorf("number Render = %s, want %s", got, want)
	}
}

func TestRenderErrors(t *testing.T) {
	shell := loadRuiProfile(t).Tools["shell"]
	tests := []struct{ name, action, want string }{
		{"missing key", `{"kind":"shell","command":"true","sleep_ns":0,"output_bytes":0}`, `action has no key "description"`},
		{"null key", `{"kind":"shell","command":null,"description":"d","sleep_ns":0,"output_bytes":0}`, `action has no key "command"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := shell.Render(mustAction(t, tt.action), "")
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("Render error = %v, want %q", err, tt.want)
			}
		})
	}
	if _, err := shell.Render(nil, ""); err == nil || !strings.Contains(err.Error(), "no action to render") {
		t.Errorf("Render(nil) error = %v, want no action to render", err)
	}
}

func TestParseProfileRejects(t *testing.T) {
	tests := []struct{ name, old, repl, want string }{
		{"version", `"version":1`, `"version":2`, "version 2 is not 1"},
		{"name missing", `"name":"rui",`, ``, `missing key "name"`},
		{"name empty", `"name":"rui"`, `"name":""`, "name is empty"},
		{"wire", `"wire":"openai-responses"`, `"wire":"chat"`, `wire "chat" is not openai-responses, anthropic-messages or openai-chat`},
		{"route empty", `"route":"/responses"`, `"route":""`, "route is empty"},
		{"aux missing", `"aux":[],`, ``, `missing key "aux"`},
		{"aux without a name", `"aux":[]`, `"aux":[{}]`, `aux 0: missing key "name"`},
		{"aux unlimited", `"aux":[]`, `"aux":[{"name":"t","match":{"path":"/x"},"max_per_agent":0}]`, "max_per_agent must be at least 1"},
		{"users", `"users":"rui"`, `"users":"web"`, `users "web" is not rui or line`},
		{"tools null", `"tools":{` + shellTool + `}`, `"tools":null`, "tools is not an object"},
		{"transport http2 missing", `"http2":true,`, ``, `transport: missing key "http2"`},
		{"http2 without tls", `"tls":true`, `"tls":false`, "transport http2 needs tls"},
		{"max_streams zero", `"max_streams":100`, `"max_streams":0`, "transport max_streams must be at least 1"},
		{"tool name missing", `"name":"bash",`, ``, `tools shell: missing key "name"`},
		{"tool name empty", `"name":"bash"`, `"name":""`, "tools shell: name is empty"},
		{"unclosed placeholder", `${command}}`, `${command`, "tools shell: unclosed ${ in arguments"},
		{"placeholder with space", `${command}`, `${a b}`, "tools shell: ${a b} is not a key name"},
		{"empty placeholder", `${command}`, `${}`, "tools shell: ${} is not a key name"},
		{"unknown modifier", `${command}`, `${command|sh}`, "tools shell: ${command|sh} is not a key name"},
		{"result_contains empty", `"result_contains":"Exit code: 0."`, `"result_contains":""`, "tools shell: result_contains is empty"},
		{"unknown top-level key", `"users":"rui"`, `"users":"rui","extra":1`, `unknown field "extra"`},
		{"unknown tool key", `"name":"bash",`, `"name":"bash","extra":1,`, `unknown field "extra"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			data := edit(minimalProfile, tt.old, tt.repl)
			if data == minimalProfile {
				t.Fatalf("edit %q did not apply", tt.old)
			}
			_, err := parseProfile([]byte(data))
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("parseProfile error = %v, want %q", err, tt.want)
			}
		})
	}
}

func TestAuxOnModelPathNeedsBodyCondition(t *testing.T) {
	profile := edit(minimalProfile, `"aux":[]`, `"aux":[{"name":"t","match":{"path":"/responses"},"max_per_agent":1}]`)
	for _, route := range []string{"/responses", "/responses?beta=true", "/res%70onses?beta=true"} {
		data := edit(profile, `"route":"/responses"`, `"route":"`+route+`"`)
		_, err := parseProfile([]byte(data))
		if err == nil || !strings.Contains(err.Error(), "a match on the route needs") {
			t.Errorf("route %q: expected a body condition error, got %v", route, err)
		}
	}
}

func TestInvalidRouteOmitsQuery(t *testing.T) {
	for _, route := range []string{"/bad%?key=SECRET", "https://example.invalid/responses?key=SECRET"} {
		_, err := parseProfile([]byte(edit(minimalProfile, "/responses", route)))
		if err == nil || !strings.Contains(err.Error(), "route") || strings.Contains(err.Error(), "SECRET") {
			t.Errorf("route %q: expected a redacted route error, got %v", route, err)
		}
	}
}

func TestParseProfileMinimalValid(t *testing.T) {
	p, err := parseProfile([]byte(minimalProfile))
	if err != nil {
		t.Fatalf("parseProfile: %v", err)
	}
	if got := p.Tools["shell"]; got.Name != "bash" || got.ResultContains != "Exit code: 0." {
		t.Errorf("shell tool = %+v", got)
	}
}

func planWith(t *testing.T, objs ...string) *Plan {
	t.Helper()
	var rows []Step
	for i, obj := range objs {
		s := Step{Agent: 0, Turn: 0, Call: i}
		if obj != "" {
			s.Action = mustAction(t, obj)
		}
		rows = append(rows, s)
	}
	return &Plan{Agents: [][]Step{rows}}
}

func TestOpenCodeToolDirectories(t *testing.T) {
	profile, err := LoadProfile("../../harnesses/opencode/harness.json")
	if err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(t.TempDir(), `a "quoted" folder`)
	plan := planWith(t, `{"kind":"shell","command":"pwd","sleep_ns":0,"output_bytes":0}`, "")
	plan.Agents = append(plan.Agents, []Step{
		{Agent: 1, Action: mustAction(t, `{"kind":"read","path":"file.txt","sleep_ns":0,"output_bytes":0}`)},
		{Agent: 1, Action: mustAction(t, `{"kind":"edit","path":"file.txt","old":"a","new":"b","sleep_ns":0,"output_bytes":0}`)},
	})
	if err := plan.SetWorkDir(work); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(work, "agent-1", "file.txt")
	want := map[string]map[string]string{
		"shell": {"workdir": filepath.Join(work, "agent-0"), "command": "pwd"},
		"read":  {"filePath": file},
		"edit":  {"filePath": file, "oldString": "a", "newString": "b"},
	}
	for _, rows := range plan.Agents {
		for _, row := range rows {
			if row.Action == nil {
				continue
			}
			kind := row.Action.Kind
			args, err := profile.Tools[kind].Render(row.Action, "")
			var got map[string]string
			if err != nil || json.Unmarshal([]byte(args), &got) != nil || !reflect.DeepEqual(got, want[kind]) {
				t.Errorf("%s: arguments %q, %v, want %v", kind, args, err, want[kind])
			}
		}
	}
}

func TestPlanPrepare(t *testing.T) {
	profile := loadRuiProfile(t)
	full := `{"kind":"shell","command":"true","description":"d","sleep_ns":0,"output_bytes":0}`
	noDescription := `{"kind":"shell","command":"true","sleep_ns":0,"output_bytes":0}`
	web := `{"kind":"web","sleep_ns":0,"output_bytes":0}`
	skill := `{"kind":"skill","sleep_ns":0,"output_bytes":0}`
	tests := []struct {
		name    string
		plan    *Plan
		profile *Profile
		want    string
	}{
		{"no profile", planWith(t, full), nil, "no harness profile"},
		{"unmapped kind", planWith(t, full, web), profile, `agent 0 turn 0 call 1: action kind "web" has no mapping in profile "rui"`},
		{"missing placeholder", planWith(t, full, noDescription), profile, `agent 0 turn 0 call 1: action has no key "description"`},
		{"all mapped and complete", planWith(t, full, skill, ""), profile, ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := tt.plan.Prepare(tt.profile)
			if tt.want == "" {
				if err != nil {
					t.Fatalf("Prepare: %v", err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("Prepare error = %v, want %q", err, tt.want)
			}
		})
	}
}

func TestRenderRaw(t *testing.T) {
	tool := Tool{Name: "n", Arguments: `{"cmd":"cat ${path|raw}"}`}
	got, err := tool.Render(mustAction(t, `{"kind":"n","path":"a \"b\" <c>\n\\","sleep_ns":0,"output_bytes":0}`), "")
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	if want := `{"cmd":"cat a \"b\" <c>\n\\"}`; got != want {
		t.Errorf("Render = %s, want %s", got, want)
	}
	number := mustAction(t, `{"kind":"n","path":1,"sleep_ns":0,"output_bytes":0}`)
	if _, err := tool.Render(number, ""); err == nil || !strings.Contains(err.Error(), "needs a string") {
		t.Errorf("Render error = %v, want needs a string", err)
	}
	if _, err := tool.check(number); err == nil {
		t.Error("check accepted a number for a raw placeholder")
	}
}

func TestHarnessProfilesRender(t *testing.T) {
	paths, err := filepath.Glob("../../harnesses/*/harness.json")
	if err != nil || len(paths) == 0 {
		t.Fatalf("no harness profiles: %v", err)
	}
	actions := map[string]*Action{
		"shell": mustAction(t, `{"kind":"shell","command":"printf '%s\\n' \"a b\"","description":"d","sleep_ns":0,"output_bytes":0}`),
		"read":  mustAction(t, `{"kind":"read","path":"files/f0.txt","sleep_ns":0,"output_bytes":0}`),
		"edit":  mustAction(t, `{"kind":"edit","path":"files/f0.txt","old":"p-0-f0-aaaaaa","new":"p-0-1-0-bbbbbb","sleep_ns":0,"output_bytes":0}`),
	}
	plan := &Plan{Agents: [][]Step{{{Action: actions["shell"]}, {Action: actions["read"]}, {Action: actions["edit"]}}}}
	if err := plan.SetWorkDir(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	for _, path := range paths {
		p, err := LoadProfile(path)
		if err != nil {
			t.Errorf("LoadProfile: %v", err)
			continue
		}
		for kind, action := range actions {
			got, err := p.Tools[kind].Render(action, "")
			if err != nil || !json.Valid([]byte(got)) {
				t.Errorf("%s %s: rendered %q, %v", path, kind, got, err)
			}
		}
	}
}
