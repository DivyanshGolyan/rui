// Command loadgen measures a Rui Host under a scripted load: `loadgen run` plays the
// model provider for a plan, `loadgen null` is the perfect harness that drives it.
package main

import (
	"fmt"
	"os"

	"rui/tests/loadgen/null"
	"rui/tests/loadgen/run"
)

const usage = "usage: loadgen run --plan DIR --harness FILE --out DIR [--cpus N]\n" +
	"       loadgen null --socket PATH --url URL --ca FILE [--preamble-bytes N] [--fault NAME[=AGENT]]"

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	switch os.Args[1] {
	case "run":
		os.Exit(run.Main(os.Args[2:], os.Stdin, os.Stdout, os.Stderr))
	case "null":
		os.Exit(null.Main(os.Args[2:], os.Stdout, os.Stderr))
	default:
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
}
