package core

import "testing"

func TestMatchAux(t *testing.T) {
	p, err := parseProfile([]byte(edit(minimalProfile, `"aux":[]`, `"aux":[
		{"name":"title","match":{"path":"/responses","no_tools":true,"system_contains":"title"},"reply_text":"T","max_per_agent":1},
		{"name":"small","match":{"path":"/responses","model":"tiny"},"max_per_agent":2},
		{"name":"root","match":{"path":"/"},"max_per_agent":1}]`)))
	if err != nil {
		t.Fatal(err)
	}
	system := func() string { return "write a title" }
	cases := []struct {
		name string
		req  AuxRequest
		want string
	}{
		{"all conditions", AuxRequest{Path: "/responses", Object: true, System: system}, "title"},
		{"a scored call has tools", AuxRequest{Path: "/responses", Object: true, Tools: 3, System: system}, ""},
		{"model", AuxRequest{Path: "/responses", Object: true, Tools: 3, Model: "tiny", System: system}, "small"},
		{"path only needs no body", AuxRequest{Path: "/"}, "root"},
		{"body conditions need a body", AuxRequest{Path: "/responses"}, ""},
		{"other path", AuxRequest{Path: "/v1/models"}, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := ""
			if a := p.MatchAux(tc.req); a != nil {
				got = a.Name
			}
			if got != tc.want {
				t.Errorf("MatchAux = %q, want %q", got, tc.want)
			}
		})
	}
}
