package null

import (
	"fmt"
	"strconv"
	"strings"
)

// fault is one test-only change of behaviour. agent is -1 when it applies to every agent.
type fault struct {
	name  string
	agent int
}

var faultNames = map[string]bool{
	"skip-result-id": true,
	"early-result":   true,
	"retry":          true,
	"stall-reader":   true,
	"drop-agent":     true,
}

// parseFault reads NAME or NAME=AGENT. The empty string is no fault.
func parseFault(s string) (fault, error) {
	if s == "" {
		return fault{}, nil
	}
	name, agentText, limited := strings.Cut(s, "=")
	if !faultNames[name] {
		return fault{}, fmt.Errorf("unknown fault %q", name)
	}
	f := fault{name: name, agent: -1}
	if limited {
		n, err := strconv.Atoi(agentText)
		if err != nil || n < 0 {
			return fault{}, fmt.Errorf("fault %s: agent %q is not an agent number", name, agentText)
		}
		f.agent = n
	}
	return f, nil
}

// on reports whether f is the fault called name and applies to agent.
func (f fault) on(name string, agent int) bool {
	return f.name == name && (f.agent < 0 || f.agent == agent)
}
