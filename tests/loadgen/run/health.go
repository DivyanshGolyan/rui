package run

import (
	"fmt"
	"math"
	"runtime/metrics"
	"slices"
	"sync"
	"syscall"
	"time"

	"rui/tests/loadgen/clock"
)

// Health limits (contract section 7). A breach makes the verdict "invalid"; it never
// changes the status of the run.
const (
	limitFrameLateP99Ns   int64   = 5e6
	limitReleaseLateP99Ns int64   = 5e6
	limitDispatchP99Ns    int64   = 5e6
	limitSchedWaitP99Ns   int64   = 2e6
	limitCPUShareMax      float64 = 0.7
	schedMetric                   = "/sched/latencies:seconds"
	minWindowNs           int64   = 100e6
)

type healthOut struct {
	Verdict  string      `json:"verdict"`
	Reasons  []string    `json:"reasons"`
	Limits   limitsOut   `json:"limits"`
	Measured measuredOut `json:"measured"`
}

type limitsOut struct {
	FrameLateP99Ns   int64   `json:"frame_late_p99_ns"`
	ReleaseLateP99Ns int64   `json:"release_late_p99_ns"`
	DispatchP99Ns    int64   `json:"dispatch_p99_ns"`
	CPUShareMax      float64 `json:"cpu_share_max"`
	SchedWaitP99Ns   int64   `json:"sched_wait_p99_ns"`
}

type measuredOut struct {
	FrameLateP99Ns   int64   `json:"frame_late_p99_ns"`
	FrameLateMaxNs   int64   `json:"frame_late_max_ns"`
	ReleaseLateP99Ns int64   `json:"release_late_p99_ns"`
	DispatchP99Ns    int64   `json:"dispatch_p99_ns"`
	CPUShareMax      float64 `json:"cpu_share_max"`
	SchedWaitP99Ns   int64   `json:"sched_wait_p99_ns"`
	BlockedP99Ns     int64   `json:"blocked_p99_ns"`
}

// histo is a copy of a runtime/metrics float64 histogram.
type histo struct {
	counts  []uint64
	buckets []float64
}

func readSched() (histo, error) {
	s := []metrics.Sample{{Name: schedMetric}}
	metrics.Read(s)
	if s[0].Value.Kind() != metrics.KindFloat64Histogram {
		return histo{}, fmt.Errorf("metric %s is not readable", schedMetric)
	}
	h := s[0].Value.Float64Histogram()
	return histo{counts: slices.Clone(h.Counts), buckets: slices.Clone(h.Buckets)}, nil
}

// schedP99Ns is the p99 of the scheduler latency samples taken between start and end.
// The value is the upper bound of the bucket holding the 99th sample.
func schedP99Ns(start, end histo) (int64, error) {
	if len(start.counts) != len(end.counts) || len(end.buckets) != len(end.counts)+1 {
		return 0, fmt.Errorf("%s histogram changed shape", schedMetric)
	}
	diff := make([]uint64, len(end.counts))
	var total uint64
	for i := range diff {
		diff[i] = end.counts[i] - start.counts[i]
		total += diff[i]
	}
	if total == 0 {
		return 0, nil
	}
	rank := (total*99 + 99) / 100
	var cum uint64
	for i, c := range diff {
		cum += c
		if cum < rank {
			continue
		}
		hi := end.buckets[i+1]
		if math.IsInf(hi, 1) {
			hi = end.buckets[i]
		}
		return int64(hi * 1e9), nil
	}
	return 0, nil
}

func processCPU() (int64, error) {
	var ru syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &ru); err != nil {
		return 0, err
	}
	return ru.Utime.Nano() + ru.Stime.Nano(), nil
}

// sampler watches process CPU share once a second and the scheduler latency histogram
// between go and drained.
type sampler struct {
	cpus     int
	prevWall int64
	prevCPU  int64
	cpuMax   float64
	cpuErr   error

	startH   histo
	startErr error
	schedP99 int64
	schedErr error

	stop, done chan struct{}
	once       sync.Once
}

func startSampler(cpus int) *sampler {
	s := &sampler{cpus: cpus, stop: make(chan struct{}), done: make(chan struct{})}
	s.startH, s.startErr = readSched()
	cpu, err := processCPU()
	s.cpuErr = err
	s.prevCPU = cpu
	s.prevWall = clock.Now()
	go s.run()
	return s
}

func (s *sampler) run() {
	defer close(s.done)
	t := time.NewTicker(time.Second)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			s.sample(false)
		case <-s.stop:
			s.sample(true)
			return
		}
	}
}

// sample adds the window since the last sample. A final window shorter than
// minWindowNs is skipped because its share is too noisy to judge.
func (s *sampler) sample(final bool) {
	if s.cpuErr != nil {
		return
	}
	wall := clock.Now()
	cpu, err := processCPU()
	if err != nil {
		s.cpuErr = err
		return
	}
	window := wall - s.prevWall
	if window <= 0 || (final && window < minWindowNs) {
		return
	}
	share := float64(cpu-s.prevCPU) / float64(window) / float64(s.cpus)
	s.cpuMax = max(s.cpuMax, share)
	s.prevWall, s.prevCPU = wall, cpu
}

// finish stops the CPU sampler and reads the scheduler histogram. It is safe to call twice.
func (s *sampler) finish() {
	s.once.Do(func() {
		close(s.stop)
		<-s.done
		end, err := readSched()
		switch {
		case s.startErr != nil:
			s.schedErr = s.startErr
		case err != nil:
			s.schedErr = err
		default:
			s.schedP99, s.schedErr = schedP99Ns(s.startH, end)
		}
	})
}

func p99(v []int64) int64 {
	if len(v) == 0 {
		return 0
	}
	slices.Sort(v)
	return v[(len(v)*99+99)/100-1]
}

// assess computes the health verdict of a finished run from its ledger rows.
func assess(calls []*callRow, users []*userRow, s *sampler) healthOut {
	var frame, dispatch, blocked, release []int64
	var frameMax int64
	for _, c := range calls {
		frame = append(frame, c.SelfLateNs)
		dispatch = append(dispatch, c.dispatchNs)
		blocked = append(blocked, c.BlockedNs)
		frameMax = max(frameMax, c.SelfLateNs)
	}
	for _, u := range users {
		release = append(release, u.SubmittedNs-u.DueNs)
	}
	h := healthOut{
		Reasons: []string{},
		Limits: limitsOut{
			FrameLateP99Ns:   limitFrameLateP99Ns,
			ReleaseLateP99Ns: limitReleaseLateP99Ns,
			DispatchP99Ns:    limitDispatchP99Ns,
			CPUShareMax:      limitCPUShareMax,
			SchedWaitP99Ns:   limitSchedWaitP99Ns,
		},
		Measured: measuredOut{
			FrameLateP99Ns:   p99(frame),
			FrameLateMaxNs:   frameMax,
			ReleaseLateP99Ns: p99(release),
			DispatchP99Ns:    p99(dispatch),
			CPUShareMax:      s.cpuMax,
			SchedWaitP99Ns:   s.schedP99,
			BlockedP99Ns:     p99(blocked),
		},
	}
	m, l := h.Measured, h.Limits
	breach := func(name string, got, limit int64) {
		if got > limit {
			h.Reasons = append(h.Reasons, fmt.Sprintf("%s %dns exceeds %dns", name, got, limit))
		}
	}
	breach("frame_late_p99", m.FrameLateP99Ns, l.FrameLateP99Ns)
	breach("release_late_p99", m.ReleaseLateP99Ns, l.ReleaseLateP99Ns)
	breach("dispatch_p99", m.DispatchP99Ns, l.DispatchP99Ns)
	switch {
	case s.cpuErr != nil:
		h.Reasons = append(h.Reasons, "cpu share unreadable: "+s.cpuErr.Error())
	case m.CPUShareMax > l.CPUShareMax:
		h.Reasons = append(h.Reasons, fmt.Sprintf("cpu_share_max %.3f exceeds %.3f", m.CPUShareMax, l.CPUShareMax))
	}
	switch {
	case s.schedErr != nil:
		h.Reasons = append(h.Reasons, "sched wait unreadable: "+s.schedErr.Error())
	default:
		breach("sched_wait_p99", m.SchedWaitP99Ns, l.SchedWaitP99Ns)
	}
	h.Verdict = "valid"
	if len(h.Reasons) > 0 {
		h.Verdict = "invalid"
	}
	return h
}
