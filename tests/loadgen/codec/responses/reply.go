package responses

import "strings"

func Text(line string, n int) string {
	return strings.Repeat(line, n/len(line)+1)[:n]
}

func Header(responseID string) [][2]string {
	return [][2]string{
		{"content-type", "text/event-stream"},
		{"x-request-id", responseID},
		{"openai-model", servedModel},
	}
}
