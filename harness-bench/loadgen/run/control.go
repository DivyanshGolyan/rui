package run

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
)

type ctlMsg struct {
	Type   string          `json:"type"`
	Reason string          `json:"reason"`
	Users  json.RawMessage `json:"users"`
}

type ctlBad struct{ reason string }

type ctlEOF struct{}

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

type (
	listeningMsg struct {
		Type          string `json:"type"`
		Version       int    `json:"version"`
		URL           string `json:"url"`
		CAFile        string `json:"ca_file"`
		PlanDigest    string `json:"plan_digest"`
		HarnessDigest string `json:"harness_digest"`
	}
	preparedMsg struct {
		Type   string `json:"type"`
		Agents int    `json:"agents"`
	}
	seedingMsg struct {
		Type  string `json:"type"`
		Turns int    `json:"turns"`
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
