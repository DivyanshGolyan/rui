const puppeteer = require("puppeteer-core"),
  assert = require("node:assert/strict");
(async () => {
  const b = await puppeteer.launch({
    executablePath:
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  });
  const r = require("./fixed.cjs")();
  try {
    const p = await b.newPage();
    const url = "http://127.0.0.1:18501/network.html";
    const open = async () => {
      await p.goto(url);
      await p.waitForFunction(
        () => window.booted && screenText().includes("What would you like"),
        { timeout: 22000 },
      );
      await new Promise((q) => setTimeout(q, 1350));
      let x = await p.evaluate(async () => ({
        fresh,
        posts: await run("cat /tmp/requests"),
        disk: vm.disks[0].persistent,
        session: await run("cat session"),
      }));
      console.log(x);
      assert.equal(x.posts, "");
      assert(x.disk);
      return x;
    };
    r.state.mode = "offline";
    const first = await open();
    assert(first.fresh);
    assert(
      await p.evaluate(async () => {
        await run("echo offline > project/lab.txt");
        return await vm.sync();
      }),
    );
    await p.keyboard.type("Trial check");
    await p.keyboard.press("Enter");
    await p.waitForFunction(() => screenText().includes("Out of quota"), {
      timeout: 10000,
    });
    console.log("Reached fixture with relay offline");
    assert(await p.evaluate(() => vm.sync()));
    r.state.mode = "open";
    const second = await open();
    assert(!second.fresh);
    assert.equal(first.session, second.session);
    assert.equal(await p.evaluate(() => run("cat project/lab.txt")), "offline");
    const response = await p.evaluate(() =>
      run(
        "curl -fsS --max-time 15 https://registry.npmjs.org/is-number/latest | head -c 75",
      ),
    );
    console.log("preserved, network restored", response);
    assert(response.includes("is-number"));
    console.log("PASS");
  } finally {
    r.close();
    await b.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
