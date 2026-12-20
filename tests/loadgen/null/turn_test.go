package null

import (
	"context"
	"encoding/json"
	"errors"
	"testing"
	"time"
)

func argsFor(cmd string) string {
	b, _ := json.Marshal(map[string]string{"cmd": cmd})
	return string(b)
}

func TestSleepFor(t *testing.T) {
	tests := []struct {
		name    string
		args    string
		want    time.Duration
		wantErr bool
	}{
		{name: "sleep then work", args: argsFor("sleep 0.05 && printf x"), want: 50 * time.Millisecond},
		{name: "whole seconds", args: argsFor("sleep 2"), want: 2 * time.Second},
		{name: "sleep not at the start", args: argsFor("echo sleep 3"), want: 0},
		{name: "no sleep", args: argsFor("ls"), want: 0},
		{name: "no cmd", args: `{}`, want: 0},
		{name: "cmd not a string", args: `{"cmd":3}`, want: 0},
		{name: "not JSON", args: `{`, wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := sleepFor(tc.args)
			if (err != nil) != tc.wantErr {
				t.Fatalf("sleepFor(%s) error %v, want error %v", tc.args, err, tc.wantErr)
			}
			if got != tc.want {
				t.Fatalf("sleepFor(%s) = %v, want %v", tc.args, got, tc.want)
			}
		})
	}
}

func TestSleepCtx(t *testing.T) {
	if err := sleepCtx(context.Background(), 0); err != nil {
		t.Fatalf("zero sleep: error %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := sleepCtx(ctx, time.Hour); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled sleep: error %v, want context.Canceled", err)
	}
}
