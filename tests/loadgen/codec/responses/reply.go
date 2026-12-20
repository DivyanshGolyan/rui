package responses

import "strings"

// Text returns line repeated and cut to n bytes. line must not be empty.
func Text(line string, n int) string {
	return strings.Repeat(line, n/len(line)+1)[:n]
}

// Header returns the response headers of a reply, without :status.
func Header(responseID string) [][2]string {
	return [][2]string{
		{"content-type", "text/event-stream"},
		{"x-request-id", responseID},
		{"openai-model", servedModel},
	}
}
