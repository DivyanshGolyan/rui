import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");

export const PLATFORMS = {
	"linux-x86_64": { name: "ruicode-linux-x64", os: "linux", cpu: "x64" },
	"linux-arm64": { name: "ruicode-linux-arm64", os: "linux", cpu: "arm64" },
	"darwin-arm64": { name: "ruicode-darwin-arm64", os: "darwin", cpu: "arm64" },
};

const REPOSITORY = { type: "git", url: "git+https://github.com/DivyanshGolyan/rui.git" };
const HOMEPAGE = "https://github.com/DivyanshGolyan/rui";

function writeJson(path, value) {
	writeFileSync(path, `${JSON.stringify(value, null, "\t")}\n`);
}

export function assetName(filename) {
	if (!filename.startsWith("ruicode")) throw new Error(`unexpected npm pack output ${filename}`);
	return `rui${filename.slice("ruicode".length)}`;
}

function pack(directory, outdir) {
	const [{ filename }] = JSON.parse(execFileSync("npm", ["pack", "--json", "--pack-destination", outdir], { cwd: directory, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] }));
	renameSync(join(outdir, filename), join(outdir, assetName(filename)));
}

export function platformPackage(directory, version, platform, executable) {
	const target = PLATFORMS[platform];
	if (target === undefined) throw new Error(`unknown platform ${platform}`);
	mkdirSync(join(directory, "bin"), { recursive: true });
	const notices = "THIRD_PARTY_NOTICES.md";
	copyFileSync(join(dirname(executable), "..", notices), join(directory, notices));
	copyFileSync(executable, join(directory, "bin", "rui"));
	chmodSync(join(directory, "bin", "rui"), 0o755);
	writeJson(join(directory, "package.json"), {
		name: target.name,
		version,
		description: `The rui executable for ${target.os} on ${target.cpu}.`,
		os: [target.os],
		cpu: [target.cpu],
		...(target.os === "linux" ? { libc: ["glibc"] } : {}),
		files: ["bin", notices],
		repository: REPOSITORY,
		homepage: HOMEPAGE,
	});
}

export function mainPackage(directory, version) {
	const source = JSON.parse(readFileSync(join(root, "package.json"), "utf8"));
	execFileSync("npx", ["tsc", "-p", "tsconfig.build.json", "--outDir", join(directory, "dist")], { cwd: root, stdio: "inherit" });
	copyFileSync(join(root, "README.md"), join(directory, "README.md"));
	const contract = readFileSync(join(root, "..", "..", "openapi.json"));
	writeJson(join(directory, "dist", "wire-version.json"), { wire_version: createHash("sha256").update(contract).digest("hex").slice(0, 8) });
	writeJson(join(directory, "package.json"), {
		name: source.name,
		version,
		description: source.description,
		type: "module",
		engines: source.engines,
		os: [...new Set(Object.values(PLATFORMS).map(({ os }) => os))],
		exports: {
			".": { types: "./dist/index.d.ts", default: "./dist/index.js" },
			"./pi-durable": { types: "./dist/pi-durable/index.d.ts", default: "./dist/pi-durable/index.js" },
			"./testing": { types: "./dist/testing.d.ts", default: "./dist/testing.js" },
		},
		bin: { "ruicode-pi-durable-import": "./dist/pi-durable/cli.js" },
		files: ["dist", "README.md"],
		repository: REPOSITORY,
		homepage: HOMEPAGE,
		keywords: ["agents", "llm", "agent-runtime", "mcp"],
		optionalDependencies: Object.fromEntries(Object.values(PLATFORMS).map(({ name }) => [name, version])),
	});
}

function main(args) {
	const [version, outdir, ...executables] = args;
	if (!version || !outdir || executables.length === 0) {
		console.error("usage: node scripts/pack.mjs <version> <outdir> <platform>=<executable> ...");
		process.exit(2);
	}
	mkdirSync(resolve(outdir), { recursive: true });
	const work = mkdtempSync(join(tmpdir(), "rui-pack-"));
	try {
		mkdirSync(join(work, "ruicode"));
		mainPackage(join(work, "ruicode"), version);
		pack(join(work, "ruicode"), resolve(outdir));
		for (const entry of executables) {
			const [platform, executable] = entry.split("=");
			const directory = join(work, platform);
			mkdirSync(directory);
			platformPackage(directory, version, platform, resolve(executable));
			pack(directory, resolve(outdir));
		}
	} finally {
		rmSync(work, { recursive: true, force: true });
	}
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2));
