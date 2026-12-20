// Package clock gives loadgen its time base: CLOCK_MONOTONIC in nanoseconds,
// the clock the Host's traces use too.
package clock

import (
	"syscall"
	"time"
	"unsafe"
)

// t0 and base are read together at init. Now adds elapsed time measured by Go's
// monotonic clock, which is the same clock on Linux, so the two never drift apart.
var (
	t0   = time.Now()
	base = kernelNow()
)

// Now returns CLOCK_MONOTONIC in nanoseconds.
func Now() int64 {
	return base + int64(time.Since(t0))
}

// kernelNow reads CLOCK_MONOTONIC straight from the kernel.
func kernelNow() int64 {
	var ts syscall.Timespec
	syscall.Syscall(syscall.SYS_CLOCK_GETTIME, 1, uintptr(unsafe.Pointer(&ts)), 0)
	return ts.Nano()
}
