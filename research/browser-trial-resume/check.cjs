const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const backend = process.argv[2] || "opfs",
  base = `http://127.0.0.1:18496/?disk=${backend}`;
async function visit(b, color, update = false) {
  const p = await b.newPage();
  p.on("pageerror", (e) => console.error(color, e.message));
  let seeds = 0;
  p.on("request", (r) => {
    if (/(seed|next)\.tgz$/.test(r.url())) seeds++;
  });
  const run = (cmd) => p.evaluate((c) => run(c), cmd);
  const view = () => p.evaluate(() => screenText());
  const until = async (text) => {
    try {
      await p.waitForFunction(
        (t) =>
          window.screenText?.().includes(t) ||
          document.querySelector("#log")?.textContent.includes("Error"),
        text,
        { timeout: 24000 },
      );
      assert((await view()).includes(text));
    } catch (e) {
      console.error(
        color,
        await p.locator("#log").innerText(),
        (await view()).slice(-700),
      );
      throw e;
    }
  };
  const boot = async (first) => {
    await p.goto(base + (update || !first ? "&update" : ""));
    await until(first ? "What would you like" : `Saved ${color}`);
    await p.waitForTimeout(900);
    assert.equal(await p.evaluate(() => fresh), first);
    assert.equal(seeds, 1);
    assert.equal(await run("cat /tmp/requests"), "");
    assert.equal(await run("cat ready"), update ? "next" : "original");
    const status = JSON.parse(await run("bin/rui host status"));
    const instance = status.instance || status.host?.instance;
    console.log(
      color,
      first ? "initial" : "reload",
      await run(
        "cat session; cat /run/kw-base; sha256sum project/docs/host.md",
      ),
      instance || Object.keys(status),
    );
    return instance;
  };
  const instance = await boot(true);
  assert(!(await view()).includes("visitor-"));
  assert(!(await run("tail -1 project/README.md")).match(/amber|blue/));
  if (update) {
    await p.close();
    return;
  }
  return {
    p,
    instance,
    async write() {
      await p.keyboard.type("visitor-" + color);
      await p.keyboard.press("Enter");
      await until(`Saved ${color}`);
      assert.equal(await run("tail -1 project/README.md"), color);
      const requests = await run("cat /tmp/requests");
      assert.equal(requests.split("\n").length, 2);
      const path = "/tmp/request-" + (color === "amber" ? 1 : 2) + "-0";
      const replay = await run("cat " + path);
      assert(replay.includes("What would you like"));
      assert(replay.includes("proof-901"));
      assert(
        !replay.includes(color === "amber" ? "visitor-blue" : "visitor-amber"),
      );
      console.log(color, requests, Buffer.byteLength(replay));
      fs.writeFileSync(backend + "-" + color + ".json", replay);
      await p.screenshot({ path: backend + "-" + color + ".png" });
    },
    async reload() {
      if (color === "amber") {
        await run("bin/rui host pause --drain");
        await p.evaluate(() => vm.sync());
      } else if (process.argv[3] === "sync") {
        await p.evaluate(() => vm.sync());
      }
      const next = await boot(false);
      if (instance) assert.notEqual(instance, next);
      assert.equal(await run("tail -1 project/README.md"), color);
      assert(
        !(await view()).includes(
          color === "amber" ? "visitor-blue" : "visitor-amber",
        ),
      );
      await p.screenshot({ path: backend + "-" + color + "-reload.png" });
    },
  };
}
(async () => {
  const b = await chromium.launch({
    executablePath:
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  });
  try {
    console.log(b.version(), backend);
    const users = await Promise.all(["amber", "blue"].map((c) => visit(b, c)));
    assert(users[0].instance);
    assert.notEqual(users[0].instance, users[1].instance);
    await Promise.all(users.map((u) => u.write()));
    const results = await Promise.allSettled(users.map((u) => u.reload()));
    console.log(results);
    await visit(b, "fresh", true);
    if (process.argv[3] === "sync") {
      const p = users[1].p;
      const cdp = await p.context().newCDPSession(p);
      await p.goto("about:blank");
      await cdp.send("Storage.clearDataForOrigin", {
        origin: "http://127.0.0.1:18496",
        storageTypes: "all",
      });
      await p.goto(base + "&update");
      await p.waitForFunction(() =>
        window.screenText?.().includes("What would you like"),
      );
      assert(await p.evaluate(() => fresh));
      assert(!(await p.evaluate(() => screenText())).includes("visitor-blue"));
      console.log(
        "cleared test profile",
        await p.evaluate(() =>
          run("cat session ready; tail -1 project/README.md"),
        ),
      );
    }
    assert(results.every((r) => r.status === "fulfilled"));
    console.log("PASS");
  } finally {
    await b.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
