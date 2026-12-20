package run

import (
	"bufio"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"

	"rui/tests/loadgen/core"
)

// timing is what the handler measured for one reply. It is embedded in callRow.
type timing struct {
	RequestBytes int    `json:"request_bytes"`
	ReplyBytes   int    `json:"reply_bytes"`
	HTTP         string `json:"http"`
	HeadersNs    int64  `json:"headers_ns"`
	ReceivedNs   int64  `json:"received_ns"`
	FirstDueNs   int64  `json:"first_due_ns"`
	FirstNs      int64  `json:"first_ns"`
	DueNs        int64  `json:"due_ns"`
	SentNs       int64  `json:"sent_ns"`
	SelfLateNs   int64  `json:"self_late_ns"`
	BlockedNs    int64  `json:"blocked_ns"`
}

// callRow is one line of calls.ndjson (contract section 8).
type callRow struct {
	Agent      int     `json:"agent"`
	Turn       int     `json:"turn"`
	Call       int     `json:"call"`
	ResponseID string  `json:"response_id"`
	Kind       *string `json:"kind"`
	SleepNs    int64   `json:"sleep_ns"`
	Cutoff     bool    `json:"cutoff"`
	Proof      string  `json:"proof"`
	ArgsNs     *int64  `json:"args_ns,omitempty"`
	timing
	dispatchNs int64
}

// userRow is one line of users.ndjson.
type userRow struct {
	Agent       int   `json:"agent"`
	Turn        int   `json:"turn"`
	DueNs       int64 `json:"due_ns"`
	SubmittedNs int64 `json:"submitted_ns"`
	AcceptedNs  int64 `json:"accepted_ns"`
}

// parameters records the inputs of a run in run.json.
type parameters struct {
	Cpus    int    `json:"cpus"`
	Plan    string `json:"plan"`
	Harness string `json:"harness"`
}

// runFile is run.json.
type runFile struct {
	Version       int        `json:"version"`
	Status        string     `json:"status"`
	PlanDigest    string     `json:"plan_digest"`
	HarnessDigest string     `json:"harness_digest"`
	Build         string     `json:"build"`
	Parameters    parameters `json:"parameters"`
	StartNs       int64      `json:"start_ns"`
	BeginNs       int64      `json:"begin_ns"`
	EndNs         int64      `json:"end_ns"`
	DrainedNs     int64      `json:"drained_ns"`
	Calls         int        `json:"calls"`
	AuxCalls      int        `json:"aux_calls"`
	Failure       *failedOut `json:"failure"`
	Health        *healthOut `json:"health"`
}

// failure is the cause of a failed run. Agent, Turn and Call are set together.
type failure struct {
	Phase      string `json:"phase"`
	Agent      *int   `json:"agent,omitempty"`
	Turn       *int   `json:"turn,omitempty"`
	Call       *int   `json:"call,omitempty"`
	ResponseID string `json:"response_id,omitempty"`
	State      string `json:"state,omitempty"`
	Reason     string `json:"reason,omitempty"`
}

// failedOut is the "failed" control message and the failure object of run.json.
type failedOut struct {
	Type string `json:"type"`
	failure
	Cursors cursorsOut `json:"cursors"`
}

type cursorsOut struct {
	List  []cursorOut `json:"list"`
	Total int         `json:"total"`
}

type cursorOut struct {
	Agent int    `json:"agent"`
	Turn  int    `json:"turn"`
	State string `json:"state"`
	Owed  string `json:"owed"`
}

func failureFrom(f core.Failure) failure {
	out := failure{Phase: f.Phase, ResponseID: f.ResponseID, State: f.State, Reason: f.Reason}
	if f.HasAgent {
		agent, turn, call := f.Agent, f.Turn, f.Call
		out.Agent, out.Turn, out.Call = &agent, &turn, &call
	}
	return out
}

// buildID is "<go version> <vcs revision>", or "unknown" for the revision.
func buildID() string {
	rev := "unknown"
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			if s.Key == "vcs.revision" && s.Value != "" {
				rev = s.Value
			}
		}
	}
	return runtime.Version() + " " + rev
}

func writeNDJSON[T any](path string, rows []T) (err error) {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer func() {
		if cerr := f.Close(); err == nil {
			err = cerr
		}
	}()
	w := bufio.NewWriter(f)
	enc := json.NewEncoder(w)
	for _, r := range rows {
		if err := enc.Encode(r); err != nil {
			return err
		}
	}
	return w.Flush()
}

func writeRunFile(path string, rf runFile) error {
	b, err := json.MarshalIndent(rf, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(b, '\n'), 0o644)
}

// writeLedger writes calls.ndjson, users.ndjson and run.json into out.
func writeLedger(out string, calls []*callRow, users []*userRow, rf runFile) error {
	return errors.Join(
		writeNDJSON(filepath.Join(out, "calls.ndjson"), calls),
		writeNDJSON(filepath.Join(out, "users.ndjson"), users),
		writeRunFile(filepath.Join(out, "run.json"), rf),
	)
}
