import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { Socket } from "node:net";

export interface Attempt {
	id: string;
	finish(headers?: string[]): void;
}

export interface Recorder {
	begin(retryStart: bigint): Attempt | undefined;
	close(): Promise<void>;
}

function hostFields(id: string, headers?: string[]): string {
	if (headers?.length !== 1 || !headers[0]) return "";
	const fields = headers[0].split(",");
	if (fields.length !== 4 || !fields.every(value => /^[0-9]{1,20}$/.test(value) && BigInt(value) <= 0xffffffffffffffffn)) return "";
	const [echo, queue, handler, store] = fields.map(BigInt);
	if (echo !== BigInt(id) || handler === undefined || store === undefined || store > handler) return "";
	return `,${queue},${handler},${store}`;
}

export async function openRecorder(binary: string): Promise<Recorder | undefined> {
	let warned = false;
	const warn = () => {
		if (warned) return;
		warned = true;
		process.emitWarning("Rui profiling unavailable or disabled. Timings may be missing. Check `rui profile status`.");
	};
	let child;
	try {
		child = spawn(binary, ["profile", "record"], { env: { HOME: process.env.HOME }, stdio: ["pipe", "pipe", "ignore"] });
	} catch {
		warn();
		return;
	}
	const { stdin, stdout } = child;
	let closing = false;
	let stopped = false;
	const stop = () => {
		if (stopped) return;
		stopped = true;
		if (!closing) warn();
		stdin.destroy();
	};
	const exited = new Promise<void>(resolve => child.once("close", code => {
		if (code !== 0) warn();
		stop();
		resolve();
	}));
	const fail = () => { warn(); stop(); };
	child.on("error", fail);
	stdin.on("error", fail);
	stdout.on("error", fail);
	stdout.on("end", stop);
	const ready = await new Promise<boolean>(resolve => {
		const timer = setTimeout(() => resolve(false), 2000);
		let reply = "";
		stdout.on("data", (chunk: Buffer) => {
			if (reply === "1\n") return;
			reply += chunk.toString("latin1");
			if (reply === "1") return;
			clearTimeout(timer);
			resolve(reply === "1\n");
		});
		void exited.then(() => { clearTimeout(timer); resolve(false); });
	});
	if (!ready || stopped) {
		stop();
		child.kill("SIGKILL");
		return;
	}
	child.unref();
	if (stdin instanceof Socket) stdin.unref();
	if (stdout instanceof Socket) stdout.unref();
	let dropped = 0;
	function flushLoss() {
		if (dropped && !stopped && stdin.writable) stdin.write(`0,${dropped}\n`);
		dropped = 0;
	}
	stdin.on("drain", flushLoss);
	return {
		begin(retryStart) {
			if (stopped || closing || !stdin.writable) return;
			let id: string;
			try {
				id = (randomBytes(8).readBigUInt64BE() || 1n).toString();
			} catch {
				stop();
				return;
			}
			const start = process.hrtime.bigint();
			return { id, finish(headers) {
				if (stopped || closing || !stdin.writable) return;
				const duration = process.hrtime.bigint() - start;
				const host = hostFields(id, headers);
				if (stdin.writableNeedDrain) {
					dropped += (host ? 4 : 2) + Number(retryStart !== 0n);
					return;
				}
				stdin.write(`${id},${start},${duration},${retryStart}${host}\n`);
			} };
		},
		async close() {
			if (closing) return;
			closing = true;
			flushLoss();
			stdin.end();
			await new Promise<void>(resolve => {
				const timer = setTimeout(() => { warn(); child.kill("SIGKILL"); resolve(); }, 2000);
				void exited.then(() => { clearTimeout(timer); resolve(); });
			});
		},
	};
}
