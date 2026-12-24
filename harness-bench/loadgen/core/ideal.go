package core

type AgentAt struct {
	Agent    int
	Next     int
	At       int64
	InFlight bool
}

func IdealCalls(agents []AgentAt, rows [][]Step, begin, end int64) int {
	calls, _, _ := ideal(agents, rows, begin, end)
	return calls
}

func ideal(agents []AgentAt, rows [][]Step, begin, end int64) (calls, messages int, first int64) {
	first = end
	for _, a := range agents {
		steps, next := rows[a.Agent], a.Next
		now := max(a.At, begin)
		if a.InFlight {
			if now < end {
				calls++
				first = min(first, now)
			}
			now += pause(steps[next-1])
		}
		for ; next < len(steps); next++ {
			if steps[next].Call == 0 && !steps[next].History && now < end {
				messages++
			}
			if now+steps[next].FinishNs >= end {
				break
			}
			calls++
			first = min(first, now+steps[next].FinishNs)
			now += steps[next].FinishNs + pause(steps[next])
		}
	}
	return calls, messages, first
}

func pause(s Step) int64 {
	if s.Action == nil {
		return 0
	}
	return s.Action.SleepNs
}
