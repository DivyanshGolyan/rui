import { mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { Rui, type HostSettings } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";

export type Step =
	| { kind: "reply"; status: number; body: string; expect?: { path: string; body: unknown } }
	| { kind: "reply_then_exit"; status: number; body: string }
	| { kind: "reply_then_fence"; status: number; body: string }
	| { kind: "hold"; status: number; body: string; receipt?: string; partial?: boolean }
	| { kind: "fence"; when: "before_ready" | "after_ready" | "with_ready" | "across_ready" }
	| { kind: "dispatch_fenced"; storeFailed: boolean }
	| { kind: "drop_probe" }
	| { kind: "legacy_ready"; store: string }
	| { kind: "echo" }
	| { kind: "exit" }
	| { kind: "hold_stdout"; socket: string }
	| { kind: "hold_ready" }
	| { kind: "hold_shutdown" }
	| { kind: "exit_before_ready" }
	| { kind: "late_fence" };

export const INSTANCE = "f".repeat(32);
export const STORE = "0123456789abcdef0123456789abcdef";
export const canonical = JSON.stringify({ version: WIRE_VERSION, type: "invocation_error", code: "canonical_store_failure" });
export const dispatched = JSON.stringify({ version: WIRE_VERSION, type: "host_unavailable", code: "dispatch_fenced" });
export const emptyPage = JSON.stringify({ version: WIRE_VERSION, type: "activity_page", delta: "full", since: "t0", items: [], more: false, end: "0", aggregates: { as_of: "0", call_activity: { total: "0", entries: [] }, queued: { count: "0" } }, work: { actions: { stop: false, interrupt: null, decide: null }, state: { kind: "idle", since: "1" } } });
export const unrelatedInvocation = JSON.stringify({ version: WIRE_VERSION, type: "invocation_error", code: "invalid_arguments" });
export const unrelatedBusy = JSON.stringify({ version: WIRE_VERSION, type: "busy", code: "ordinary_capacity_exhausted" });
// Darwin: sun_path holds 104 bytes, and macOS's temp root is long.
const RECEIPTS = "r.sock";
export const fenceLine = JSON.stringify({ rui_start_error: { code: "store_fenced", message: "the MySQL Store lost ownership or its connection; restart the Host" } }) + "\n";

function hostScript(plans: Step[][], attemptFile: string, lineFrames: object[][] = []): string {
	return String.raw`#!/usr/bin/env node
const net = require("node:net");
const fs = require("node:fs");
const path = require("node:path");
const attemptFile = ${JSON.stringify(attemptFile)};
const attempt = fs.existsSync(attemptFile) ? Number(fs.readFileSync(attemptFile, "utf8")) : 0;
fs.writeFileSync(attemptFile, String(attempt + 1));
const steps = (${JSON.stringify(plans)})[attempt] ?? [];
const frames = (${JSON.stringify(lineFrames)})[attempt] ?? [];
const queue = frames.map((value) => value);
let lineSocket, releaseUpgrade, heldUpgradeSocket;
const pump = (socket) => {
  while (queue.length > 0) {
    const value = queue[0];
    if (value.wait) return;
    queue.shift();
    if (value.drop) return socket.end();
    if (value.exit) return setTimeout(() => exit(1), 20);
    if (value.silent || value.refuse) continue;
    socket.write(frameOf(value));
  }
};
process.on("SIGUSR1", () => {
  if (releaseUpgrade) return releaseUpgrade();
  if (!lineSocket || lineSocket.destroyed || queue[0]?.wait !== true) return;
  queue.shift();
  pump(lineSocket);
});
const frameOf = (value) => { const json = Buffer.from(JSON.stringify(value)); const out = Buffer.alloc(4 + json.length); out.writeUInt32BE(json.length, 0); json.copy(out, 4); return out; };
const instance = attempt === 0 ? ${JSON.stringify(INSTANCE)} : attempt.toString(16).padStart(32, "0");
const store = steps[0]?.kind === "legacy_ready" ? steps.shift().store : ${JSON.stringify(STORE)};
const fenceLine = ${JSON.stringify(fenceLine)};
let bytes = Buffer.alloc(0), server;
const sockets = new Set();
// Receipts travel over the test's own socket, as events it reads in order; exit flushes them first.
let receipts;
const record = (name, state) => {
  receipts ??= net.createConnection(path.join(path.dirname(attemptFile), ${JSON.stringify(RECEIPTS)}));
  receipts.write(name + "." + state + "\n");
};
const exit = (code) => receipts ? receipts.end(() => process.exit(code)) : process.exit(code);
const fenceAndExit = () => process.stdout.write(fenceLine, () => exit(1));
const head = (status, body) => {
  const reason = status === 200 ? "OK" : status === 500 ? "Internal Server Error" : "Service Unavailable";
  return "HTTP/1.1 " + status + " " + reason + "\r\nContent-Length: " + Buffer.byteLength(body) + "\r\nConnection: close\r\n\r\n";
};
const respond = (socket, status, body, done) => socket.end(head(status, body) + body, done);
process.stdin.on("data", chunk => {
  bytes = Buffer.concat([bytes, chunk]);
  if (server || bytes.length < 4 || bytes.length < 4 + bytes.readUInt32BE()) return;
  const frame = JSON.parse(bytes.subarray(4, 4 + bytes.readUInt32BE()).toString());
  bytes.fill(0);
  const fence = steps[0]?.kind === "fence" ? steps[0].when : undefined;
  if (fence === "before_ready") return fenceAndExit();
  if (steps[0]?.kind === "exit_before_ready") return exit(1);
  if (steps[0]?.kind === "hold_stdout") {
    const step = steps.shift();
    const writer = 'require("node:net").createConnection(process.argv[1]).pipe(process.stdout)';
    require("node:child_process").spawn(process.execPath, ["-e", writer, step.socket], { stdio: ["ignore", "inherit", "inherit"] }).unref();
    process.once("SIGTERM", () => exit(7));
  }
  const socketPath = path.join(frame.interface.dir, "rui.sock");
  fs.rmSync(socketPath, { force: true });
  server = net.createServer(socket => {
    sockets.add(socket);
    socket.on("error", () => socket.destroy());
    socket.on("close", () => sockets.delete(socket));
    let input = "";
    let upgraded = false;
    socket.on("data", chunk => {
      if (upgraded) return;
      input += chunk.toString();
      const end = input.indexOf("\r\n\r\n");
      if (end < 0) return;
      if (input.startsWith("GET /v1/line ")) {
        // The line: hello, then the attempt's line queue, then a changed nudge for each watched Session after each watch frame,
        // as the Host sends. A marker in the queue: wait holds the queue until SIGUSR1; drop ends the line; exit ends the Host;
        // refuse answers the upgrade with a reply. Frames the client sends are read in full, so each watch set is answered.
        const refusal = queue[0] && queue[0].refuse;
        if (refusal) {
          queue.shift();
          return respond(socket, refusal.status, refusal.body);
        }
        upgraded = true;
        const upgrade = () => {
          socket.cork();
          process.nextTick(() => socket.uncork());
          socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: rui-line/1\r\nConnection: Upgrade\r\n\r\n");
          socket.write(frameOf({ type: "hello", line: 1, instance }));
          // A frame with silent set is a Host that closes its line after hello, without answering a watch.
          if (frames.some((value) => value.silent)) return socket.end();
          lineSocket = socket;
          socket.on("close", () => { if (lineSocket === socket) lineSocket = undefined; });
          pump(socket);
          let pending = Buffer.alloc(0);
          socket.on("data", bytes => {
            pending = Buffer.concat([pending, bytes]);
            while (pending.length >= 4 && pending.length >= 4 + pending.readUInt32BE(0)) {
              const length = pending.readUInt32BE(0);
              const value = JSON.parse(pending.subarray(4, 4 + length).toString());
              pending = pending.subarray(4 + length);
              if (value.type === "watch") for (const session of value.sessions) socket.write(frameOf({ type: "changed", session }));
            }
          });
        };
        if (queue[0]?.holdUpgrade) {
          queue.shift();
          const release = () => {
            releaseUpgrade = undefined;
            upgrade();
            record("upgrade", "accepted");
          };
          releaseUpgrade = release;
          heldUpgradeSocket = socket;
          socket.once("close", () => {
            heldUpgradeSocket = undefined;
            if (releaseUpgrade === release) releaseUpgrade = undefined;
            record("upgrade", "closed");
          });
          record("upgrade", "held");
          return;
        }
        if (heldUpgradeSocket) {
          // A replacement may connect before the old close reaches the Host.
          heldUpgradeSocket.once("close", () => { if (!socket.destroyed) upgrade(); });
        } else upgrade();
        return;
      }
      const length = Number(/content-length: (\d+)/i.exec(input.slice(0, end))[1]);
      if (Buffer.byteLength(input.slice(end + 4)) < length) return;
      if (input.startsWith("POST /v1/host-info ")) {
        if (steps[0]?.kind === "drop_probe") {
          process.once("SIGUSR2", fenceAndExit);
          process.once("SIGTERM", () => exit(9));
          return socket.destroy();
        }
        if (steps[0]?.kind === "dispatch_fenced") {
          return respond(socket, 503, ${JSON.stringify(dispatched)}, steps[0].storeFailed ? fenceAndExit : () => exit(1));
        }
        return respond(socket, 200, JSON.stringify({ version: ${JSON.stringify(WIRE_VERSION)}, instance, store, active_capacity: "2", intake_capacity: "100", descriptor_limit: "1024", started_at: "1", custody_occupied: "0", paused: false, innodb_doublewrite: "OFF", capabilities: { connections: [{ name: "openai", route: "key_file" }] } }));
      }
      const step = steps.shift() ?? { kind: "reply", status: 200, body: "{}" };
      if (step.expect) {
        const assert = require("node:assert/strict");
        const headers = input.slice(0, end);
        const body = input.slice(end + 4);
        assert.ok(headers.startsWith("POST " + step.expect.path + " "));
        assert.equal(/x-rui-host-instance: (\w+)/i.exec(headers)?.[1], instance);
        assert.equal(/x-rui-wire-version: (\w+)/i.exec(headers)?.[1], ${JSON.stringify(WIRE_VERSION)});
        assert.doesNotMatch(headers, /x-rui-environment-bytes:/i);
        assert.equal(Buffer.byteLength(body), length);
        assert.deepEqual(JSON.parse(body), step.expect.body);
      }
      if (step.kind === "fence") return fenceAndExit();
      if (step.kind === "exit") return exit(1);
      if (step.kind === "late_fence") { socket.destroy(); server.close(); return setTimeout(fenceAndExit, 3000); }
      if (step.kind === "echo") {
        const sentInstance = /x-rui-host-instance: ([a-f0-9]+)/i.exec(input.slice(0, end))?.[1];
        return respond(socket, 200, JSON.stringify({ sentInstance, body: input.slice(end + 4) }));
      }
      if (step.kind === "hold") {
        if (step.receipt) socket.once("close", () => record(step.receipt, "closed"));
        const reportHeld = () => { if (step.receipt) record(step.receipt, "held"); };
        if (step.partial) socket.write(head(step.status, step.body) + step.body.slice(0, 1), reportHeld);
        else reportHeld();
        return;
      }
      if (step.kind === "reply_then_exit") return respond(socket, step.status, step.body, () => exit(1));
      if (step.kind === "reply_then_fence") return respond(socket, step.status, step.body, fenceAndExit);
      return respond(socket, step.status, step.body);
    });
  }).listen(socketPath, () => {
    const ready = "ready instance=" + instance + " store=" + store + " socket=" + socketPath + " active_capacity=2\n";
    if (steps[0]?.kind === "hold_ready") {
      steps.shift();
      process.once("SIGUSR1", () => process.stdout.write(ready));
      return record("ready", "held");
    }
    if (!fence || fence === "after_ready") return process.stdout.write(ready);
    steps.shift();
    const split = fence === "with_ready" ? fenceLine.length : fenceLine.indexOf("store_fenced");
    process.once("SIGTERM", () => process.stdout.write(fenceLine.slice(split), () => exit(1)));
    process.stdout.write(ready + fenceLine.slice(0, split));
  });
});
process.stdin.on("end", () => {
  if (!server) return exit(0);
  if (steps[0]?.kind === "hold_shutdown") return record("stdin", "closed");
  for (const socket of sockets) socket.destroy();
  server.close(() => exit(0));
});
`;
}

function settings(directory: string): HostSettings {
	return {
		store: { sqlite: { dir: join(directory, "store") } },
		providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: "sk-store-failed-test" } },
	};
}

export async function openScripted(...plans: Step[][]) {
	return openScriptedLine([], ...plans);
}

export async function openScriptedLine(lineFrames: object[][], ...plans: Step[][]) {
	const directory = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-store-failed-")));
	const executable = join(directory, "host.cjs");
	writeFileSync(executable, hostScript(plans, join(directory, "attempts"), lineFrames), { mode: 0o700 });
	// FSEvents (#2831): a stream starts after fs.watch returns and can miss the event.
	const received = new Set<string>();
	const wakes = new Set<() => void>();
	const reporters = new Set<Socket>();
	const receipts = createServer((socket) => {
		reporters.add(socket);
		socket.on("close", () => reporters.delete(socket));
		socket.setEncoding("utf8");
		let pending = "";
		socket.on("data", (chunk: string) => {
			const lines = (pending + chunk).split("\n");
			pending = lines.pop() ?? "";
			for (const line of lines) received.add(line);
			for (const wake of wakes) wake();
		});
	});
	await new Promise<void>((resolve, reject) => {
		receipts.once("error", reject);
		receipts.listen(join(directory, RECEIPTS), resolve);
	});
	const stopReceipts = () => new Promise<void>((resolve) => {
		for (const socket of reporters) socket.destroy();
		receipts.close(() => resolve());
	});
	let rui: Rui;
	try {
		rui = await Rui.connect(settings(directory), { binary: executable });
	} catch (error) {
		await stopReceipts();
		rmSync(directory, { recursive: true, force: true });
		throw error;
	}
	return {
		rui,
		receipt(name: string, state: "held" | "closed" | "accepted", signal: AbortSignal): Promise<void> {
			const key = `${name}.${state}`;
			return new Promise((resolve, reject) => {
				const settle = (outcome: () => void) => {
					wakes.delete(wake);
					signal.removeEventListener("abort", abort);
					outcome();
				};
				const wake = () => { if (received.has(key)) settle(resolve); };
				const abort = () => settle(() => reject(signal.reason));
				if (signal.aborted) return abort();
				wakes.add(wake);
				signal.addEventListener("abort", abort, { once: true });
				wake();
			});
		},
		close: async () => {
			await rui.close();
			await stopReceipts();
			rmSync(directory, { recursive: true, force: true });
		},
	};
}

export const info = (rui: Rui) => rui.call("/v1/scripted", JSON.stringify({ version: WIRE_VERSION, kind: "scripted", store: rui.hostInfo?.store }));

export async function failureOf(call: Promise<unknown>): Promise<unknown> {
	try {
		await call;
		return undefined;
	} catch (error) {
		return error;
	}
}
