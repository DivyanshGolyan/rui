package codec

import (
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
