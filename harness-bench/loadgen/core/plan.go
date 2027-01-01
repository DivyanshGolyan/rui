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
	"slices"
	"strings"
)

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
	Trailer          string `json:"trailer"`

	HistoryTurnsParallel int `json:"history_turns_parallel"`

	Levels      []int `json:"levels"`
	SettleNs    int64 `json:"settle_ns"`
	MinCalls    int   `json:"min_calls"`
	MaxWindowNs int64 `json:"max_window_ns"`

	DelayLimitNs int64 `json:"delay_limit_ns"`

	Seed json.RawMessage `json:"seed"`
}

type Action struct {
	Kind        string
	SleepNs     int64
	OutputBytes int
	Proof       string
	Fields      map[string]json.RawMessage
}

type Step struct {
	Agent, Turn, Call int
	OffsetNs          int64
	Prompt            string
	FirstNs           int64
	FinishNs          int64
	EventsPerS        float64
	HasFinish         bool
	History           bool
	ReplyBytes        int
	Action            *Action
}

type Plan struct {
	Header Header
	Agents [][]Step
	Digest string
}

var headerKeys = []string{"version", "profile", "agents", "mode", "window_ns",
	"turn_timeout_ns", "drain_ns", "cutoff_reply_bytes", "reply_line"}

var v2HeaderKeys = []string{"trailer", "history_turns_parallel"}

var levelHeaderKeys = []string{"levels", "settle_ns", "min_calls", "max_window_ns"}

var rowKeys = []string{"agent", "turn", "call", "first_ns", "reply_bytes", "action"}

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
	History    *bool           `json:"history"`
}

func LoadPlan(dir string) (*Plan, error) {
	planBytes, err := os.ReadFile(filepath.Join(dir, "plan.json"))
	if err != nil {
		return nil, err
	}
	var hdr Header
	if err := decodeObject(planBytes, &hdr, headerKeys...); err != nil {
		return nil, fmt.Errorf("plan.json: %w", err)
	}
	if err := hdr.checkKeys(planBytes); err != nil {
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
	b := &builder{count: hdr.Agents, v2: hdr.Version == 2, levels: hdr.Mode == "levels", prompts: map[promptKey]bool{}, proofs: map[string]bool{}}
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

func (p *Plan) HistoryTurns() int {
	n := 0
	for _, rows := range p.Agents {
		for _, s := range rows {
			if s.History && s.Call == 0 {
				n++
			}
		}
	}
	return n
}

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

func (h Header) checkKeys(data []byte) error {
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(data, &keys); err != nil {
		return err
	}
	for _, k := range v2HeaderKeys {
		_, ok := keys[k]
		switch {
		case h.Version == 1 && ok:
			return fmt.Errorf("key %q needs version 2", k)
		case h.Version == 2 && !ok:
			return fmt.Errorf("missing key %q", k)
		}
	}
	levels := h.Mode == "levels"
	for _, k := range levelHeaderKeys {
		_, ok := keys[k]
		switch {
		case !levels && ok:
			return fmt.Errorf("key %q needs mode levels", k)
		case levels && !ok:
			return fmt.Errorf("missing key %q", k)
		}
	}
	switch _, ok := keys["warmup_ns"]; {
	case levels && ok:
		return errors.New(`mode levels has no key "warmup_ns"`)
	case !levels && !ok:
		return errors.New(`missing key "warmup_ns"`)
	}
	return nil
}

func (h Header) check() error {
	switch {
	case h.Version != 1 && h.Version != 2:
		return fmt.Errorf("version %d is not 1 or 2", h.Version)
	case h.Version == 2 && h.Trailer != "immediate":
		return fmt.Errorf("trailer %q is not immediate", h.Trailer)
	case h.Version == 2 && h.HistoryTurnsParallel < 1:
		return errors.New("history_turns_parallel must be at least 1")
	case h.Profile == "":
		return errors.New("profile is empty")
	case h.Agents < 1:
		return errors.New("agents must be at least 1")
	case h.ReplyLine == "":
		return errors.New("reply_line is empty")
	case strings.ContainsFunc(h.ReplyLine, func(r rune) bool { return r < ' ' || r > '~' }):
		return errors.New("reply_line must be printable ASCII: text deltas are cut every 4 bytes, which would split a multibyte character")
	case h.TurnTimeoutNs <= 0:
		return errors.New("turn_timeout_ns must be positive")
	case h.WarmupNs < 0 || h.WindowNs < 0 || h.DrainNs < 0 || h.CutoffReplyBytes < 0:
		return errors.New("warmup_ns, window_ns, drain_ns and cutoff_reply_bytes must not be negative")
	case h.DelayLimitNs < 0 || h.Mode != "levels" && h.DelayLimitNs != 0:
		return errors.New("delay_limit_ns needs mode levels and must not be negative")
	}
	switch h.Mode {
	case "fixed":
		if h.WarmupNs != 0 || h.WindowNs != 0 || h.CutoffReplyBytes != 0 {
			return errors.New("fixed plans need warmup_ns, window_ns and cutoff_reply_bytes 0")
		}
	case "levels":
		return h.checkLevels()
	case "timed":
		if h.Version == 2 {
			return errors.New("version 2 plans are levels or fixed, not timed")
		}
		if h.WindowNs <= 0 || h.CutoffReplyBytes <= 0 {
			return errors.New("timed plans need window_ns and cutoff_reply_bytes above 0")
		}
	default:
		return fmt.Errorf("mode %q is not timed, fixed or levels", h.Mode)
	}
	return nil
}

func (h Header) checkLevels() error {
	switch {
	case h.Version != 2:
		return errors.New("mode levels needs version 2")
	case h.WindowNs <= 0 || h.CutoffReplyBytes <= 0:
		return errors.New("levels plans need window_ns and cutoff_reply_bytes above 0")
	case h.MaxWindowNs < h.WindowNs:
		return errors.New("max_window_ns must be at least window_ns")
	case h.SettleNs < 0 || h.MinCalls < 0:
		return errors.New("settle_ns and min_calls must not be negative")
	case len(h.Levels) == 0 || h.Levels[len(h.Levels)-1] != h.Agents:
		return errors.New("levels must end with agents")
	}
	last := 0
	for _, n := range h.Levels {
		if n <= last {
			return errors.New("levels must be positive and increasing")
		}
		last = n
	}
	return nil
}

type builder struct {
	count   int
	v2      bool
	levels  bool
	agents  [][]Step
	prompts map[promptKey]bool
	proofs  map[string]bool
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
	if err := b.history(&s, data); err != nil {
		return err
	}
	if err := timing(&s, &r); err != nil {
		return err
	}
	if b.levels && !s.History && !s.HasFinish {
		return errors.New("a levels plan needs finish_ns on every row after the history")
	}
	action, err := parseAction(r.Action)
	if err != nil {
		return err
	}
	s.Action = action
	if err := b.proof(action); err != nil {
		return err
	}
	if s.History {
		if s.Call != 0 || s.Action != nil {
			return errors.New("a history turn is a single call with action null")
		}
	}
	newAgent, err := b.order(s)
	if err != nil {
		return err
	}
	firstTimed := !s.History && (newAgent || b.last().History)
	if err := offset(&s, &r, firstTimed); err != nil {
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

func (b *builder) history(s *Step, data []byte) error {
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(data, &keys); err != nil {
		return err
	}
	raw, ok := keys["history"]
	if !ok {
		return nil
	}
	if !b.v2 {
		return errors.New(`key "history" needs version 2`)
	}
	return json.Unmarshal(raw, &s.History)
}

func (b *builder) last() Step {
	rows := b.agents[len(b.agents)-1]
	return rows[len(rows)-1]
}

func (b *builder) proof(a *Action) error {
	if !b.v2 || a == nil {
		return nil
	}
	if _, ok := a.Fields["proof"]; !ok {
		if a.Kind == "shell" || a.Kind == "read" {
			return fmt.Errorf("a %s action needs a proof", a.Kind)
		}
		return nil
	}
	if err := decodeField(a.Fields, "proof", &a.Proof); err != nil {
		return err
	}
	if a.Proof == "" {
		return errors.New("action proof is empty")
	}
	if a.Kind == "read" {
		return nil
	}
	if b.proofs[a.Proof] {
		return fmt.Errorf("duplicate proof %q", a.Proof)
	}
	b.proofs[a.Proof] = true
	return nil
}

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
	last := b.last()
	if s.Agent == last.Agent {
		return false, b.orderInAgent(s, last)
	}
	if s.Agent != last.Agent+1 {
		return false, outOfOrder(s, last)
	}
	if last.Action != nil {
		return false, fmt.Errorf("agent %d ends with a tool call, not a final answer", last.Agent)
	}
	if last.History {
		return false, fmt.Errorf("agent %d has no turn after its history", last.Agent)
	}
	if s.Turn != 0 || s.Call != 0 {
		return false, fmt.Errorf("out of order: agent %d must start at turn 0 call 0", s.Agent)
	}
	return true, nil
}

func (b *builder) orderInAgent(s, last Step) error {
	if s.History && !last.History {
		return fmt.Errorf("agent %d turn %d: history turns come first", s.Agent, s.Turn)
	}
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

func offset(s *Step, r *rawRow, firstTimed bool) error {
	switch {
	case firstTimed && r.OffsetNs == nil:
		return errors.New("offset_ns is required on an agent's first row")
	case !firstTimed && r.OffsetNs != nil:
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
	if r.Prompt == nil || trimPrompt(*r.Prompt) == "" {
		return errors.New("prompt is required on call 0")
	}
	key := firstLine(*r.Prompt)
	if b.prompts[key] {
		return fmt.Errorf("duplicate prompt on agent %d turn %d", s.Agent, s.Turn)
	}
	b.prompts[key] = true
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
		} else if last.History {
			return fmt.Errorf("steps.ndjson: agent %d has no turn after its history", last.Agent)
		}
	}
	return nil
}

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

func (p *Plan) SetWorkDir(workDir string) error {
	root, err := filepath.Abs(workDir)
	if err != nil {
		return err
	}
	for agent, rows := range p.Agents {
		dir, err := json.Marshal(filepath.Join(root, fmt.Sprintf("agent-%d", agent)))
		if err != nil {
			return err
		}
		for _, step := range rows {
			if step.Action != nil {
				step.Action.Fields["agent_dir"] = dir
			}
		}
	}
	return nil
}

func (p *Plan) Prepare(profile *Profile) error {
	if profile == nil {
		return errors.New("no harness profile")
	}
	for agent, rows := range p.Agents {
		firstShell := -1
		for index, s := range rows {
			if s.Action == nil {
				continue
			}
			if s.Action.Kind == "shell_open" {
				return fmt.Errorf("agent %d turn %d call %d: shell_open is reserved for profile setup", agent, s.Turn, s.Call)
			}
			tool, ok := profile.Tools[s.Action.Kind]
			if !ok {
				return fmt.Errorf("agent %d turn %d call %d: action kind %q has no mapping in profile %q",
					s.Agent, s.Turn, s.Call, s.Action.Kind, profile.Name)
			}
			needsShell, err := tool.check(s.Action)
			if err != nil {
				return fmt.Errorf("agent %d turn %d call %d: %w", s.Agent, s.Turn, s.Call, err)
			}
			if needsShell && firstShell < 0 {
				firstShell = index
			}
		}
		if firstShell < 0 {
			continue
		}
		open, err := shellOpen(profile, rows[firstShell].Action)
		if err != nil {
			return fmt.Errorf("agent %d: %w", agent, err)
		}
		start := firstShell - rows[firstShell].Call
		if rows[0].History {
			start = 0
		}
		first := &rows[start]
		setup := Step{Agent: agent, Turn: first.Turn, Prompt: first.Prompt, OffsetNs: first.OffsetNs,
			History: first.History, HasFinish: true, Action: open}
		first.Prompt, first.OffsetNs = "", 0
		for i := start; i < len(rows) && rows[i].Turn == setup.Turn; i++ {
			rows[i].Call++
		}
		p.Agents[agent] = slices.Insert(rows, start, setup)
	}
	return nil
}

func shellOpen(profile *Profile, first *Action) (*Action, error) {
	tool, ok := profile.Tools["shell_open"]
	if !ok {
		return nil, errors.New("shell_id needs a shell_open mapping")
	}
	var dir string
	if decodeField(first.Fields, "agent_dir", &dir) != nil || !filepath.IsAbs(dir) {
		return nil, errors.New("shell_id needs an absolute agent_dir")
	}
	resolved, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return nil, fmt.Errorf("resolve shell directory: %w", err)
	}
	info, err := os.Stat(resolved)
	if err != nil {
		return nil, fmt.Errorf("stat shell directory: %w", err)
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("shell path %q is not a directory", resolved)
	}
	encoded, err := json.Marshal(resolved)
	if err != nil {
		return nil, err
	}
	open := &Action{Kind: "shell_open", Fields: map[string]json.RawMessage{"agent_dir": encoded}}
	if _, err := tool.Render(open, ""); err != nil {
		return nil, fmt.Errorf("shell_open: %w", err)
	}
	return open, nil
}
