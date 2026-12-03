import type { AgentSpec, HostSettings } from "../../src/index.ts";
import { WIRE_VERSION } from "../../src/transport.ts";
import { configureWitness } from "./configure-witness.ts";

// The Python fixture supplies either real Store engine and compares this report
// with creation through the CLI and the actual terminal frontend.
await configureWitness<{
	binary: string; settings: HostSettings; binding: AgentSpec & { workspace: string; model: string };
}>(async (rui, { binding }) => {
	const session = await rui.sessions.create(binding, { idempotencyKey: "empty-creation:typescript:0" });
	const report = await rui.call("/v1/inspect-session", JSON.stringify({
		version: WIRE_VERSION, kind: "inspect_session", store: rui.hostInfo!.store, session: session.id,
	}));
	return JSON.parse(report.toString("utf8"));
});
