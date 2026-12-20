package run

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
)

// ctlMsg is one line the runner sends on stdin (contract section 5).
type ctlMsg struct {
	Type   string          `json:"type"`
	Reason string          `json:"reason"`
	Users  json.RawMessage `json:"users"`
}

// ctlBad is a stdin line that could not be read.
type ctlBad struct{ reason string }

// ctlEOF is stdin closing.
type ctlEOF struct{}

// readControl reads runner lines and passes each to post until post returns false,
// stdin fails, or stdin closes. It runs in its own goroutine and never writes stdout.
func readControl(r io.Reader, post func(any) bool) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var m ctlMsg
		if err := json.Unmarshal(line, &m); err != nil {
			post(ctlBad{reason: "bad control line: " + err.Error()})
			return
		}
		if !post(m) {
			return
		}
	}
	if err := sc.Err(); err != nil {
		post(ctlBad{reason: "read control: " + err.Error()})
		return
	}
	post(ctlEOF{})
}

// Messages the generator prints on stdout.
type (
	listeningMsg struct {
		Type          string `json:"type"`
		URL           string `json:"url"`
		CAFile        string `json:"ca_file"`
		PlanDigest    string `json:"plan_digest"`
		HarnessDigest string `json:"harness_digest"`
	}
	preparedMsg struct {
		Type   string `json:"type"`
		Agents int    `json:"agents"`
	}
	startedMsg struct {
		Type    string `json:"type"`
		StartNs int64  `json:"start_ns"`
		BeginNs int64  `json:"begin_ns"`
		EndNs   int64  `json:"end_ns"`
	}
	drainedMsg struct {
		Type string `json:"type"`
		AtNs int64  `json:"at_ns"`
	}
	finishedMsg struct {
		Type   string `json:"type"`
		Status string `json:"status"`
		Calls  int    `json:"calls"`
		Health string `json:"health"`
	}
)

// say writes one control message as a line on stdout. Errors go to stderr.
func say(stdout, stderr io.Writer, v any) {
	b, err := json.Marshal(v)
	if err != nil {
		fmt.Fprintf(stderr, "encode control message: %v\n", err)
		return
	}
	if _, err := stdout.Write(append(b, '\n')); err != nil {
		fmt.Fprintf(stderr, "write control message: %v\n", err)
	}
}
