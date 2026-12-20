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
	header    http.Header
	body      bytes.Buffer
	pending   []byte
	flushes   int
	failWrite func(p []byte) bool
	failFlush func(pending []byte, flush int) bool
}

func (w *flakyFlusher) Header() http.Header { return w.header }

func (w *flakyFlusher) WriteHeader(int) {}

func (w *flakyFlusher) Write(p []byte) (int, error) {
	if w.failWrite != nil && w.failWrite(p) {
		return 0, errFlush
	}
	w.pending = append(w.pending, p...)
	return w.body.Write(p)
}

func (w *flakyFlusher) FlushError() error {
	w.flushes++
	pending := w.pending
	w.pending = nil
	if w.failFlush != nil && w.failFlush(pending, w.flushes) {
		return errFlush
	}
	return nil
}

func TestStreamFlushError(t *testing.T) {
	done := []byte("data: [DONE]")
	completed := []byte("response.completed")
	paced := core.Step{EventsPerS: 1000}
	cases := []struct {
		name      string
		step      core.Step
		failWrite func(p []byte) bool
		failFlush func(pending []byte, flush int) bool
		wantSent  bool
	}{
		{"completed batch flush", paced, nil, func(pending []byte, _ int) bool { return bytes.Contains(pending, completed) }, false},
		{"done batch flush", paced, nil, func(pending []byte, _ int) bool { return bytes.Contains(pending, done) }, true},
		{"done batch write", paced, func(p []byte) bool { return bytes.Contains(p, done) }, nil, true},
		{"first batch flush", paced, nil, func(_ []byte, flush int) bool { return flush == 1 }, false},
		{"whole small reply due at once", core.Step{}, nil, func(_ []byte, flush int) bool { return flush == 1 }, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			d := &driver{stop: make(chan struct{})}
			w := &flakyFlusher{header: http.Header{}, failWrite: tc.failWrite, failFlush: tc.failFlush}
			sse := responses.NewStream(responses.Reply{ResponseID: "resp-1", Text: responses.Text("abc ", 200)})
			var tm timing
			got := d.stream(context.Background(), w, "resp-1", sse, clock.Now(), tc.step, &tm)
			if tc.wantSent {
				sent, ok := got.(core.Sent)
				if !ok {
					t.Fatalf("stream = %#v, want core.Sent", got)
				}
				if sent.ResponseID != "resp-1" || sent.Now != tm.SentNs {
					t.Fatalf("Sent = %+v, want ResponseID resp-1 and Now %d", sent, tm.SentNs)
				}
				if !bytes.Contains(w.body.Bytes(), completed) || tm.ReplyBytes != w.body.Len() {
					t.Fatalf("delivered %d bytes, ReplyBytes = %d, want the reply before [DONE]", w.body.Len(), tm.ReplyBytes)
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
				t.Fatalf("flush failure before [DONE] still wrote the [DONE] event")
			}
		})
	}
}
