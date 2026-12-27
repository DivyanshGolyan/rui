package clock

import (
	"testing"
	"time"
)

func TestNowIncreases(t *testing.T) {
	first := Now()
	deadline := time.Now().Add(time.Second)
	for Now() <= first {
		if time.Now().After(deadline) {
			t.Fatalf("Now stayed at %d for one second", first)
		}
	}
}

func TestNowMatchesKernel(t *testing.T) {
	for i := 0; i < 100; i++ {
		before := kernelNow()
		got := Now()
		after := kernelNow()
		if got < before-int64(time.Millisecond) || got > after+int64(time.Millisecond) {
			t.Fatalf("Now() = %d, kernel readings %d..%d differ by more than 1 ms", got, before, after)
		}
	}
}

func TestAtPreservesMonotonicTime(t *testing.T) {
	before := time.Now().Add(time.Minute)
	at := At(Now() + int64(time.Minute))
	after := time.Now().Add(time.Minute)
	if at.Before(before) || at.After(after) {
		t.Fatalf("deadline %v outside %v..%v", at, before, after)
	}
}
