import assert from "node:assert/strict";
import { ChildProcess, execFileSync, spawn } from "node:child_process";
import { channel } from "node:diagnostics_channel";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { ClientRequest, createServer } from "node:http";
import { createServer as createSocketServer, Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, sep } from "node:path";
import { test, type TestContext } from "node:test";
import { setImmediate as turn } from "node:timers/promises";

import { Rui, RuiStartError, RuiStoreFailedError, RuiUnavailableError, type HostSettings, type ClientOptions, type ExitEvent } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { INHERITED_ENVIRONMENT } from "../src/client.ts";
import { failureOf, fenceLine, info, openScripted } from "./scripted-host.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";
const key = "sk-ts-client-test";

function settings(store: string, extra: Partial<HostSettings> = {}): HostSettings {
	return {
		store: store.startsWith("mysql://") ? { mysql: { url: store } } : { sqlite: { dir: store } },
		providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key } },
		...extra,
	};
}

function connect(store: string, extra: Partial<HostSettings> = {}, options: ClientOptions = {}) {
	return Rui.connect(settings(store, extra), { binary: binary ?? "rui", ...options });
}

function newStore(): string {
	return join(realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-"))), "store");
}

test("opted-in HTTP attempts share the local profile with Host timings", { skip }, async t => {
	assert.ok(binary);
	const home = realpathSync(mkdtempSync(join(tmpdir(), "rui-profile-")));
	const previous = process.env.HOME;
	process.env.HOME = home;
	t.after(() => {
		if (previous === undefined) delete process.env.HOME; else process.env.HOME = previous;
		rmSync(home, { recursive: true, force: true });
	});
	const profile = (...args: string[]) => execFileSync(binary, ["profile", ...args], { encoding: "utf8" });
	profile("enable", "--limit-mib", "1");
	for (const enabled of [false, true]) {
		const client = await connect(join(home, "store"), {}, { profile: enabled });
		try {
			await client.sessions.list();
		} finally {
			await client.close();
		}
		const records = profile("read");
		assert.ok(!records.includes(home) && !records.includes(key));
		if (!enabled) {
			assert.doesNotMatch(records, /"phase"/);
			continue;
		}
		const attempt = records.match(/"phase":"client_attempt","attempt":"([0-9a-f]+)"/)?.[1];
		assert.ok(attempt);
		for (const phase of ["host_queue", "host_handler", "host_store"]) {
			assert.ok(records.includes(`"phase":"${phase}","attempt":"${attempt}"`));
		}
	}
});

test("the SDK helper preserves overlapping client starts even when later attempts arrive first", { skip }, t => {
	assert.ok(binary);
	const home = realpathSync(mkdtempSync(join(tmpdir(), "rui-profile-")));
	t.after(() => rmSync(home, { recursive: true, force: true }));
	const env = { HOME: home };
	const profile = (operation: string, input = "") => execFileSync(binary, ["profile", operation], { env, input, encoding: "utf8" });
	profile("enable");
	profile("record", "2,200,30,150\n1,100,250,0\n");
	const records = profile("read");
	assert.match(records, /"phase":"client_attempt","attempt":"1","start_ns":100,"duration_ns":250/);
	assert.match(records, /"phase":"client_attempt","attempt":"2","start_ns":200,"duration_ns":30/);
	assert.match(records, /"phase":"client_retry","attempt":"2","start_ns":150,"duration_ns":50/);
});

test("an existing SDK recorder cannot follow a replacement recording", { skip, timeout: 15000 }, async t => {
	assert.ok(binary);
	const home = realpathSync(mkdtempSync(join(tmpdir(), "rui-profile-")));
	const env = { HOME: home };
	const profile = (...args: string[]) => execFileSync(binary, ["profile", ...args], { env, encoding: "utf8" });
	t.after(() => rmSync(home, { recursive: true, force: true }));
	profile("enable", "--limit-mib", "1");
	const child = spawn(binary, ["profile", "record"], { env });
	t.after(() => { child.kill(); });
	const exited = once(child, "exit");
	const [ready] = await once(child.stdout, "data");
	assert.equal(String(ready), "1\n");
	profile("disable");
	profile("clear");
	profile("enable", "--limit-mib", "1");
	child.stdin.on("error", () => {});
	child.stdin.write("123,20,42,0\n");
	assert.deepEqual(await exited, [0, null]);
	assert.doesNotMatch(profile("read"), /"phase"/);
});

const clientRuntimeName = /^rui-[A-Za-z0-9]{6}$/;

async function connectInPrivateTemp(t: TestContext) {
	const store = newStore();
	const previous = process.env.TMPDIR;
	const root = mkdtempSync("/tmp/rui-ts-");
	process.env.TMPDIR = root;
	let client: Rui | undefined;
	t.after(async () => {
		if (previous === undefined) delete process.env.TMPDIR; else process.env.TMPDIR = previous;
		try {
			await client?.close();
		} finally {
			rmSync(root, { recursive: true, force: true });
		}
	});
	client = await connect(store);
	const created = readdirSync(root);
	assert.equal(created.length, 1, String(created));
	assert.match(created[0]!, clientRuntimeName);
	return { rui: client, store, root };
}

test("runtime census recognizes the client directory shape only", () => {
	for (const name of ["rui-Ab012z", "rui-000000", "rui-zzzzzz"]) assert.match(name, clientRuntimeName);
	for (const name of ["rui-overview-clicks-open.abc123", "rui-ts-abcdef", "rui-12345", "rui-1234567", "rui-12345_"]) {
		assert.doesNotMatch(name, clientRuntimeName);
	}
});

async function hostInfo(rui: Rui) {
	const body = JSON.stringify({ version: WIRE_VERSION, kind: "host_info", store: rui.hostInfo?.store });
	return JSON.parse((await rui.call("/v1/host-info", body)).toString("utf8"));
}

test("connect starts a ready Host and close stops it", { skip }, async (t) => {
	const children = observeChildren(t);
	const { rui, store, root } = await connectInPrivateTemp(t);
	const child = children.find((child) => child.pid === rui.pid);
	assert.ok(child);
	const info = await hostInfo(rui);
	assert.ok(Number(info.active_capacity) >= 1, info.active_capacity);
	assert.equal(info.capabilities.connections.find((entry: { name: string }) => entry.name === "openai")?.route, "key_file");
	assert.equal(info.store, realpathSync(store));
	assert.equal(rui.hostInfo?.innodb_doublewrite, undefined);
	assert.equal(Object.hasOwn(info, "innodb_doublewrite"), false);
	if (process.platform === "linux") {
		const pid = rui.pid;
		const environment = readFileSync(`/proc/${pid}/environ`, "utf8").split("\0").filter(Boolean);
		assert.deepEqual(environment.map((entry) => entry.split("=")[0]).sort(), INHERITED_ENVIRONMENT.filter((name) => process.env[name] !== undefined).sort());
		for (const file of ["environ", "cmdline"]) assert.ok(!readFileSync(`/proc/${pid}/${file}`, "utf8").includes(key), file);
	}

	const exits: ExitEvent[] = [];
	rui.on("exit", (exit) => exits.push(exit));
	await rui.close();
	assert.equal(child.exitCode, 0);
	assert.deepEqual(exits, [{ code: 0, signal: null, restarting: false }]);
	assert.deepEqual(readdirSync(root), [], "runtimeDir left behind");
	await assert.rejects(hostInfo(rui), RuiUnavailableError);
});

test("omitting the SQLite Store discovers its canonical identity beneath an isolated HOME", { skip }, async () => {
	const home = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-default-home-")));
	const oldHome = process.env.HOME;
	const oldStore = process.env.RUI_STORE;
	const unselected = join(home, "unselected-store");
	process.env.HOME = home;
	process.env.RUI_STORE = unselected;
	let rui: Rui | undefined;
	try {
		rui = await Rui.connect({ providers: {} }, { binary: binary ?? "rui" });
		const discovered = rui.hostInfo?.store;
		assert.ok(discovered, "readiness must discover a nonempty Store identity");
		assert.equal(discovered, realpathSync(discovered));
		assert.ok(discovered.startsWith(home + sep), "the Host must choose its Store beneath the isolated HOME");
		assert.notEqual(discovered, unselected, "an unreferenced RUI_STORE must not reach the child");
		assert.ok(!existsSync(unselected));
		const exact = await hostInfo(rui);
		assert.equal(exact.store, discovered, "subsequent requests must name the discovered exact Store");
		assert.equal(exact.instance, rui.hostInfo?.instance);
		if (process.platform === "linux") {
			const environment = readFileSync(`/proc/${rui.pid}/environ`, "utf8").split("\0");
			assert.ok(!environment.some((entry) => entry.startsWith("RUI_STORE=")));
		}
	} finally {
		try {
			await rui?.close();
		} finally {
			if (oldHome === undefined) delete process.env.HOME; else process.env.HOME = oldHome;
			if (oldStore === undefined) delete process.env.RUI_STORE; else process.env.RUI_STORE = oldStore;
			rmSync(home, { recursive: true, force: true });
		}
	}
});

test("an explicit interface never adopts a competing Host for either Store", { skip, timeout: 15_000 }, async () => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-interface-")));
	const dir = join(root, "run");
	const first = join(root, "first");
	const holder = await connect(first, { interface: { dir }, execution: { paused: true } });
	try {
		for (const store of [first, join(root, "second")]) {
			let contender: Rui | undefined;
			try {
				await assert.rejects(async () => {
					contender = await connect(store, { interface: { dir }, execution: { paused: false } }, { lockWaitMs: 0 });
				}, (error: unknown) => error instanceof RuiStartError && error.code === (store === first ? "store_locked" : "runtime_dir_unusable"));
			} finally {
				await contender?.close();
			}
			assert.equal((await hostInfo(holder)).paused, true, "the competing Host must remain untouched");
		}
	} finally {
		await holder.close();
		rmSync(root, { recursive: true, force: true });
	}
});

for (const [name, suffix, platformSkip] of [
	["OS-byte", Buffer.of(255), process.platform === "darwin" ? "APFS refuses non-UTF-8 file names" : false],
	["non-ASCII UTF-8 byte", Buffer.from("\u00e9"), false],
] as const) test(`a caller's ${name} interface directory reaches the Host byte-exact`, { skip: skip || platformSkip }, async () => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-byte-interface-")));
	const dir = Buffer.concat([Buffer.from(`${root}/run-`), suffix]);
	mkdirSync(dir, { mode: 0o700 });
	let rui: Rui | undefined;
	try {
		rui = await connect(join(root, "store"), { interface: { dir, lifetime: "detached" } });
		assert.equal(rui.hostInfo?.store, realpathSync(join(root, "store")));
		await rui.close();
		assert.ok(existsSync(dir), "close must not remove the caller's interface directory");
	} finally {
		await rui?.close();
		rmSync(root, { recursive: true, force: true });
	}
});

test("multiline readiness paths cannot report a Store failure", { skip }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-path-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const component = `first\r\n${JSON.stringify({ rui_start_error: { code: "store_fenced" } })}\nlast`;
	const store = join(root, component);
	mkdirSync(store, { mode: 0o700 });
	const alias = join(root, "alias");
	symlinkSync(store, alias);
	const short = realpathSync(mkdtempSync("/tmp/rui-"));
	t.after(() => rmSync(short, { recursive: true, force: true }));
	const dir = join(short, component);
	for (const [selected, runtime] of [[alias, short], [join(root, "plain"), dir], [join(root, "plain"), Buffer.from(dir)]] as const) {
		const rui = await connect(selected, { interface: { dir: runtime } });
		try {
			assert.equal((await hostInfo(rui)).store, realpathSync(selected));
		} finally {
			await rui.close();
		}
	}
});

const invalidInterfaceDirs: unknown[] = [
	{ hex: "00" }, { hex: 123 }, { hex: "gg" }, { hex: "2f", extra: true },
	123, false, "relative/path", "", "absolute\0path",
];

test("invalid interface settings reach their refusing child before any alias effect", { timeout: 10_000 }, async () => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-invalid-interface-")));
	const executable = join(root, "refuse.cjs");
	const receipt = join(root, "receipt.json");
	const oldTmp = process.env.TMPDIR;
	writeFileSync(executable, `#!/usr/bin/env node
const fs = require("node:fs"), path = require("node:path");
let bytes = Buffer.alloc(0);
process.stdin.on("data", chunk => {
  bytes = Buffer.concat([bytes, chunk]);
  if (bytes.length < 4 || bytes.length < 4 + bytes.readUInt32BE()) return;
  const document = JSON.parse(bytes.subarray(4, 4 + bytes.readUInt32BE()).toString());
  bytes.fill(0);
  const runtime = fs.readdirSync(process.env.TMPDIR).find(name => /${clientRuntimeName.source}/.test(name));
  const runtimeDir = path.join(process.env.TMPDIR, runtime);
  fs.writeFileSync(${JSON.stringify(receipt)}, JSON.stringify({dir:document.interface.dir,runtimeDir,files:fs.readdirSync(runtimeDir)}));
  process.stdout.write(JSON.stringify({rui_start_error:{code:"settings_invalid",message:"interface.dir: invalid settings"}})+"\\n",()=>process.exit(1));
});
`, { mode: 0o700 });
	process.env.TMPDIR = root;
	try {
		for (const dir of invalidInterfaceDirs) {
			await assert.rejects(Rui.connect({ providers: {}, interface: { dir } } as HostSettings, { binary: executable }), (error: unknown) => {
				assert.ok(error instanceof RuiStartError, "the child settings refusal must win over Node path errors");
				assert.equal(error.code, "settings_invalid");
				assert.match(error.message, /interface\.dir/);
				return true;
			});
			const observed = JSON.parse(readFileSync(receipt, "utf8"));
			assert.deepEqual(observed.dir, dir, "the child must receive the malformed directory unchanged");
			assert.deepEqual(observed.files, [], "no alias effect may run before child readiness");
			assert.equal(existsSync(observed.runtimeDir), false, "failed connect must clean its private runtime directory");
		}
	} finally {
		if (oldTmp === undefined) delete process.env.TMPDIR; else process.env.TMPDIR = oldTmp;
		rmSync(root, { recursive: true, force: true });
	}
});

test("a real Host owns malformed interface settings refusals", { skip, timeout: 15_000 }, async () => {
	for (const dir of invalidInterfaceDirs) {
		await assert.rejects(Rui.connect({ providers: {}, interface: { dir } } as HostSettings, { binary: binary ?? "rui" }), (error: unknown) => {
			assert.ok(error instanceof RuiStartError);
			assert.equal(error.code, "settings_invalid");
			assert.match(error.message, /interface\.dir/);
			return true;
		});
	}
});

test("an alias failure after readiness kills and reaps its own child before cleanup", { timeout: 10_000 }, async () => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-alias-failure-")));
	const executable = join(root, "ready.cjs");
	const receipt = join(root, "receipt.json");
	const oldTmp = process.env.TMPDIR;
	writeFileSync(executable, `#!/usr/bin/env node
const fs = require("node:fs");
let bytes = Buffer.alloc(0);
process.stdin.on("data", chunk => {
  bytes = Buffer.concat([bytes, chunk]);
  if (bytes.length < 4 || bytes.length < 4 + bytes.readUInt32BE()) return;
  const document = JSON.parse(bytes.subarray(4, 4 + bytes.readUInt32BE()).toString());
  bytes.fill(0);
  fs.writeFileSync(require("node:path").join(document.interface.dir,"interface"), "occupied");
  fs.writeFileSync(${JSON.stringify(receipt)}, JSON.stringify({pid:process.pid,runtimeDir:document.interface.dir}));
  process.stdout.write("ready instance="+"a".repeat(32)+" store=fixture\\n");
});
`, { mode: 0o700 });
	process.env.TMPDIR = root;
	try {
		await assert.rejects(Rui.connect({ providers: {} }, { binary: executable }), (error: unknown) => (error as NodeJS.ErrnoException).code === "EEXIST");
		const observed = JSON.parse(readFileSync(receipt, "utf8"));
		assert.throws(() => process.kill(observed.pid, 0), (error: unknown) => (error as NodeJS.ErrnoException).code === "ESRCH", "the owned child must be reaped before connect rejects");
		assert.equal(existsSync(observed.runtimeDir), false);
	} finally {
		if (oldTmp === undefined) delete process.env.TMPDIR; else process.env.TMPDIR = oldTmp;
		rmSync(root, { recursive: true, force: true });
	}
});

function startupFixture(t: TestContext, program: string, onLaunch?: (child: ChildProcess) => void) {
	const dir = realpathSync(mkdtempSync(join(tmpdir(), "rui-start-")));
	const executable = join(dir, "child.cjs");
	writeFileSync(executable, `#!/usr/bin/env node\n${program}\n`, { mode: 0o700 });
	const children = observeChildren(t, onLaunch);
	t.after(() => {
		for (const child of children) if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
		rmSync(dir, { recursive: true, force: true });
	});
	return { dir, executable, children };
}

const receiptInstance = "a".repeat(32);
const receiptOnly = `process.stdin.resume(); process.stdout.write("ready instance=${receiptInstance} store=child\\n");`;

test("connect reaps a child whose socket path loops after its receipt", { timeout: 10_000 }, async (t) => {
	const { dir, executable, children } = startupFixture(t, receiptOnly);
	symlinkSync("rui.sock", join(dir, "rui.sock"));
	await assert.rejects(Rui.connect({ providers: {}, interface: { dir } }, { binary: executable }), { code: "ELOOP" });
	assert.equal(children.length, 1);
	assert.equal(children[0]?.signalCode, "SIGKILL");
});

test("connect waits for a missing socket and checks the child's instance when it appears", { timeout: 10_000 }, async (t) => {
	const { dir, executable } = startupFixture(t, receiptOnly);
	const path = join(dir, "rui.sock");
	writeFileSync(path, "");
	const seen: (string | undefined)[] = [];
	const server = createServer((request, reply) => {
		seen.push(request.url);
		reply.end(JSON.stringify({ version: WIRE_VERSION, instance: receiptInstance, store: "fixture" }));
	});
	const connections = channel("net.client.socket");
	function removeBeforeConnect(message: unknown) {
		if (!message || typeof message !== "object" || !("socket" in message) || !(message.socket instanceof Socket)) return;
		connections.unsubscribe(removeBeforeConnect);
		rmSync(path);
		message.socket.once("error", (error: NodeJS.ErrnoException) => {
			if (error.code === "ENOENT") server.listen(path);
		});
	}
	connections.subscribe(removeBeforeConnect);
	let rui: Rui | undefined;
	try {
		rui = await Rui.connect({ providers: {}, interface: { dir } }, { binary: executable });
		assert.equal(rui.hostInfo?.instance, receiptInstance);
		assert.deepEqual(seen, ["/v1/host-info"]);
	} finally {
		connections.unsubscribe(removeBeforeConnect);
		await rui?.close();
		server.close();
	}
});

for (const outcome of ["exit", "refusal", "still running"] as const) {
	test(`an incomplete settings write preserves the startup cause and erases its bytes (${outcome})`, { timeout: 10_000 }, async (t) => {
		let writeError: Error | undefined;
		const program = `
const fs = require("node:fs");
const path = require("node:path");
const refusal = JSON.stringify({ rui_start_error: { code: "settings_invalid", message: "refused" } });
const stdout = process.stdout;
process.once("SIGUSR2", () => ${outcome === "refusal" ? "stdout.write(refusal, () => process.exit(3))" : "process.exit(4)"});
require("node:net").createServer().listen(path.join(__dirname, "hold"), () => fs.closeSync(0));`;
		const { dir, executable, children } = startupFixture(t, program, (child) => {
			child.once("spawn", () => child.stdin?.once("error", (cause) => {
				writeError = cause;
				if (outcome !== "still running") child.kill("SIGUSR2");
			}));
		});
		const writes = t.mock.method(Socket.prototype, "write");
		const largerThanPipe = dir + "d".repeat(2 * 1024 * 1024);
		const failure = await failureOf(Rui.connect({ providers: {}, store: { sqlite: { dir: largerThanPipe } } }, { binary: executable }));
		const child = children[0];
		assert.ok(child?.stdin);
		assert.ok(writeError);
		const bytes = writes.mock.calls.find((call) => call.this === child.stdin)?.arguments[0];
		assert.ok(Buffer.isBuffer(bytes) && bytes.every((byte) => byte === 0));
		if (outcome === "refusal") {
			assert.ok(failure instanceof RuiStartError);
			assert.equal(failure.code, "settings_invalid");
		} else {
			assert.ok(failure instanceof RuiUnavailableError);
			assert.equal(failure.cause, writeError);
		}
		if (outcome === "still running") assert.equal(child.signalCode, "SIGKILL");
		else assert.equal(child.exitCode, outcome === "refusal" ? 3 : 4);
	});
}

test("without its child's readiness receipt connect never probes an existing socket", { timeout: 10_000 }, async () => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-existing-interface-")));
	const executable = join(root, "refuse.cjs");
	writeFileSync(executable, `#!/usr/bin/env node\nprocess.stdin.resume();\nprocess.stdout.write(JSON.stringify({rui_start_error:{code:"runtime_dir_unusable",message:"interface directory is in use"}})+"\\n",()=>process.exit(1));\n`, { mode: 0o700 });
	let probes = 0;
	const existing = createServer((_request, reply) => {
		probes++;
		reply.end(JSON.stringify({ instance: "1".repeat(32), store: "/unrelated-existing-store" }));
	});
	existing.listen(join(root, "rui.sock"));
	let adopted: Rui | undefined;
	try {
		await once(existing, "listening");
		await assert.rejects(async () => {
			adopted = await connect(newStore(), { interface: { dir: root } }, { binary: executable });
		}, (error: unknown) => error instanceof RuiStartError && error.code === "runtime_dir_unusable");
		assert.equal(probes, 0);
	} finally {
		await adopted?.close();
		existing.closeAllConnections();
		await new Promise<void>((resolve, reject) => existing.close((error) => error ? reject(error) : resolve()));
		rmSync(root, { recursive: true, force: true });
	}
});

for (const [reason, instance, version] of [
	["a foreign instance", "b".repeat(32), WIRE_VERSION],
	["a foreign wire version", receiptInstance, WIRE_VERSION === "00000000" ? "00000001" : "00000000"],
	["a missing wire version", receiptInstance, undefined],
] as const) {
	test(`connect refuses ${reason} before adoption`, { timeout: 10_000 }, async (t) => {
		const { dir, executable } = startupFixture(t, receiptOnly);
		const seen: unknown[] = [];
		const server = createServer((request, reply) => {
			seen.push([request.url, request.headers["x-rui-host-instance"], request.headers["x-rui-wire-version"]]);
			reply.end(JSON.stringify({ version, instance, store: "fixture" }));
		});
		server.listen(join(dir, "rui.sock"));
		let adopted: Rui | undefined;
		try {
			await once(server, "listening");
			await assert.rejects(async () => {
				adopted = await Rui.connect({ providers: {}, interface: { dir } }, { binary: executable });
			}, (error: unknown) => error instanceof RuiUnavailableError &&
				(instance === receiptInstance ? /wire version/ : /readiness instance/).test(error.message));
			assert.deepEqual(seen, [["/v1/host-info", receiptInstance, WIRE_VERSION]]);
		} finally {
			await adopted?.close();
			server.closeAllConnections();
			await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
		}
	});
}

test("an explicitly named OpenAI environment source reaches the child, not the document", { skip }, async () => {
	const name = "RUI_TS_OPENAI_SOURCE";
	const previous = process.env[name];
	process.env[name] = key;
	let rui: Rui | undefined;
	try {
		rui = await connect(newStore(), { providers: { openai: { key: { env: name } } } });
		assert.equal((rui.hostInfo?.capabilities.connections.find((c) => c.name === "openai")?.route ?? "unserved"), "key_file");
		if (process.platform === "linux") {
			assert.ok(readFileSync(`/proc/${rui.pid}/environ`, "utf8").split("\0").includes(`${name}=${key}`));
			assert.ok(!readFileSync(`/proc/${rui.pid}/cmdline`, "utf8").includes(key));
		}
	} finally {
		await rui?.close();
		if (previous === undefined) delete process.env[name]; else process.env[name] = previous;
	}
});

test("closing Rui rejects a parked watch and leaves its signal alone", { skip, timeout: 10_000 }, async (t) => {
	const rui = await connect(newStore());
	const controller = new AbortController();
	let read!: () => void;
	const readDone = new Promise<void>((resolve) => { read = resolve; });
	t.mock.method(rui, "exchange", async () => {
		read();
		return Buffer.from(JSON.stringify({
			delta: "full", since: null, items: [], more: false, end: "0", queued: { count: "0" }, work: { actions: { stop: false, interrupt: null, decide: null }, state: { kind: "idle" } },
		}));
	});
	const watch = rui.getSession("k7m2qx").watch({ signal: controller.signal });
	const pending = watch.next().then(() => undefined, (error: unknown) => error);
	try {
		await readDone;
		await rui.close();
		assert.equal(controller.signal.aborted, false);
		const failure = await pending;
		assert.ok(failure instanceof RuiUnavailableError, "close must reject the parked watch");
		assert.equal(failure.message, "the Rui client is closed");
	} finally {
		controller.abort();
		await pending;
		await watch.return(undefined);
		await rui.close();
	}
});

function waitForUnreferencedHostExit(t: TestContext, rui: Rui) {
	const alive = setInterval(() => {}, 100);
	return once(rui, "exit", { signal: t.signal }).finally(() => clearInterval(alive));
}

test("pause holds queued work from the start of a replacement Host", { skip }, async t => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-pause-")));
	const rui = await connect(join(root, "store"), {
		providers: { openai: { endpoint: "https://127.0.0.1:1/v1/responses", key } },
	});
	t.after(async () => {
		await rui.close();
		rmSync(root, { recursive: true, force: true });
	});
	await rui.pause();
	const session = await rui.sessions.create({ workspace: root, connection: "openai", model: "model-a" }, { idempotencyKey: "create" });
	await session.send("queued", { idempotencyKey: "send" });
	const exited = waitForUnreferencedHostExit(t, rui);
	process.kill(rui.pid!, "SIGKILL");
	await exited;
	const status = await session.status();
	assert.equal(rui.hostInfo?.paused, true);
	assert.equal(status.pendingMessages, "1");
	assert.equal(status.turn, null);
	await rui.resume();
	assert.equal((await hostInfo(rui)).paused, false);
});

test("resume overrides a paused launch setting on automatic restart", { skip }, async t => {
	const rui = await connect(newStore(), { execution: { paused: true } });
	t.after(() => rui.close());
	assert.equal(rui.hostInfo?.paused, true);
	await rui.resume();
	assert.equal((await hostInfo(rui)).paused, false);
	const exited = waitForUnreferencedHostExit(t, rui);
	process.kill(rui.pid!, "SIGKILL");
	await exited;
	await rui.sessions.list();
	assert.equal(rui.hostInfo?.paused, false);
});

test("a pause without a reply takes effect before the replacement is ready", { skip }, async t => {
	const rui = await connect(newStore());
	t.after(() => rui.close());
	const first = rui.pid!;
	const requests = channel("http.client.request.start");
	function dropReply(message: unknown) {
		if (message && typeof message === "object" && "request" in message && message.request instanceof ClientRequest) {
			requests.unsubscribe(dropReply);
			message.request.once("response", response => {
				response.destroy(new Error("lost pause reply"));
				process.kill(first, "SIGKILL");
			});
		}
	}
	requests.subscribe(dropReply);
	t.after(() => { requests.unsubscribe(dropReply); });
	await rui.pause();
	assert.notEqual(rui.pid, first);
	assert.equal(rui.hostInfo?.paused, true);
});

test("the last request during restart determines how the new Host opens", { skip }, async t => {
	const rui = await connect(newStore());
	t.after(() => rui.close());
	const exited = waitForUnreferencedHostExit(t, rui);
	const resuming = rui.resume();
	process.kill(rui.pid!, "SIGKILL");
	await exited;
	await Promise.all([resuming, rui.pause()]);
	assert.equal(rui.hostInfo?.paused, true);
	assert.equal((await hostInfo(rui)).paused, true);
});

test("resume after a replacement spawns reaches that Host and the next one", { skip }, async t => {
	const rui = await connect(newStore(), { execution: { paused: true } });
	t.after(() => rui.close());
	const spawned = new Promise<void>(resolve => {
		observeChildren(t, child => child.once("spawn", resolve));
	});
	process.kill(rui.pid!, "SIGKILL");
	await Promise.all([rui.sessions.list(), spawned.then(() => rui.resume())]);
	assert.equal((await hostInfo(rui)).paused, false);
	const exited = waitForUnreferencedHostExit(t, rui);
	process.kill(rui.pid!, "SIGKILL");
	await exited;
	await rui.sessions.list();
	assert.equal(rui.hostInfo?.paused, false);
});

function observeChildren(t: TestContext, onLaunch?: (child: ChildProcess) => void) {
	const children: ChildProcess[] = [];
	const launches = channel("child_process");
	function record(message: unknown) {
		if (message && typeof message === "object" && "process" in message && message.process instanceof ChildProcess) {
			children.push(message.process);
			onLaunch?.(message.process);
		}
	}
	launches.subscribe(record);
	t.after(() => { launches.unsubscribe(record); });
	return children;
}

function observeRestart(t: TestContext, rui: Rui) {
	const children = observeChildren(t);
	rui.once("exit", () => t.mock.timers.enable({ apis: ["setTimeout"] }));
	return () => {
		t.mock.timers.tick(1_500);
		t.mock.timers.reset();
		return children.filter((child) => child.spawnfile === binary).map((child) => child.pid);
	};
}

async function inheritedOutput(t: TestContext) {
	const directory = mkdtempSync(join(tmpdir(), "rui-output-"));
	const socket = join(directory, "out.sock");
	const output = createSocketServer();
	let writer: Socket | undefined;
	t.after(() => {
		writer?.destroy();
		output.close();
		rmSync(directory, { recursive: true, force: true });
	});
	output.listen(socket);
	await once(output, "listening");
	const connected = new Promise<Socket>((resolve) => output.once("connection", (stream) => {
		writer = stream;
		resolve(stream);
	}));
	return { hold: { kind: "hold_stdout", socket } as const, connected };
}

async function exitWithInheritedOutput(t: TestContext, when: "before readiness" | "after readiness") {
	const children = observeChildren(t);
	const { hold, connected } = await inheritedOutput(t);
	const starting = when === "before readiness";
	const { rui, receipt, close } = starting ? await openScripted([], [hold, { kind: "hold_ready" }]) : await openScripted([hold]);
	t.after(close);
	if (starting) {
		assert.ok(rui.pid);
		const first = once(rui, "exit");
		process.kill(rui.pid, "SIGKILL");
		assert.deepEqual(await first, [{ code: null, signal: "SIGKILL", restarting: true }]);
		await receipt("ready", "held", t.signal);
	}
	const writer = await connected;
	const child = children.at(-1);
	assert.ok(child?.stdout);
	assert.equal(rui.pid, starting ? undefined : child.pid);
	const observed: (ExitEvent | "stdout closed")[] = [];
	child.stdout.once("close", () => observed.push("stdout closed"));
	rui.on("exit", (exit) => observed.push(exit));
	t.mock.timers.enable({ apis: ["setTimeout"] });
	const exited = once(child, "exit");
	child.kill("SIGTERM");
	assert.deepEqual(await exited, [7, null]);
	assert.deepEqual(observed, []);
	return { rui, writer, stdout: child.stdout, observed };
}

for (const when of ["before readiness", "after readiness"] as const) {
	test(`close joins one exit after inherited stdout drains (${when})`, { timeout: 10_000 }, async (t) => {
		const { rui, writer, observed } = await exitWithInheritedOutput(t, when);
		const closing = rui.close();
		assert.equal(rui.close(), closing);
		writer.end();
		await closing;
		assert.deepEqual(observed, ["stdout closed", { code: 7, signal: null, restarting: false }]);
		assert.equal(rui.close(), closing);
	});

	test(`close keeps the inherited stdout deadline set at exit (${when})`, { timeout: 10_000 }, async (t) => {
		const { rui, writer, stdout, observed } = await exitWithInheritedOutput(t, when);
		t.mock.timers.tick(750);
		const closing = rui.close();
		await turn();
		t.mock.timers.tick(249);
		await turn();
		assert.deepEqual(observed, []);
		t.mock.timers.tick(1);
		await turn();
		assert.deepEqual(observed, [{ code: 7, signal: null, restarting: false }]);
		await closing;
		assert.equal(stdout.closed, false);
		const drained = once(stdout, "close");
		writer.end();
		await drained;
		assert.deepEqual(observed, [{ code: 7, signal: null, restarting: false }, "stdout closed"]);
	});

	test(`a final Store fence on inherited stdout reaches exit listeners during close (${when})`, { timeout: 10_000 }, async (t) => {
		const { rui, writer, observed } = await exitWithInheritedOutput(t, when);
		const atExit = new Promise<unknown>((resolve) => rui.once("exit", () => resolve(failureOf(info(rui)))));
		const closing = rui.close();
		writer.end(fenceLine.trimEnd());
		await closing;
		assert.deepEqual(observed, ["stdout closed", { code: 7, signal: null, restarting: false }]);
		const failure = await atExit;
		assert.ok(failure instanceof RuiStoreFailedError);
		assert.ok(failure.cause instanceof RuiStartError);
		assert.equal(failure.cause.code, "store_fenced");
		assert.equal(await failureOf(info(rui)), failure);
	});
}

test("a replacement's first Store fence on inherited stdout settles pending calls before close", { timeout: 10_000 }, async (t) => {
	const { rui, writer, stdout } = await exitWithInheritedOutput(t, "before readiness");
	const pending = failureOf(info(rui));
	const received = once(stdout, "data");
	writer.write(JSON.stringify({ rui_start_error: { code: "store_fenced", message: "first fence" } }) + "\n");
	await received;
	const closing = rui.close();
	writer.end(fenceLine);
	await closing;
	const failure = await pending;
	assert.ok(failure instanceof RuiStoreFailedError);
	assert.ok(failure.cause instanceof RuiStartError);
	assert.equal(failure.cause.code, "store_fenced");
	assert.equal(failure.cause.message, "first fence");
	assert.equal(await failureOf(info(rui)), failure);
});

for (const [code, restarting] of [["store_locked", true], ["settings_invalid", false]] as const) {
	test(`an exit listener can close without replacing a ${code} startup failure`, { timeout: 10_000 }, async (t) => {
		const { rui, writer, observed } = await exitWithInheritedOutput(t, "before readiness");
		const launches = observeChildren(t);
		const pending = failureOf(info(rui));
		const closed = new Promise<void>((resolve) => rui.once("exit", () => resolve(rui.close())));
		writer.end(JSON.stringify({ rui_start_error: { code, message: "startup refused" } }));
		await closed;
		t.mock.timers.tick(30_000);
		assert.equal(launches.length, 0);
		assert.deepEqual(observed, ["stdout closed", { code: 7, signal: null, restarting }]);
		const failure = await pending;
		assert.ok(failure instanceof RuiUnavailableError);
		assert.ok(failure.cause instanceof RuiStartError);
		assert.equal(failure.cause.code, code);
	});
}

for (const source of ["process", "stdin"]) {
	test(`a replacement ${source} error preserves the cause and still reports the child's exit`, { timeout: 10_000 }, async (t) => {
		const children = observeChildren(t);
		const { rui, receipt, close } = await openScripted([], [{ kind: "hold_ready" }]);
		t.after(close);
		assert.ok(rui.pid);
		const first = once(rui, "exit");
		process.kill(rui.pid, "SIGKILL");
		await first;
		const pending = failureOf(info(rui));
		await receipt("ready", "held", t.signal);
		const replacement = children[1];
		assert.ok(replacement?.pid);
		t.after(() => { if (replacement.exitCode === null && replacement.signalCode === null) replacement.kill("SIGKILL"); });
		const exits: ExitEvent[] = [];
		rui.on("exit", (event) => exits.push(event));
		const cause = new Error("child process operation failed");
		const emitter = source === "process" ? replacement : replacement.stdin;
		assert.ok(emitter);
		emitter.emit("error", cause);
		const failure = await pending;
		assert.ok(failure instanceof RuiUnavailableError);
		assert.ok(failure.cause instanceof RuiUnavailableError);
		assert.equal(failure.cause.cause, cause);
		assert.equal(replacement.signalCode, "SIGKILL");
		assert.deepEqual(exits, [{ code: null, signal: "SIGKILL", restarting: true }]);
		const closing = rui.close();
		assert.equal(rui.close(), closing);
		await closing;
		assert.equal(exits.length, 1);
	});
}

async function droppedReplacementProbe(t: TestContext) {
	const children = observeChildren(t);
	const { rui, close } = await openScripted([], [{ kind: "drop_probe" }], [{ kind: "echo" }]);
	t.after(close);
	t.mock.timers.enable({ apis: ["setTimeout"] });
	const first = once(rui, "exit");
	assert.ok(rui.pid);
	process.kill(rui.pid, "SIGKILL");
	await first;
	const requests = channel("http.client.request.start");
	const dropped = new Promise<Error>((resolve) => {
		function observe(message: unknown) {
			if (message && typeof message === "object" && "request" in message && message.request instanceof ClientRequest) {
				requests.unsubscribe(observe);
				message.request.once("error", resolve);
			}
		}
		requests.subscribe(observe);
		t.after(() => { requests.unsubscribe(observe); });
	});
	const waiting = failureOf(info(rui));
	const exited = once(rui, "exit");
	t.mock.timers.tick(500);
	const cause = await dropped;
	await turn();
	const replacement = children[1];
	assert.ok(replacement?.pid);
	assert.equal(rui.pid, undefined);
	return { rui, children, replacement, waiting, exited, cause };
}

test("a replacement that drops its probe can still report a final Store fence", { timeout: 10_000 }, async (t) => {
	const { rui, replacement, waiting, exited } = await droppedReplacementProbe(t);
	t.mock.timers.tick(14_999);
	await turn();
	replacement.kill("SIGUSR2");
	const failure = await waiting;
	assert.ok(failure instanceof RuiStoreFailedError);
	assert.ok(failure.cause instanceof RuiStartError);
	assert.equal(failure.cause.code, "store_fenced");
	assert.deepEqual(await exited, [{ code: 1, signal: null, restarting: false }]);
	assert.equal(await failureOf(info(rui)), failure);
});

test("a replacement that crashes during its probe fails waiting calls and the next Host serves later calls", { timeout: 10_000 }, async (t) => {
	const { rui, children, replacement, waiting, exited, cause } = await droppedReplacementProbe(t);
	replacement.kill("SIGTERM");
	assert.deepEqual(await exited, [{ code: 9, signal: null, restarting: true }]);
	const failure = await waiting;
	assert.ok(failure instanceof RuiUnavailableError);
	assert.ok(failure.cause instanceof RuiUnavailableError);
	assert.equal(failure.cause.cause, cause);
	const later = info(rui);
	t.mock.timers.tick(1_000);
	assert.equal(JSON.parse((await later).toString()).sentInstance, rui.hostInfo?.instance);
	assert.equal(children.length, 3);
	assert.ok(rui.pid);
	assert.equal(rui.pid, children[2]?.pid);
});

test("a replacement still alive after a dropped probe is reaped at the shutdown deadline", { timeout: 10_000 }, async (t) => {
	const { rui, replacement, waiting, exited, cause } = await droppedReplacementProbe(t);
	t.mock.timers.tick(14_999);
	await turn();
	assert.equal(replacement.killed, false);
	t.mock.timers.tick(1);
	const failure = await waiting;
	assert.ok(failure instanceof RuiUnavailableError);
	assert.equal(failure.cause, cause);
	assert.equal(replacement.signalCode, "SIGKILL");
	assert.deepEqual(await exited, [{ code: null, signal: "SIGKILL", restarting: false }]);
	const later = await failureOf(info(rui));
	assert.ok(later instanceof RuiUnavailableError);
	assert.equal(later.cause, cause);
});

function observeSocketAttempts(t: TestContext) {
	const connections = channel("net.client.socket");
	const probe = t.mock.fn();
	connections.subscribe(probe);
	t.after(() => { connections.unsubscribe(probe); });
	return probe;
}

async function holdReplacementWrite(t: TestContext) {
	const children = observeChildren(t);
	const { rui, receipt, close } = await openScripted([], [{ kind: "hold_ready" }]);
	t.after(close);
	const write = Socket.prototype.write;
	let pending: { bytes: Buffer; complete: (error: Error) => void } | undefined;
	t.mock.method(Socket.prototype, "write", function withholdCallback(this: Socket, ...args: Parameters<Socket["write"]>) {
		if (this !== children[1]?.stdin || !Buffer.isBuffer(args[0])) return write.apply(this, args);
		const complete = args.at(-1);
		assert.ok(typeof complete === "function");
		pending = { bytes: args[0], complete };
		return write.call(this, pending.bytes);
	});
	assert.ok(rui.pid);
	process.kill(rui.pid, "SIGKILL");
	await receipt("ready", "held", t.signal);
	const replacement = children[1];
	assert.ok(replacement?.stdout);
	assert.ok(pending);
	assert.ok(pending.bytes.some((byte) => byte !== 0));
	return { rui, replacement, stdout: replacement.stdout, ...pending };
}

test("a replacement receipt cannot outrun a failed settings callback", { timeout: 10_000 }, async (t) => {
	const { rui, replacement, stdout, bytes, complete } = await holdReplacementWrite(t);
	const probe = observeSocketAttempts(t);
	const waiting = failureOf(info(rui));
	const announced = once(stdout, "data");
	replacement.kill("SIGUSR1");
	await announced;
	await turn();
	const cause = new Error("settings write failed");
	complete(cause);
	const failure = await waiting;
	assert.ok(failure instanceof RuiUnavailableError);
	assert.ok(failure.cause instanceof RuiUnavailableError);
	assert.equal(failure.cause.cause, cause);
	assert.equal(probe.mock.callCount(), 0, "a receipt alone must not start a probe");
	assert.equal(replacement.signalCode, "SIGKILL");
	assert.ok(bytes.every((byte) => byte === 0));
});

test("closing at replacement exit erases a pending settings write before notification", { timeout: 10_000 }, async (t) => {
	const { rui, replacement, stdout, bytes } = await holdReplacementWrite(t);
	const drained = once(stdout, "close");
	stdout.destroy();
	await drained;
	const notifications: boolean[] = [];
	rui.on("exit", () => notifications.push(bytes.every((byte) => byte === 0)));
	const closing = new Promise<void>((resolve) => replacement.once("exit", () => resolve(rui.close())));
	replacement.kill("SIGTERM");
	await closing;
	assert.deepEqual(notifications, [true]);
});

test("close from a launch observer joins the replacement even before spawn returns", { timeout: 10_000 }, async (t) => {
	const { rui, close } = await openScripted([], []);
	t.after(close);
	const exits: ExitEvent[] = [];
	rui.on("exit", (exit) => exits.push(exit));
	const probe = observeSocketAttempts(t);
	const closed = new Promise<void>((resolve) => {
		observeChildren(t, (child) => {
			t.after(() => { if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL"); });
			resolve(rui.close());
		});
	});
	assert.ok(rui.pid);
	process.kill(rui.pid, "SIGKILL");
	await closed;
	assert.equal(probe.mock.callCount(), 0, "a closing client must not probe the replacement socket");
	assert.deepEqual(exits, [
		{ code: null, signal: "SIGKILL", restarting: true },
		{ code: 0, signal: null, restarting: false },
	]);
});

test("a Store fence during restart still reports the replacement's exit", { timeout: 10_000 }, async (t) => {
	const children = observeChildren(t);
	const { hold, connected } = await inheritedOutput(t);
	const { rui, receipt, close } = await openScripted([hold], [{ kind: "hold_ready" }, { kind: "hold_shutdown" }]);
	t.after(close);
	const writer = await connected;
	const exits: ExitEvent[] = [];
	rui.on("exit", (exit) => exits.push(exit));
	assert.ok(rui.pid);
	process.kill(rui.pid, "SIGTERM");
	await receipt("ready", "held", t.signal);
	assert.deepEqual(exits, [{ code: 7, signal: null, restarting: true }]);
	const waiting = assert.rejects(info(rui), RuiStoreFailedError);
	writer.end(fenceLine);
	await waiting;
	const replacement = children[1];
	assert.ok(replacement);
	replacement.kill("SIGUSR1");
	await receipt("stdin", "closed", t.signal);
	assert.equal(rui.pid, undefined);
	assert.equal(rui.hostInfo, undefined);
	const retired = once(rui, "exit", { signal: t.signal });
	replacement.kill("SIGKILL");
	await retired;
	await rui.close();
	assert.deepEqual(exits, [
		{ code: 7, signal: null, restarting: true },
		{ code: null, signal: "SIGKILL", restarting: false },
	]);
});

test("close waits for the exit signal when stdin closure does not stop the Host", { timeout: 10_000 }, async (t) => {
	const { rui, receipt, close } = await openScripted([{ kind: "hold_shutdown" }]);
	t.after(close);
	const exits: ExitEvent[] = [];
	rui.on("exit", (exit) => exits.push(exit));
	t.mock.timers.enable({ apis: ["setTimeout"] });
	const closing = rui.close();
	try {
		await receipt("stdin", "closed", t.signal);
		assert.deepEqual(exits, []);
	} finally {
		t.mock.timers.runAll();
	}
	await closing;
	assert.deepEqual(exits, [{ code: null, signal: "SIGKILL", restarting: false }]);
});

test("a crashed Host restarts and the call in flight is sent again", { skip }, async (t) => {
	const rui = await connect(newStore());
	const advanceRestart = observeRestart(t, rui);
	try {
		const first = rui.hostInfo!.instance;
		const exited = once(rui, "exit");
		process.kill(rui.pid!, "SIGKILL");
		const retried = hostInfo(rui);
		assert.deepEqual((await exited)[0], { code: null, signal: "SIGKILL", restarting: true });
		const replacements = advanceRestart();
		assert.equal(replacements.length, 1);
		const info = await retried;
		assert.deepEqual(replacements, [rui.pid]);
		assert.notEqual(info.instance, first);
		assert.equal(rui.hostInfo!.instance, info.instance);
	} finally {
		await rui.close();
	}
});

test("an exit listener that closes the client stops the restart", { skip }, async (t) => {
	const { rui, root } = await connectInPrivateTemp(t);
	const alive = setInterval(() => {}, 100);
	t.after(() => clearInterval(alive));
	const advanceRestart = observeRestart(t, rui);
	const closed = new Promise<void>((resolve) => rui.once("exit", () => resolve(rui.close())));
	process.kill(rui.pid!, "SIGKILL");
	await closed;
	assert.deepEqual(advanceRestart(), [], "replacement Host started after close");
	assert.equal(rui.pid, undefined);
	assert.deepEqual(readdirSync(root), []);
	await assert.rejects(hostInfo(rui), RuiUnavailableError);
});

test("connect waits for the Store lock, then gives up with store_locked", { skip }, async () => {
	const store = newStore();
	const holder = await connect(store);
	try {
		const started = Date.now();
		await assert.rejects(connect(store, {}, { lockWaitMs: 1_000 }), (error: unknown) => {
			assert.ok(error instanceof RuiStartError);
			assert.equal(error.code, "store_locked");
			return true;
		});
		assert.ok(Date.now() - started >= 1_000);
		const waiting = connect(store, {}, { lockWaitMs: 30_000 });
		await holder.close();
		const second = await waiting;
		await second.close();
	} finally {
		await holder.close();
	}
});

test("a refused settings document is a RuiStartError", { skip }, async () => {
	const refused = connect(newStore(), { providers: { openai: { endpoint: "http://plain.example", key } } });
	await assert.rejects(refused, (error: unknown) => {
		assert.ok(error instanceof RuiStartError);
		assert.equal(error.code, "settings_invalid");
		assert.match(error.message, /providers\.openai\.endpoint/);
		return true;
	});
});

test("invalid provider CA paths are refused with the settings document", { skip }, async () => {
	for (const caFile of ["/tmp/ca.pem\0ignored"]) {
		await assert.rejects(connect(newStore(), {
			providers: { openai: { endpoint: "https://example.com/v1", key } }, network: { caFile },
		}), (error: unknown) => {
			assert.ok(error instanceof RuiStartError);
			assert.equal(error.code, "settings_invalid");
			assert.match(error.message, /network\.caFile/);
			return true;
		});
	}
});

test("an invalid MCP server is a RuiStartError", { skip }, async () => {
	const token = "mcp-secret-test";
	const tools = { mcp: { drift: { url: "ftp://example.com/mcp", bearerToken: token, callTimeoutMs: 1000 } } };
	await assert.rejects(connect(newStore(), { tools }), (error: unknown) => {
		assert.ok(error instanceof RuiStartError);
		assert.equal(error.code, "settings_invalid");
		assert.match(error.message, /tools\.mcp/);
		assert.ok(!error.message.includes(token));
		return true;
	});
});

test("TS-12 a Host started behind the application's https:// proxy refuses with proxy_unusable", { skip }, async () => {
	const saved = process.env.https_proxy;
	process.env.https_proxy = "https://proxy.example:1";
	try {
		await assert.rejects(connect(newStore()), (error: unknown) => {
			assert.ok(error instanceof RuiStartError);
			assert.equal(error.code, "proxy_unusable");
			assert.match(error.message, /https_proxy\/HTTPS_PROXY names a scheme other than http:\/\//);
			return true;
		});
	} finally {
		if (saved === undefined) delete process.env.https_proxy; else process.env.https_proxy = saved;
	}
});

test("a missing executable is RuiUnavailableError", async () => {
	await assert.rejects(connect(newStore(), {}, { binary: "/nonexistent/rui" }), RuiUnavailableError);
});

function mysqlHost(refusals: (RuiStartError["code"] | null)[] = []) {
	const directory = mkdtempSync(join(tmpdir(), "rui-ts-mysql-"));
	const executable = join(directory, "host.cjs");
	writeFileSync(executable, String.raw`#!/usr/bin/env node
const net = require("node:net");
const fs = require("node:fs");
const counter = ${JSON.stringify(join(directory, "attempts"))};
const attempt = fs.existsSync(counter) ? Number(fs.readFileSync(counter, "utf8")) : 0;
fs.writeFileSync(counter, String(attempt + 1));
const refusal = ${JSON.stringify(refusals)}[attempt];
let bytes = Buffer.alloc(0), server;
const id = "0123456789abcdef0123456789abcdef";
process.stdin.on("data", chunk => {
  bytes = Buffer.concat([bytes, chunk]);
  if (server || bytes.length < 4 || bytes.length < 4 + bytes.readUInt32BE()) return;
  const frame = JSON.parse(bytes.subarray(4, 4 + bytes.readUInt32BE()).toString());
  bytes.fill(0);
  if (!frame.store.mysql.url.value.startsWith("mysql://") || Object.values(process.env).includes(frame.store.mysql.url.value) || process.argv.includes(frame.store.mysql.url.value)) process.exit(2);
  if (process.argv.slice(2).join(" ") !== "host serve --settings -") process.exit(4);
  if (refusal) {
    process.stdout.write(JSON.stringify({rui_start_error:{code:refusal,message:"could not connect to the MySQL server"}}) + "\n", () => process.exit(1));
    return;
  }
  fs.rmSync(require("node:path").join(frame.interface.dir, "rui.sock"), {force:true});
  server = net.createServer(socket => {
    let input = "";
    socket.on("data", chunk => {
      input += chunk.toString();
      const end = input.indexOf("\r\n\r\n");
      if (end < 0) return;
      const length = Number(/content-length: (\d+)/i.exec(input.slice(0, end))[1]);
      if (Buffer.byteLength(input.slice(end + 4)) < length) return;
      const request = JSON.parse(input.slice(end + 4));
      if (request.store !== "" && request.store !== id) process.exit(3);
      const body = JSON.stringify({version:${JSON.stringify(WIRE_VERSION)},type:"host_info",store:id,instance:String(attempt).padStart(32, "0"),active_capacity:"2",intake_capacity:"100",descriptor_limit:"1024",started_at:"1792918800",custody_occupied:"0",paused:false,innodb_doublewrite:"OFF",capabilities:{bash:true,providers:{codex:"unserved",openai:"key_file"}}});
      socket.end("HTTP/1.1 200 OK\r\nContent-Length: " + Buffer.byteLength(body) + "\r\n\r\n" + body);
    });
  }).listen(require("node:path").join(frame.interface.dir, "rui.sock"), () => {
    process.stdout.write("ready instance=" + String(attempt).padStart(32, "0") + " store=" + id + "\n");
  });
});
process.stdin.on("end", () => server ? server.close(() => process.exit(0)) : process.exit(0));
`, { mode: 0o700 });
	return {
		executable,
		attempts: () => Number(readFileSync(join(directory, "attempts"), "utf8")),
		close: () => rmSync(directory, { recursive: true, force: true }),
	};
}

test("MySQL readiness discovers an opaque id without sending the URL on requests", async () => {
	const fixture = mysqlHost();
	let rui: Rui | undefined;
	try {
		rui = await connect("mysql://user:private@localhost/db", {}, { binary: fixture.executable });
		const id = "0123456789abcdef0123456789abcdef";
		assert.equal(rui.hostInfo?.store, id);
		const doublewrite: string | undefined = rui.hostInfo?.innodb_doublewrite;
		assert.equal(doublewrite, "OFF");
		await rui.exchange("/v1/host-info", store => {
			assert.equal(store, id);
			return JSON.stringify({ version: WIRE_VERSION, kind: "host_info", store });
		});
	} finally {
		await rui?.close();
		fixture.close();
	}
});

test("automatic restart retries an unreachable MySQL server and recovers", { timeout: 10_000 }, async () => {
	const alive = setInterval(() => {}, 100);
	const fixture = mysqlHost([null, "mysql_unreachable", null]);
	let rui: Rui | undefined;
	try {
		rui = await connect("mysql://user:private@localhost/db", {}, { binary: fixture.executable });
		const client = rui;
		const first = client.hostInfo!.instance;
		const info = () => client.exchange("/v1/host-info", store => JSON.stringify({ version: WIRE_VERSION, kind: "host_info", store }));
		const exited = once(client, "exit");
		process.kill(client.pid!, "SIGKILL");
		await exited;
		const refused = once(client, "exit");
		await assert.rejects(info(), (error: unknown) => {
			assert.ok(error instanceof RuiUnavailableError);
			assert.ok(error.cause instanceof RuiStartError);
			assert.equal(error.cause.code, "mysql_unreachable");
			return true;
		});
		assert.deepEqual((await refused)[0], { code: 1, signal: null, restarting: true });
		const recovered = JSON.parse((await info()).toString("utf8"));
		assert.notEqual(recovered.instance, first);
		assert.equal(fixture.attempts(), 3);
	} finally {
		clearInterval(alive);
		await rui?.close();
		fixture.close();
	}
});

test("initial connect rejects mysql_unreachable without retrying", { timeout: 10_000 }, async () => {
	const fixture = mysqlHost(["mysql_unreachable", null]);
	let rui: Rui | undefined;
	try {
		await assert.rejects(async () => {
			rui = await connect("mysql://user:private@localhost/db", {}, { binary: fixture.executable });
		}, (error: unknown) => {
			assert.ok(error instanceof RuiStartError);
			assert.equal(error.code, "mysql_unreachable");
			return true;
		});
		assert.equal(fixture.attempts(), 1);
	} finally {
		await rui?.close();
		fixture.close();
	}
});


test("restart-owned document bytes are erased on close and fatal restart", { timeout: 10_000 }, async (t) => {
	const buffers: Buffer[] = [];
	const allocate = Buffer.alloc;
	t.mock.method(Buffer, "alloc", (...args: Parameters<typeof Buffer.alloc>) => {
		const bytes = allocate(...args);
		buffers.push(bytes);
		return bytes;
	});
	for (const fatal of [false, true]) {
		const fixture = mysqlHost(fatal ? [null, "mysql_login"] : []);
		const alive = setInterval(() => {}, 100);
		let rui: Rui | undefined;
		try {
			rui = await connect("mysql://user:private-document-marker@localhost/db", {}, { binary: fixture.executable });
			const retained = buffers.filter((bytes) => bytes.includes("private-document-marker"));
			assert.equal(retained.length, 1, "only one mutable restart document should retain literal secrets");
			if (fatal) {
				const exited = once(rui, "exit");
				process.kill(rui.pid!, "SIGKILL");
				await exited;
				await assert.rejects(hostInfo(rui), (error: unknown) => error instanceof RuiUnavailableError && error.cause instanceof RuiStartError && error.cause.code === "mysql_login");
			} else await rui.close();
			assert.ok(retained.every((bytes) => bytes.every((byte) => byte === 0)), "terminal transition must erase the retained document");
		} finally {
			clearInterval(alive);
			await rui?.close();
			fixture.close();
		}
	}
});

test("collection search finds a queued Message in each Session and opens its exact text", { skip, timeout: 30_000 }, async t => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-search-")));
	const rui = await connect(join(root, "store"), {
		providers: { openai: { endpoint: "https://127.0.0.1:1/v1/responses", key: "local-fixture" } },
		execution: { paused: true },
	});
	try {
		const texts = new Map<string, string>();
		for (const label of ["clipboard", "parser"]) {
			const session = await rui.sessions.create({ workspace: root, model: "model-a", connection: "openai", label }, { idempotencyKey: `create:${label}` });
			const text = `Review the ${label} regression`;
			await session.send(text, { idempotencyKey: `send:${label}` });
			texts.set(session.id, text);
		}
		const request = { query: "regression", kinds: ["user"], limit: 1 } as const;
		let page = await rui.sessions.search(request, { signal: t.signal });
		while (page.status === "building" || (page.status === "ready" && page.catchingUp)) {
			page = await rui.sessions.search(request, { signal: t.signal });
		}
		for (;;) {
			assert.equal(page.status, "ready");
			for (const hit of page.hits) {
				assert.equal(hit.kind, "user");
				assert.equal(hit.witnesses[0]?.part, null);
				assert.equal(await rui.getSession(hit.sessionId).readContent(hit), texts.get(hit.sessionId));
				assert.ok(texts.delete(hit.sessionId));
			}
			if (page.next === null) break;
			page = await rui.sessions.search({ cursor: page.next }, { signal: t.signal });
		}
		assert.equal(texts.size, 0);
	} finally {
		await rui.close();
		rmSync(root, { recursive: true, force: true });
	}
});
