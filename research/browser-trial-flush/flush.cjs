const puppeteer = require("puppeteer-core"),
  fs = require("node:fs"),
  assert = require("node:assert/strict");
const base = "http://127.0.0.1:18496/";
const pageHtml = fs
  .readFileSync("index.html", "utf8")
  .replace(
    "const vm = (window.vm",
    `
window.faults=[];
const owner=await new Promise(resolve=>navigator.locks.request('rui-test-data',{ifAvailable:true},lock=>{resolve(!!lock);if(lock)return new Promise(()=>{})}));
if(!owner){document.body.textContent='Disk busy';throw Error('Disk busy')}
window.Worker=class extends Worker {constructor(...args){super(...args);window.guest=this}};
const vm = (window.vm`,
  )
  .replace(
    "worker: true,",
    `worker:true,onDiskError:(index,error)=>window.faults.push([index,error.name,error.message]),`,
  )
  .replace(
    "await vm.sync();",
    `if(!await vm.sync()||faults.length)throw Error('seed sync failed');`,
  );
assert(pageHtml.includes("Disk busy") && pageHtml.includes("onDiskError"));
fs.writeFileSync("flush.html", pageHtml);
async function trial(browser, disk, mode) {
  const context = await browser.createBrowserContext();
  const p = await context.newPage();
  const url = base + "flush.html?disk=" + disk;
  const data = { disk, mode };
  const read = () =>
    p.evaluate(async () => {
      const r = JSON.parse(
        await run("bin/rui session inspect --session $(cat session)"),
      );
      return {
        turns: r.recent_messages.map((m) => [m.turn, m.outcome]),
        tail: await run("tail -c 5 project/README.md | od -An -tx1"),
        answer: screenText().includes("Saved blue"),
        posts: await run("cat /tmp/requests"),
        fresh,
      };
    });
  const open = async () => {
    await p.goto(url);
    await p.bringToFront();
    await p.waitForFunction(
      () => window.booted && screenText().includes("What would you like"),
      { timeout: 25000 },
    );
  };
  try {
    await open();
    assert.equal(await p.evaluate(() => fresh), true);
    if (mode === "lock") {
      const q = await context.newPage();
      await q.goto(url);
      await q.waitForFunction(() =>
        document.body.innerText.includes("Disk busy"),
      );
      assert.equal(q.workers().length, 0);
      data.second = "blocked before VM";
      await q.close();
      await p.bringToFront();
    }
    await p.keyboard.type("visitor-blue");
    await p.keyboard.press("Enter");
    if (mode.startsWith("turn")) {
      data.sync = await p.evaluate(async (flush) => {
        const deadline = performance.now() + 12000;
        while (performance.now() < deadline) {
          const r = JSON.parse(
            await run("bin/rui session inspect --session $(cat session)"),
          );
          if (
            r.recent_messages.some(
              (m) => m.turn === "2" && m.outcome === "completed",
            )
          ) {
            const ok = flush ? await vm.sync() : null;
            guest.terminate();
            return ok;
          }
          await new Promise((r) => setTimeout(r, 100));
        }
        throw Error("turn completion not observed");
      }, mode === "turn");
    } else
      await p.waitForFunction(() => screenText().includes("Saved blue"), {
        timeout: 12000,
      });
    if (!mode.startsWith("turn")) {
      data.before = await read();
      assert.equal(data.before.tail, "62 6c 75 65 0a");
      assert(
        data.before.turns.some(([n, s]) => n === "2" && s === "completed"),
      );
    }
    if (mode.startsWith("fault")) {
      const worker = p.workers()[0];
      await worker.evaluate(
        (d, once) => {
          self.failures = 0;
          if (d === "opfs") {
            const original = FileSystemSyncAccessHandle.prototype.flush;
            FileSystemSyncAccessHandle.prototype.flush = function () {
              if (once && self.failures) return original.call(this);
              self.failures++;
              throw new DOMException(
                "test flush failure",
                "QuotaExceededError",
              );
            };
          } else {
            const tx = IDBDatabase.prototype.transaction;
            IDBDatabase.prototype.transaction = function (...a) {
              const t = tx.apply(this, a);
              if (t.mode === "readwrite" && (!once || !self.failures)) {
                queueMicrotask(() => {
                  self.failures++;
                  t.abort();
                });
              }
              return t;
            };
          }
        },
        disk,
        mode === "fault-once",
      );
      await p.evaluate(() => run("printf dirty > /home/user/probe"));
    }
    if (mode === "hidden") {
      await p.evaluate(() => {
        window.hiddenResult = new Promise((resolve) =>
          document.addEventListener("visibilitychange", async () => {
            if (document.hidden)
              resolve([document.visibilityState, await vm.sync()]);
          }),
        );
      });
      const q = await context.newPage();
      await q.bringToFront();
      data.hidden = await p.evaluate(() =>
        Promise.race([
          hiddenResult,
          new Promise((r) => setTimeout(() => r("timeout"), 8000)),
        ]),
      );
      assert.deepEqual(data.hidden, ["hidden", true]);
    }
    if (["sync", "kill-sync", "lock", "fault", "fault-once"].includes(mode))
      data.sync = await p.evaluate(() => vm.sync());
    if (mode.startsWith("fault")) {
      await new Promise((r) => setTimeout(r, 150));
      data.injected = await p.workers()[0].evaluate(() => self.failures);
      assert(data.injected > 0);
    }
    data.errors = await p.evaluate(() => faults.slice(0, 3));
    if (mode === "fault") {
      assert.equal(data.sync, false);
      assert(data.errors.length);
    }
    if (mode.startsWith("kill")) await p.evaluate(() => guest.terminate());
    if (mode === "pagehide")
      await p.evaluate(() =>
        addEventListener("pagehide", () => {
          localStorage.setItem("started", "1");
          vm.sync().then((v) => localStorage.setItem("done", String(v)));
        }),
      );
    await open();
    if (mode === "pagehide")
      data.lifecycle = await p.evaluate(() => [
        localStorage.started,
        localStorage.done || null,
      ]);
    await p
      .waitForFunction(() => screenText().includes("Saved blue"), {
        timeout: 2500,
      })
      .catch(() => {});
    data.after = await read();
    data.preserved =
      data.after.tail === "62 6c 75 65 0a" &&
      data.after.answer &&
      data.after.turns.some(([n, s]) => n === "2" && s === "completed") &&
      !data.after.fresh &&
      !data.after.posts;
    if (["sync", "kill-sync", "hidden", "lock", "turn"].includes(mode)) {
      assert(data.preserved);
      assert(!data.errors.length);
      assert(data.sync ?? data.hidden[1]);
    }
  } catch (e) {
    data.failure = e.message;
    data.log = await p
      .evaluate(() => document.querySelector("#log")?.innerText?.slice(-280))
      .catch(() => null);
    process.exitCode = 1;
  } finally {
    console.log(JSON.stringify(data));
    await context.close();
  }
}
(async () => {
  const b = await puppeteer.launch({
    executablePath:
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  });
  try {
    for (const mode of process.argv.slice(3))
      for (const disk of process.argv[2].split(",")) await trial(b, disk, mode);
  } finally {
    await b.close();
  }
})();
