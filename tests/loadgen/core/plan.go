// Package core holds loadgen's plan and harness profile loading and the
// per-agent state machine. It reads files only in LoadPlan and LoadProfile,
// and it never reads a clock: every time arrives as an argument.
package core

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// Header is the content of plan.json (contract section 1).
type Header struct {
	Version          int    `json:"version"`
	Profile          string `json:"profile"`
	Agents           int    `json:"agents"`
	Mode             string `json:"mode"`
	WarmupNs         int64  `json:"warmup_ns"`
	WindowNs         int64  `json:"window_ns"`
	TurnTimeoutNs    int64  `json:"turn_timeout_ns"`
	DrainNs          int64  `json:"drain_ns"`
	CutoffReplyBytes int    `json:"cutoff_reply_bytes"`
	ReplyLine        string `json:"reply_line"`
}

// Action is one tool call of a plan row. Fields holds every key of the action
// object, including kind, sleep_ns and output_bytes, for the profile template.
type Action struct {
	Kind        string
	SleepNs     int64
	OutputBytes int
	Fields      map[string]json.RawMessage
}

// Step is one row of steps.ndjson: one model reply of one agent's turn.
// Exactly one of FinishNs (with HasFinish) and EventsPerS is set.
type Step struct {
	Agent, Turn, Call int
	OffsetNs          int64
	Prompt            string
	FirstNs           int64
	FinishNs          int64
	EventsPerS        float64
	HasFinish         bool
	ReplyBytes        int
	Action            *Action
}

// Plan is a validated plan directory. Agents[i] holds agent i's rows in order.
type Plan struct {
	Header Header
	Agents [][]Step
	Digest string
}

var headerKeys = []string{"version", "profile", "agents", "mode", "warmup_ns", "window_ns",
	"turn_timeout_ns", "drain_ns", "cutoff_reply_bytes", "reply_line"}

var rowKeys = []string{"agent", "turn", "call", "first_ns", "reply_bytes", "action"}

// rawRow is one steps.ndjson line. Pointer fields tell an absent key or a null
// from a zero value; Action keeps the literal bytes so null is visible.
type rawRow struct {
	Agent      *int            `json:"agent"`
	Turn       *int            `json:"turn"`
	Call       *int            `json:"call"`
	OffsetNs   *int64          `json:"offset_ns"`
	Prompt     *string         `json:"prompt"`
	FirstNs    *int64          `json:"first_ns"`
	FinishNs   *int64          `json:"finish_ns"`
	EventsPerS *float64        `json:"events_per_s"`
	ReplyBytes *int            `json:"reply_bytes"`
	Action     json.RawMessage `json:"action"`
}

// LoadPlan reads and validates the plan directory dir: plan.json and
// steps.ndjson, read line by line. Errors name the file and line.
func LoadPlan(dir string) (*Plan, error) {
	planBytes, err := os.ReadFile(filepath.Join(dir, "plan.json"))
	if err != nil {
		return nil, err
	}
	var hdr Header
	if err := decodeObject(planBytes, &hdr, headerKeys...); err != nil {
		return nil, fmt.Errorf("plan.json: %w", err)
	}
	if err := hdr.check(); err != nil {
		return nil, fmt.Errorf("plan.json: %w", err)
	}
	f, err := os.Open(filepath.Join(dir, "steps.ndjson"))
	if err != nil {
		return nil, err
	}
	defer f.Close()

	sum := sha256.New()
	sum.Write(planBytes)
	b := &builder{count: hdr.Agents, prompts: map[string]bool{}}
	r := bufio.NewReader(io.TeeReader(f, sum))
	for n := 1; ; n++ {
		line, err := r.ReadBytes('\n')
		if err == io.EOF && len(line) == 0 {
			break
		}
		if len(line) > 0 {
			if aerr := b.add(line); aerr != nil {
				return nil, fmt.Errorf("steps.ndjson line %d: %w", n, aerr)
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
	}
	if err := b.finish(); err != nil {
		return nil, err
	}
	return &Plan{Header: hdr, Agents: b.agents, Digest: hex.EncodeToString(sum.Sum(nil))}, nil
}

// decodeObject decodes the one JSON object in data into v. It rejects unknown
// keys and any listed key that is absent.
func decodeObject(data []byte, v any, required ...string) error {
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(data, &keys); err != nil {
		return err
	}
	if keys == nil {
		return errors.New("must be a JSON object")
	}
	for _, k := range required {
		if _, ok := keys[k]; !ok {
			return fmt.Errorf("missing key %q", k)
		}
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	return dec.Decode(v)
}

func (h Header) check() error {
	switch {
	case h.Version != 1:
		return fmt.Errorf("version %d is not 1", h.Version)
	case h.Profile == "":
		return errors.New("profile is empty")
	case h.Agents < 1:
		return errors.New("agents must be at least 1")
	case h.ReplyLine == "":
		return errors.New("reply_line is empty")
	case h.TurnTimeoutNs <= 0:
		return errors.New("turn_timeout_ns must be positive")
	case h.WarmupNs < 0 || h.WindowNs < 0 || h.DrainNs < 0 || h.CutoffReplyBytes < 0:
		return errors.New("warmup_ns, window_ns, drain_ns and cutoff_reply_bytes must not be negative")
	}
	switch h.Mode {
	case "fixed":
		if h.WarmupNs != 0 || h.WindowNs != 0 || h.CutoffReplyBytes != 0 {
			return errors.New("fixed plans need warmup_ns, window_ns and cutoff_reply_bytes 0")
		}
	case "timed":
		if h.WindowNs <= 0 || h.CutoffReplyBytes <= 0 {
			return errors.New("timed plans need window_ns and cutoff_reply_bytes above 0")
		}
	default:
		return fmt.Errorf("mode %q is not timed or fixed", h.Mode)
	}
	return nil
}

// builder collects validated rows. Rows must arrive grouped by agent and
// ordered by (turn, call), so each row is checked against the previous one.
type builder struct {
	count   int
	agents  [][]Step
	prompts map[string]bool
}

func (b *builder) add(data []byte) error {
	var r rawRow
	if err := decodeObject(data, &r, rowKeys...); err != nil {
		return err
	}
	if r.Agent == nil || r.Turn == nil || r.Call == nil || r.FirstNs == nil || r.ReplyBytes == nil {
		return errors.New("agent, turn, call, first_ns and reply_bytes must not be null")
	}
	s := Step{Agent: *r.Agent, Turn: *r.Turn, Call: *r.Call, FirstNs: *r.FirstNs, ReplyBytes: *r.ReplyBytes}
	switch {
	case s.Agent < 0 || s.Turn < 0 || s.Call < 0:
		return errors.New("agent, turn and call must not be negative")
	case s.FirstNs < 0:
		return errors.New("first_ns must not be negative")
	case s.ReplyBytes < 0:
		return errors.New("reply_bytes must not be negative")
	}
	if err := timing(&s, &r); err != nil {
		return err
	}
	action, err := parseAction(r.Action)
	if err != nil {
		return err
	}
	s.Action = action
	newAgent, err := b.order(s)
	if err != nil {
		return err
	}
	if err := offset(&s, &r, newAgent); err != nil {
		return err
	}
	if err := b.prompt(&s, &r); err != nil {
		return err
	}
	if newAgent {
		b.agents = append(b.agents, nil)
	}
	i := len(b.agents) - 1
	b.agents[i] = append(b.agents[i], s)
	return nil
}

// order checks that s continues the rows so far and reports whether it starts
// a new agent.
func (b *builder) order(s Step) (bool, error) {
	if len(b.agents) == 0 {
		if s.Agent != 0 || s.Turn != 0 || s.Call != 0 {
			return false, errors.New("the first row must be agent 0 turn 0 call 0")
		}
		return true, nil
	}
	if s.Agent >= b.count {
		return false, fmt.Errorf("agent %d is beyond the %d agents in plan.json", s.Agent, b.count)
	}
	rows := b.agents[len(b.agents)-1]
	last := rows[len(rows)-1]
	if s.Agent == last.Agent {
		return false, b.orderInAgent(s, last)
	}
	if s.Agent != last.Agent+1 {
		return false, outOfOrder(s, last)
	}
	if last.Action != nil {
		return false, fmt.Errorf("agent %d ends with a tool call, not a final answer", last.Agent)
	}
	if s.Turn != 0 || s.Call != 0 {
		return false, fmt.Errorf("out of order: agent %d must start at turn 0 call 0", s.Agent)
	}
	return true, nil
}

func (b *builder) orderInAgent(s, last Step) error {
	nextTurn := s.Turn == last.Turn+1 && s.Call == 0
	if last.Action == nil {
		if nextTurn {
			return nil
		}
		return fmt.Errorf("agent %d turn %d call %d follows a final answer", s.Agent, s.Turn, s.Call)
	}
	if s.Turn == last.Turn && s.Call == last.Call+1 {
		return nil
	}
	if nextTurn {
		return fmt.Errorf("agent %d turn %d ends with a tool call, not a final answer", s.Agent, last.Turn)
	}
	return outOfOrder(s, last)
}

func outOfOrder(s, last Step) error {
	return fmt.Errorf("out of order: agent %d turn %d call %d after agent %d turn %d call %d",
		s.Agent, s.Turn, s.Call, last.Agent, last.Turn, last.Call)
}

func offset(s *Step, r *rawRow, newAgent bool) error {
	switch {
	case newAgent && r.OffsetNs == nil:
		return errors.New("offset_ns is required on an agent's first row")
	case !newAgent && r.OffsetNs != nil:
		return errors.New("offset_ns is only allowed on an agent's first row")
	case r.OffsetNs != nil && *r.OffsetNs < 0:
		return errors.New("offset_ns must not be negative")
	}
	if r.OffsetNs != nil {
		s.OffsetNs = *r.OffsetNs
	}
	return nil
}

func (b *builder) prompt(s *Step, r *rawRow) error {
	if s.Call != 0 {
		if r.Prompt != nil {
			return errors.New("prompt is only allowed on call 0")
		}
		return nil
	}
	if r.Prompt == nil || *r.Prompt == "" {
		return errors.New("prompt is required on call 0")
	}
	if b.prompts[*r.Prompt] {
		return fmt.Errorf("duplicate prompt on agent %d turn %d", s.Agent, s.Turn)
	}
	b.prompts[*r.Prompt] = true
	s.Prompt = *r.Prompt
	return nil
}

func (b *builder) finish() error {
	if len(b.agents) != b.count {
		return fmt.Errorf("steps.ndjson: has rows for %d agents, plan.json says %d", len(b.agents), b.count)
	}
	for _, rows := range b.agents {
		if last := rows[len(rows)-1]; last.Action != nil {
			return fmt.Errorf("steps.ndjson: agent %d ends with a tool call, not a final answer", last.Agent)
		}
	}
	return nil
}

// timing sets the reply timing of s from the row, which must give exactly one
// of finish_ns and events_per_s.
func timing(s *Step, r *rawRow) error {
	switch {
	case r.FinishNs != nil && r.EventsPerS != nil:
		return errors.New("give finish_ns or events_per_s, not both")
	case r.FinishNs != nil:
		if *r.FinishNs < s.FirstNs {
			return errors.New("finish_ns is before first_ns")
		}
		s.FinishNs = *r.FinishNs
		s.HasFinish = true
	case r.EventsPerS != nil:
		if *r.EventsPerS <= 0 {
			return errors.New("events_per_s must be positive")
		}
		s.EventsPerS = *r.EventsPerS
	default:
		return errors.New("finish_ns or events_per_s is required")
	}
	return nil
}

// parseAction returns nil for a null action (the turn's final answer).
func parseAction(raw json.RawMessage) (*Action, error) {
	if string(raw) == "null" {
		return nil, nil
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil || fields == nil {
		return nil, errors.New("action must be an object or null")
	}
	a := &Action{Fields: fields}
	if err := decodeField(fields, "kind", &a.Kind); err != nil {
		return nil, err
	}
	if a.Kind == "" {
		return nil, errors.New("action kind is empty")
	}
	if err := decodeField(fields, "sleep_ns", &a.SleepNs); err != nil {
		return nil, err
	}
	if err := decodeField(fields, "output_bytes", &a.OutputBytes); err != nil {
		return nil, err
	}
	if a.SleepNs < 0 || a.OutputBytes < 0 {
		return nil, errors.New("action sleep_ns and output_bytes must not be negative")
	}
	return a, nil
}

func decodeField(fields map[string]json.RawMessage, key string, v any) error {
	raw, ok := fields[key]
	if !ok || string(raw) == "null" {
		return fmt.Errorf("missing key %q", key)
	}
	if err := json.Unmarshal(raw, v); err != nil {
		return fmt.Errorf("action %s: %w", key, err)
	}
	return nil
}

// Check reports a plan that the profile cannot run: an action kind without a
// mapping, or a ${key} of the profile's template that the action lacks.
func (p *Plan) Check(profile *Profile) error {
	if profile == nil {
		return errors.New("no harness profile")
	}
	for _, rows := range p.Agents {
		for _, s := range rows {
			if s.Action == nil {
				continue
			}
			tool, ok := profile.Tools[s.Action.Kind]
			if !ok {
				return fmt.Errorf("agent %d turn %d call %d: action kind %q has no mapping in profile %q",
					s.Agent, s.Turn, s.Call, s.Action.Kind, profile.Name)
			}
			if err := tool.check(s.Action); err != nil {
				return fmt.Errorf("agent %d turn %d call %d: %w", s.Agent, s.Turn, s.Call, err)
			}
		}
	}
	return nil
}
