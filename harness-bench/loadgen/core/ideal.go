package core

type AgentAt struct {
	Agent    int
	Next     int
	At       int64
	InFlight bool
}

func IdealCalls(agents []AgentAt, rows [][]Step, begin, end int64) int {
	calls := 0
	for _, a := range agents {
		steps, next := rows[a.Agent], a.Next
		now := max(a.At, begin)
		if a.InFlight {
			if now < end {
				calls++
			}
			now += pause(steps[next-1])
		}
		for ; next < len(steps) && now+steps[next].FinishNs < end; next++ {
			calls++
			now += steps[next].FinishNs + pause(steps[next])
		}
	}
	return calls
}

func pause(s Step) int64 {
	if s.Action == nil {
		return 0
	}
	return s.Action.SleepNs
}
