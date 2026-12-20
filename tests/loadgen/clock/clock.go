package clock

import (
	"syscall"
	"time"
	"unsafe"
)

// Linux: CLOCK_MONOTONIC is clock id 1 and is not moved by clock_settime.
const clockMonotonic = 1

var (
	t0   = time.Now()
	base = kernelNow()
)

func Now() int64 {
	return base + int64(time.Since(t0))
}

func kernelNow() int64 {
	var ts syscall.Timespec
	syscall.Syscall(syscall.SYS_CLOCK_GETTIME, clockMonotonic, uintptr(unsafe.Pointer(&ts)), 0)
	return ts.Nano()
}
