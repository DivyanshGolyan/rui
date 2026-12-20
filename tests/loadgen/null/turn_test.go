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

func TestShellFor(t *testing.T) {
	tests := []struct {
		name       string
		args       string
		wantSleep  time.Duration
		wantOutput int
		wantErr    bool
	}{
		{name: "sleep then work", args: argsFor("sleep 0.05 && printf x"), wantSleep: 50 * time.Millisecond},
		{name: "whole seconds", args: argsFor("sleep 2"), wantSleep: 2 * time.Second},
		{name: "sleep not at the start", args: argsFor("echo sleep 3")},
		{name: "no sleep", args: argsFor("ls")},
		{name: "no cmd", args: `{}`},
		{name: "cmd not a string", args: `{"cmd":3}`},
		{name: "output only", args: argsFor("printf '%01024d' 0"), wantOutput: 1024},
		{name: "sleep and output", args: argsFor("sleep 5.0 && printf '%016384d' 0"), wantSleep: 5 * time.Second, wantOutput: 16384},
		{name: "fractional sleep and output", args: argsFor("sleep 12.5 && printf '%0256d' 0"), wantSleep: 12500 * time.Millisecond, wantOutput: 256},
		{name: "output not at the start", args: argsFor("echo printf '%01024d' 0")},
		{name: "zero width is not a size", args: argsFor("printf '%00d' 0")},
		{name: "not JSON", args: `{`, wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			sleep, output, err := shellFor(tc.args)
			if (err != nil) != tc.wantErr {
				t.Fatalf("shellFor(%s) error %v, want error %v", tc.args, err, tc.wantErr)
			}
			if sleep != tc.wantSleep || output != tc.wantOutput {
				t.Fatalf("shellFor(%s) = %v, %d, want %v, %d", tc.args, sleep, output, tc.wantSleep, tc.wantOutput)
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
