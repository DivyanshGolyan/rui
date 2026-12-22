package responses

import "harnessbench/loadgen/codec"

type Codec struct{}

func (Codec) Header(responseID string) [][2]string {
	return [][2]string{
		{"content-type", "text/event-stream"},
		{"x-request-id", responseID},
		{"openai-model", servedModel},
	}
}

func (Codec) Stream(r codec.Reply) codec.Stream { return NewStream(r) }

func (Codec) Message(r codec.Reply) []byte {
	s := NewStream(r)
	return codec.JSON(struct {
		Object string `json:"object"`
		completedBody
	}{"response", completedBody{ID: r.ResponseID, Status: "completed", Model: servedModel, Output: s.output(),
		Usage: usage{Input: 7, Output: 11, Total: 18}}})
}

func (Codec) Models(id string) []byte {
	return codec.JSON(map[string]any{"object": "list",
		"data": []any{map[string]any{"id": id, "object": "model", "created": 0, "owned_by": "bench"}}})
}
