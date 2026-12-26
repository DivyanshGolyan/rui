import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { assetName, PLATFORMS } from "../scripts/pack.mjs";
import { publicationOrder } from "../scripts/publish.mjs";

const client = (platforms: string[]) => ({
	file: "/x/anything-named.tgz",
	name: "ruicode",
	version: "1.2.3",
	dependencies: Object.fromEntries(platforms.map((name) => [name, "1.2.3"])),
});
const platform = (name: string, file = `/x/${name}.tgz`) => ({ file, name, version: "1.2.3", dependencies: {} });

test("platform packages publish before the client, whatever the tarballs are called", () => {
	const order = publicationOrder([client(["ruicode-b", "ruicode-a"]), platform("ruicode-b", "/x/renamed.tgz"), platform("ruicode-a")], "1.2.3");
	assert.deepEqual(order.map((m: { name: string }) => m.name), ["ruicode-a", "ruicode-b", "ruicode"]);
	assert.equal(order[1]?.file, "/x/renamed.tgz");
});

test("an added platform is published with no change to the plan", () => {
	const names = ["ruicode-a", "ruicode-b", "ruicode-new"];
	const order = publicationOrder([client(names), ...names.map((name) => platform(name))], "1.2.3");
	assert.deepEqual(order.map((m: { name: string }) => m.name), [...names, "ruicode"]);
});

test("a same-release dependency without a tarball is refused before anything publishes", () => {
	assert.throws(() => publicationOrder([client(["ruicode-a", "ruicode-missing"]), platform("ruicode-a")], "1.2.3"), /ruicode-missing@1.2.3/);
});

test("dependencies outside the release are left to npm", () => {
	const order = publicationOrder([{ ...client([]), dependencies: { leftpad: "^1.0.0" } }], "1.2.3");
	assert.deepEqual(order.map((m: { name: string }) => m.name), ["ruicode"]);
});

test("the publisher requires a definite answer from npm view", async (t) => {
	const dir = mkdtempSync(join(tmpdir(), "rui-publish-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const names = Object.values(PLATFORMS).map(({ name }) => name).sort();
	const root = client(names);
	const digests: Record<string, string> = {};
	mkdirSync(join(dir, "package"));
	for (const { name, version, dependencies } of [root, ...names.map((name) => platform(name))]) {
		writeFileSync(join(dir, "package/package.json"), JSON.stringify({ name, version, dependencies }));
		const file = assetName(`${name}-${version}.tgz`);
		execFileSync("tar", ["-czf", file, "package/package.json"], { cwd: dir });
		digests[file] = createHash("sha256").update(readFileSync(join(dir, file))).digest("hex");
	}
	for (const tool of ["tar", "gzip"]) {
		const path = execFileSync("sh", ["-c", `command -v ${tool}`], { encoding: "utf8" }).trim();
		symlinkSync(path, join(dir, tool));
	}
	writeFileSync(join(dir, "npm"), `#!/bin/sh
case "$1" in
  view)
    case "$LOOKUP" in
      present) echo "${root.version}";;
      empty) exit 0;;
      mismatch) echo 1.2.4;;
      conflicting) echo "npm error code E403" >&2; echo "npm error code E404" >&2; exit 1;;
      *) echo "npm error code $LOOKUP" >&2; exit 1;;
    esac;;
  publish) echo "published $5";;
  *) exit 2;;
esac
`, { mode: 0o700 });
	const script = join(import.meta.dirname, "../scripts/publish.mjs");
	const run = (lookup: string) => spawnSync(process.execPath, [script, dir, root.version, JSON.stringify(digests)], {
		encoding: "utf8", env: { PATH: dir, LOOKUP: lookup },
	});
	await t.test("skips exact matches", () => {
		const result = run("present");
		assert.equal(result.status, 0, result.stderr);
		assert.doesNotMatch(result.stdout, /published /);
	});
	await t.test("publishes missing versions in dependency order", () => {
		const result = run("E404");
		assert.equal(result.status, 0, result.stderr);
		assert.deepEqual(result.stdout.trim().split("\n"), [...names, root.name].map((name) =>
			`published ${join(dir, assetName(`${name}-${root.version}.tgz`))}`));
	});
	for (const lookup of ["E403", "ECONNRESET", "conflicting", "empty", "mismatch"]) {
		await t.test(`stops before publication on ${lookup}`, () => {
			const result = run(lookup);
			assert.doesNotMatch(result.stdout, /published /);
			assert.equal(result.status, 1);
			if (lookup.startsWith("E")) assert.match(result.stderr, new RegExp(lookup));
		});
	}
});
