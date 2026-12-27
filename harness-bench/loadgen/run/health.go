package run

import (
	"fmt"
	"math"
	"runtime/metrics"
	"slices"
	"sync"
	"syscall"
	"time"

	"harnessbench/loadgen/clock"
)

const (
	schedMetric       = "/sched/latencies:seconds"
	minWindowNs int64 = 100e6
)

var (
	timingLimits   = limitsOut{FrameLateP99Ns: 5e6, ReleaseLateP99Ns: 5e6, DispatchP99Ns: 5e6, CPUShareMax: 0.7, SchedWaitP99Ns: 2e6}
	breakingLimits = limitsOut{FrameLateP99Ns: 50e6, ReleaseLateP99Ns: 50e6, DispatchP99Ns: 50e6, CPUShareMax: 0.7, SchedWaitP99Ns: 20e6}
)

type healthOut struct {
	Verdict  string      `json:"verdict"`
	Precise  bool        `json:"precise"`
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
	FrameLateP99Ns    int64   `json:"frame_late_p99_ns"`
	FrameLateMaxNs    int64   `json:"frame_late_max_ns"`
	ReleaseLateP99Ns  int64   `json:"release_late_p99_ns"`
	DispatchP99Ns     int64   `json:"dispatch_p99_ns"`
	CPUShareMax       float64 `json:"cpu_share_max"`
	SchedWaitP99Ns    int64   `json:"sched_wait_p99_ns"`
	BlockedP99Ns      int64   `json:"blocked_p99_ns"`
	SubmitQueuedP99Ns int64   `json:"submit_queued_p99_ns"`
}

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

func assess(calls []*callRow, users []*userRow, s *sampler, limits limitsOut) healthOut {
	var frame, dispatch, blocked, release, queued []int64
	var frameMax int64
	for _, c := range calls {
		if c.History || c.ReceivedNs == 0 {
			continue
		}
		frame = append(frame, c.SelfLateNs)
		dispatch = append(dispatch, c.dispatchNs)
		blocked = append(blocked, c.BlockedNs)
		frameMax = max(frameMax, c.SelfLateNs)
	}
	for _, u := range users {
		if u.History || u.ReadyNs == 0 {
			continue
		}
		release = append(release, u.ReadyNs-u.DueNs)
		if u.SubmittedNs != 0 {
			queued = append(queued, u.SubmittedNs-u.ReadyNs)
		}
	}
	h := healthOut{
		Limits: limits,
		Measured: measuredOut{
			FrameLateP99Ns:    p99(frame),
			FrameLateMaxNs:    frameMax,
			ReleaseLateP99Ns:  p99(release),
			DispatchP99Ns:     p99(dispatch),
			CPUShareMax:       s.cpuMax,
			SchedWaitP99Ns:    s.schedP99,
			BlockedP99Ns:      p99(blocked),
			SubmitQueuedP99Ns: p99(queued),
		},
	}
	h.Reasons = breaches(h.Measured, limits, s)
	h.Precise = len(breaches(h.Measured, timingLimits, s)) == 0
	h.Verdict = "valid"
	if len(h.Reasons) > 0 {
		h.Verdict = "invalid"
	}
	return h
}

func breaches(m measuredOut, l limitsOut, s *sampler) []string {
	reasons := []string{}
	breach := func(name string, got, limit int64) {
		if got > limit {
			reasons = append(reasons, fmt.Sprintf("%s %dns exceeds %dns", name, got, limit))
		}
	}
	breach("frame_late_p99", m.FrameLateP99Ns, l.FrameLateP99Ns)
	breach("release_late_p99", m.ReleaseLateP99Ns, l.ReleaseLateP99Ns)
	breach("dispatch_p99", m.DispatchP99Ns, l.DispatchP99Ns)
	switch {
	case s.cpuErr != nil:
		reasons = append(reasons, "cpu share unreadable: "+s.cpuErr.Error())
	case m.CPUShareMax > l.CPUShareMax:
		reasons = append(reasons, fmt.Sprintf("cpu_share_max %.3f exceeds %.3f", m.CPUShareMax, l.CPUShareMax))
	}
	if s.schedErr != nil {
		return append(reasons, "sched wait unreadable: "+s.schedErr.Error())
	}
	breach("sched_wait_p99", m.SchedWaitP99Ns, l.SchedWaitP99Ns)
	return reasons
}
