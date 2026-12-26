import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { createReadStream, lstatSync, readdirSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { assetName, PLATFORMS } from "./pack.mjs";

export function publicationOrder(manifests, release) {
	const byName = new Map(manifests.map((manifest) => [manifest.name, manifest]));
	if (byName.size !== manifests.length) throw new Error("two tarballs carry the same package name");
	const ordered = [];
	const placed = new Set();
	const visiting = new Set();
	const place = (manifest) => {
		if (placed.has(manifest.name)) return;
		if (visiting.has(manifest.name)) throw new Error(`dependency cycle at ${manifest.name}`);
		visiting.add(manifest.name);
		for (const [name, version] of Object.entries(manifest.dependencies).sort(([a], [b]) => a.localeCompare(b))) {
			const dependency = byName.get(name);
			if (dependency !== undefined) place(dependency);
			else if (version === release) throw new Error(`${manifest.name} needs ${name}@${version}, which has no tarball`);
		}
		visiting.delete(manifest.name);
		placed.add(manifest.name);
		ordered.push(manifest);
	};
	for (const manifest of [...manifests].sort((a, b) => a.name.localeCompare(b.name))) place(manifest);
	return ordered;
}

function manifestOf(file) {
	const json = JSON.parse(execFileSync("tar", ["-xzOf", file, "package/package.json"], { encoding: "utf8" }));
	return {
		file,
		name: json.name,
		version: json.version,
		dependencies: { ...json.dependencies, ...json.optionalDependencies },
	};
}

function published(name, version) {
	const spec = `${name}@${version}`;
	let found;
	try {
		found = execFileSync("npm", ["view", spec, "version", "--color=false"], { encoding: "utf8" }).trim();
	} catch (error) {
		const codes = error.stderr?.match(/^npm error code .*$/gm);
		if (error.status === 1 && !error.stdout?.trim() && codes?.length === 1 && codes[0] === "npm error code E404") return false;
		throw error;
	}
	if (found !== version) throw new Error(`npm view did not confirm the requested version of ${spec}`);
	return true;
}

async function verifiedPackages(directory, release, digests) {
	const root = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")).name;
	const platforms = Object.values(PLATFORMS).map(({ name }) => name);
	const names = [root, ...platforms];
	const files = readdirSync(directory).filter((name) => name.endsWith(".tgz"));
	if (files.length !== names.length || Object.keys(digests).length !== names.length) throw new Error("unexpected npm package set");
	const manifests = [];
	for (const name of names) {
		const filename = assetName(`${name}-${release}.tgz`);
		const file = resolve(directory, filename);
		if (!files.includes(filename) || !lstatSync(file).isFile()) throw new Error(`missing release file ${filename}`);
		const hash = createHash("sha256");
		for await (const chunk of createReadStream(file)) hash.update(chunk);
		if (hash.digest("hex") !== digests[filename]) throw new Error(`digest mismatch: ${filename}`);
		const manifest = manifestOf(file);
		if (manifest.name !== name || manifest.version !== release) throw new Error(`expected ${name}@${release} in ${filename}`);
		if (name === root && platforms.some((platform) => manifest.dependencies[platform] !== release)) {
			throw new Error(`${root} must depend on every platform at ${release}`);
		}
		manifests.push(manifest);
	}
	return manifests;
}

async function main(args) {
	const [directory, release, hashes] = args;
	if (!directory || !release || !hashes) throw new Error("usage: node scripts/publish.mjs <dir> <version> <digests-json>");
	const manifests = await verifiedPackages(directory, release, JSON.parse(hashes));
	for (const manifest of publicationOrder(manifests, release)) {
		if (published(manifest.name, manifest.version)) {
			console.log(`${manifest.name}@${manifest.version} is already on npm`);
			continue;
		}
		execFileSync("npm", ["publish", "--access", "public", "--provenance", manifest.file], { stdio: "inherit" });
	}
}

if (process.argv[1] === fileURLToPath(import.meta.url)) await main(process.argv.slice(2));
