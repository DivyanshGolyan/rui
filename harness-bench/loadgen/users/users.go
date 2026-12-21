package users

type Outcome struct {
	Agent, Turn int
	ReadyNs     int64
	SubmittedNs int64
	AcceptedNs  int64
	Err         string
}

type Client interface {
	Prepare(agents int) error
	Submit(agent, turn int, text string, done func(Outcome))
	Close() error
}
