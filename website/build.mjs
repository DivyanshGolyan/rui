import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  copyFile,
  cp,
  mkdir,
  readFile,
  writeFile,
  rename,
  mkdtemp,
  rm,
  stat,
} from "node:fs/promises";
import { join } from "node:path";

const [, , tag, input] = process.argv;
const version = tag?.replace(/^v/, "");
if (!input || !/^\d+\.\d+\.\d+$/.test(version))
  throw Error("Usage: npm run build -- <version> <prepared release directory>");
const modules = "node_modules/";
const sdk = JSON.parse(
  await readFile(modules + "unkernel/package.json"),
).version;
const image =
  "15c80aff5089bf6cbcd82964bcecafa1bea5086aa526170bcbd4974b947cdf78";
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const disk = `disk/${version}/debian.erofs`;
await mkdir(`disk/${version}`, { recursive: true });
async function imageBytes() {
  if (process.env.RUI_DEBIAN_IMAGE)
    return readFile(process.env.RUI_DEBIAN_IMAGE);
  try {
    return await readFile(disk);
  } catch (e) {
    if (e.code !== "ENOENT") throw e;
  }
  const r = await fetch(
    `https://github.com/pithings/unkernel/releases/download/v${sdk}/debian.erofs`,
  );
  if (!r.ok) throw Error(`Debian image: ${r.status}`);
  return new Uint8Array(await r.arrayBuffer());
}
const bytes = await imageBytes();
if (sha(bytes) !== image) throw Error("Unexpected Debian image");
await writeFile(disk + ".tmp", bytes);
await rename(disk + ".tmp", disk);
const out = await mkdtemp(".candidate-");
try {
  const base = `/assets/${version}/`,
    assets = join(out, base);
  await mkdir(assets, { recursive: true });
  await cp("site", out, { recursive: true });
  for (const name of [
    "index.html",
    "ui.css",
    "ui.js",
    "workspace.js",
    "trial.js",
    "mark.svg",
  ])
    await stat(join(out, name));
  await cp(modules + "unkernel/dist", join(out, "kernel"), {
    recursive: true,
    filter: (path) => !path.endsWith(".d.mts"),
  });
  for (const file of [
    "@xterm/xterm/css/xterm.css",
    "@xterm/xterm/lib/xterm.mjs",
    "@xterm/addon-fit/lib/addon-fit.mjs",
  ])
    await copyFile(modules + file, join(out, file.split("/").at(-1)));
  for (const [pkg, dest] of [
    ["geist", "sans"],
    ["jetbrains-mono", "mono"],
  ])
    await copyFile(
      `${modules}@fontsource-variable/${pkg}/files/${pkg}-latin-wght-normal.woff2`,
      join(out, dest + ".woff2"),
    );
  const notices = [];
  for (const pkg of [
    "@fontsource-variable/geist",
    "@fontsource-variable/jetbrains-mono",
    "@xterm/xterm",
    "@xterm/addon-fit",
    "unkernel",
  ])
    notices.push(pkg, await readFile(`${modules}${pkg}/LICENSE`, "utf8"));
  for (const file of ["LICENSE-MIT", "THIRD-PARTY.md"])
    notices.push(await readFile(modules + "unkernel/" + file, "utf8"));
  await writeFile(join(out, "notices.txt"), notices.join("\n\n"));
  await copyFile("../src/oauth/client.json", join(out, "client.json"));
  execFileSync(
    "zig",
    [
      "cc",
      "-target",
      "aarch64-linux-musl",
      "-Os",
      "-static",
      "-Wall",
      "-Werror",
      "bridge.c",
      "-o",
      join(assets, "bridge"),
    ],
    { stdio: "inherit" },
  );
  const sha256 = { "debian.erofs": image };
  for (const name of ["rui.tar.gz", "seed.tgz", "source.tgz", "bridge"]) {
    const dest = join(assets, name);
    if (name !== "bridge") await copyFile(join(input, name), dest);
    const data = await readFile(dest);
    if (!data.length || data.length > 25 * 1024 * 1024)
      throw Error(`Invalid static asset size: ${name}`);
    sha256[name] = sha(data);
  }
  await writeFile(
    join(out, "release.json"),
    JSON.stringify({ version, base, sha256, sdk }) + "\n",
  );
  await rm("dist", { recursive: true, force: true });
  await rename(out, "dist");
  console.log(
    `Built candidate ${version}. Keep the disk and static assets together.`,
  );
} finally {
  await rm(out, { recursive: true, force: true });
}
