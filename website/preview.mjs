import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
const { version } = JSON.parse(readFileSync("dist/release.json"));
const exec = "node_modules/.bin/wrangler";
const env = {
  PATH: process.env.PATH,
  HOME: process.env.HOME,
  WRANGLER_SEND_METRICS: "false",
};
const put = spawnSync(
  exec,
  [
    "r2",
    "object",
    "put",
    `rui-trial-images/${version}/debian.erofs`,
    "--file",
    `disk/${version}/debian.erofs`,
    "--local",
  ],
  { env, stdio: "inherit" },
);
if (put.status !== 0) process.exit(1);
const { unstable_dev } = await import("wrangler");
const vars = {
  LOCAL_TRIAL: "1",
  HOMEPAGE: "on",
  TRIAL_SECRET: process.env.TRIAL_SECRET || randomBytes(32).toString("hex"),
};
for (const key of ["MUSE_API_KEY", "RELAY_SECRET", "RELAY_URL"])
  if (process.env[key]) vars[key] = process.env[key];
const worker = await unstable_dev("worker.mjs", {
  config: "wrangler.toml",
  ip: "127.0.0.1",
  port: 18779,
  local: true,
  persist: true,
  vars,
  logLevel: "error",
  experimental: { disableExperimentalWarning: true, watch: false },
});
console.log("Preview http://127.0.0.1:18779/");
for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => worker.stop());
