// Package users sends the users' messages to the harness and reports when each
// one was written and acknowledged.
package users

// Outcome is what happened to one submitted message. Err != "" means the
// harness rejected it or the connection was lost before it answered.
type Outcome struct {
	Agent, Turn int
	SubmittedNs int64
	AcceptedNs  int64
	Err         string
}

// Client talks to the harness on behalf of the users.
type Client interface {
	// Prepare opens every agent, with at most 32 unanswered opens at a time.
	Prepare(agents int) error
	// Submit writes one user message. It never blocks the caller; done is
	// called from another goroutine, once.
	Submit(agent, turn int, text string, done func(Outcome))
	// Close closes every opened agent and the connection. Messages still
	// waiting for an answer are reported with an error.
	Close() error
}
