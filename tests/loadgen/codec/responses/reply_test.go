package responses

import (
	"reflect"
	"strings"
	"testing"
)

func TestText(t *testing.T) {
	const line = "Reviewed the module and updated the failing case; the assertion now covers the boundary path. "
	tests := []struct {
		name string
		n    int
		want string
	}{
		{"zero", 0, ""},
		{"one byte", 1, "R"},
		{"one line", len(line), line},
		{"past one line", len(line) + 1, line + "R"},
		{"430 bytes", 430, strings.Repeat(line, 5)[:430]},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := Text(line, tt.n)
			if got != tt.want {
				t.Errorf("Text(line, %d) = %q, want %q", tt.n, got, tt.want)
			}
			if len(got) != tt.n {
				t.Errorf("len = %d, want %d", len(got), tt.n)
			}
		})
	}
}

func TestHeader(t *testing.T) {
	tests := []struct {
		name       string
		responseID string
		want       [][2]string
	}{
		{
			name:       "id",
			responseID: "r8",
			want: [][2]string{
				{"content-type", "text/event-stream"},
				{"x-request-id", "r8"},
				{"openai-model", "model-a-served"},
			},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := Header(tt.responseID); !reflect.DeepEqual(got, tt.want) {
				t.Errorf("Header(%q) = %v, want %v", tt.responseID, got, tt.want)
			}
		})
	}
}
