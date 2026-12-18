import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { openRecorder } from "../src/profile.ts";
import { post } from "../src/transport.ts";

test("profiling sends only attempt timings, treating missing or invalid Host data as gaps", async t => {
	const dir = mkdtempSync(join(tmpdir(), "rp-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const binary = join(dir, "rui");
	writeFileSync(binary, '#!/bin/sh\n[ "$*" = "profile record" ] || exit 1\necho 1\n/bin/cat > "$0.records"\n', { mode: 0o700 });
	const socketPath = join(dir, "s");
	const ids: string[] = [];
	const windows: [bigint, bigint][] = [];
	const server = createServer((request, response) => {
		const id = request.headers["x-rui-profile"];
		if (request.url === "/off") assert.equal(id, undefined);
		else {
			assert.ok(typeof id === "string" && BigInt(id) > 0n);
			ids.push(id);
			const valid = `${id},1,3,2`;
			switch (request.url) {
				case "/oversize":
				case "/valid": response.setHeader("X-Rui-Profile", valid); break;
				case "/inconsistent": response.setHeader("X-Rui-Profile", `${id},1,2,3`); break;
				case "/wrong": response.setHeader("X-Rui-Profile", "0,1,3,2"); break;
				case "/duplicate": response.setHeader("X-Rui-Profile", [valid, valid]); break;
				case "/overflow": response.setHeader("X-Rui-Profile", `${id},1,2,18446744073709551616`); break;
				case "/invalid": response.setHeader("X-Rui-Profile", `${id},1,secret,3`); break;
				case "/lost": return response.destroy();
			}
		}
		response.end("private reply");
	});
	server.listen(socketPath);
	await once(server, "listening");
	t.after(() => { server.close(); });
	const recorder = await openRecorder(binary);
	assert.ok(recorder);
	try {
		for (const path of ["/off", "/valid", "/oversize", "/inconsistent", "/wrong", "/duplicate", "/overflow", "/invalid", "/missing", "/lost"]) {
			const before = process.hrtime.bigint();
			const attempt = path === "/off" ? undefined : recorder.begin(17n);
			if (attempt) windows.push([before, process.hrtime.bigint()]);
			const reply = post({ socketPath, path, body: "private body", limits: path === "/oversize" ? { max: 1 } : {}, attempt });
			if (path === "/lost" || path === "/oversize") await assert.rejects(reply);
			else assert.equal(String(await reply), "private reply");
		}
	} finally {
		await recorder.close();
	}
	const lines = readFileSync(`${binary}.records`, "utf8").trim().split("\n");
	assert.equal(lines.length, 9);
	assert.equal(new Set(ids).size, 9);
	for (const [index, line] of lines.entries()) {
		const [before, after] = windows[index]!;
		const started = BigInt(line.split(",")[1]!);
		assert.ok(before <= started && started <= after);
		assert.match(line, new RegExp(`^${ids[index]},[1-9][0-9]*,[0-9]+,17${index < 2 ? ",1,3,2" : ""}$`));
	}
});

test("a failed final profile flush warns once without rejecting client close", async t => {
	const dir = mkdtempSync(join(tmpdir(), "rp-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const binary = join(dir, "rui");
	writeFileSync(binary, '#!/bin/sh\necho 1\n/bin/cat >/dev/null\nexit 1\n', { mode: 0o700 });
	const warnings = t.mock.method(process, "emitWarning", () => {});
	const recorder = await openRecorder(binary);
	assert.ok(recorder);
	recorder.begin(0n)?.finish();
	await recorder.close();
	assert.equal(warnings.mock.callCount(), 1);
	assert.match(String(warnings.mock.calls[0]?.arguments[0]), /rui profile status/);
});
