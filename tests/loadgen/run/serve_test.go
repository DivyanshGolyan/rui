package run

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"testing"

	"rui/tests/loadgen/clock"
	"rui/tests/loadgen/codec/responses"
	"rui/tests/loadgen/core"
)

var errFlush = errors.New("flush failed")

type flakyFlusher struct {
	header  http.Header
	body    bytes.Buffer
	flushes int
	fail    func(body []byte, flush int) bool
}

func (w *flakyFlusher) Header() http.Header { return w.header }

func (w *flakyFlusher) WriteHeader(int) {}

func (w *flakyFlusher) Write(p []byte) (int, error) { return w.body.Write(p) }

func (w *flakyFlusher) FlushError() error {
	w.flushes++
	if w.fail(w.body.Bytes(), w.flushes) {
		return errFlush
	}
	return nil
}

func TestStreamFlushError(t *testing.T) {
	done := []byte("data: [DONE]")
	cases := []struct {
		name     string
		fail     func(body []byte, flush int) bool
		wantSent bool
	}{
		{"final batch", func(body []byte, _ int) bool { return bytes.Contains(body, done) }, true},
		{"earlier batch", func(_ []byte, flush int) bool { return flush == 1 }, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			d := &driver{stop: make(chan struct{})}
			w := &flakyFlusher{header: http.Header{}, fail: tc.fail}
			sse := responses.NewStream(responses.Reply{ResponseID: "resp-1", Text: responses.Text("abc ", 200)})
			var tm timing
			got := d.stream(context.Background(), w, "resp-1", sse, clock.Now(), core.Step{EventsPerS: 1000}, &tm)
			if tc.wantSent {
				sent, ok := got.(core.Sent)
				if !ok {
					t.Fatalf("stream = %#v, want core.Sent", got)
				}
				if sent.ResponseID != "resp-1" || sent.Now != tm.SentNs {
					t.Fatalf("Sent = %+v, want ResponseID resp-1 and Now %d", sent, tm.SentNs)
				}
				if !bytes.Contains(w.body.Bytes(), done) || tm.ReplyBytes != w.body.Len() {
					t.Fatalf("delivered %d bytes, ReplyBytes = %d, want the whole reply", w.body.Len(), tm.ReplyBytes)
				}
				return
			}
			lost, ok := got.(core.Lost)
			if !ok {
				t.Fatalf("stream = %#v, want core.Lost", got)
			}
			if lost.Reason != errFlush.Error() {
				t.Fatalf("Lost reason = %q, want %q", lost.Reason, errFlush.Error())
			}
			if bytes.Contains(w.body.Bytes(), done) {
				t.Fatalf("earlier flush failure stopped after the final batch was written")
			}
		})
	}
}
