import assert from "node:assert/strict";
import { createInterface } from "node:readline";
import { Rui, type HostSettings } from "../../src/index.ts";

export async function configureWitness<Input extends { binary: string; settings: HostSettings }>(
	witness: (rui: Rui, input: Input) => Promise<unknown>,
): Promise<void> {
	const lines = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
	const first = await lines.next();
	assert.ok(!first.done, "missing TypeScript witness input");
	const input: Input = JSON.parse(first.value);
	const rui = await Rui.connect(input.settings, { binary: input.binary });
	try {
		process.stdout.write("ready\n");
		assert.equal((await lines.next()).value, "run", "the Configure proxy was not installed");
		let result = "";
		try {
			result = JSON.stringify(await witness(rui, input));
		} finally {
			process.stdout.write(result + "\n");
		}
	} finally {
		await lines.next(); // EOF means Python restored the Host's socket.
		await rui.close();
	}
}
