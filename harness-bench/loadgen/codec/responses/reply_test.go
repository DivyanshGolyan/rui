package responses

import (
	"reflect"
	"testing"
)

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
			if got := (Codec{}).Header(tt.responseID); !reflect.DeepEqual(got, tt.want) {
				t.Errorf("Header(%q) = %v, want %v", tt.responseID, got, tt.want)
			}
		})
	}
}
