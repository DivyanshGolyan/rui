const puppeteer = require("puppeteer-core");
const assert = require("node:assert/strict");
(async () => {
  const b = await puppeteer.launch({
    executablePath:
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    protocolTimeout: 170000,
  });
  const r = require("./fixed.cjs")();
  try {
    const p = await b.newPage();
    p.on("console", (m) => {
      if (m.text().includes("wisp")) console.log(m.text());
    });
    p.on("pageerror", (e) => console.error(e.message));
    await p.goto("http://127.0.0.1:18501/network.html");
    await p.waitForFunction(
      () => window.booted && screenText().includes("What would you like"),
      { timeout: 20000 },
    );
    async function cmd(label, command, expected = true) {
      const bytes = r.state.down + r.state.up;
      const x = await p.evaluate((c) => vm.exec("bash", ["-ec", c]), command);
      console.log(
        label,
        x.exitCode,
        r.state.down + r.state.up - bytes,
        JSON.stringify(x.stdout.slice(-280)),
        JSON.stringify(x.stderr.slice(-400)),
      );
      assert.equal(x.exitCode === 0, expected, label);
      return x;
    }
    await p.keyboard.type("Trial check");
    await p.keyboard.press("Enter");
    await p.waitForFunction(() => screenText().includes("Out of quota"), {
      timeout: 7000,
    });
    console.log(
      "trial",
      await p.evaluate(() =>
        screenText()
          .split("\n")
          .map((l) => l.slice(42).trim())
          .filter(Boolean),
      ),
    );
    await cmd("requests", "cat /tmp/requests");
    const pkg =
      "curl -fsS --max-time 18 https://registry.npmjs.org/is-number/-/is-number-7.0.0.tgz -o /tmp/pkg.tgz && tar xOzf /tmp/pkg.tgz package/package.json | head -3";
    assert.match((await cmd("registry", pkg)).stdout, /is-number/);
    await cmd(
      "github",
      "curl -fsSIL --max-time 20 https://github.com/DivyanshGolyan/rui -o /tmp/headers; head -2 /tmp/headers",
    );
    if (!process.env.SHORT) {
      await cmd(
        "git install",
        `echo 'deb https://deb.debian.org/debian trixie main' >/tmp/trial.list
opts=(-o Dir::Etc::sourcelist=/tmp/trial.list -o Dir::Etc::sourceparts=- -o Acquire::Languages=none -o Acquire::Retries=0 -o Acquire::https::Timeout=18)
sudo -n apt-get "\${opts[@]}" update -qq && sudo -n env DEBIAN_FRONTEND=noninteractive apt-get "\${opts[@]}" install -y --no-install-recommends git >/tmp/git-install && git --version`,
      );
      assert.equal(
        (
          await cmd(
            "clone",
            `timeout 45 git clone --depth 1 https://github.com/octocat/Hello-World.git /tmp/hello && cat /tmp/hello/README`,
          )
        ).stdout.trim(),
        "Hello World!",
      );
    }
    r.state.mode = "busy";
    await cmd("busy", pkg, false);
    r.state.mode = "open";
    await cmd("retry", pkg);
    r.state.mode = "offline";
    r.disconnect();
    await new Promise((q) => setTimeout(q, 300));
    await cmd("outage", pkg, false);
    await cmd(
      "local during outage",
      `cd project; test -s README.md; echo offline > trial.txt; cat trial.txt`,
    );
    await p.keyboard.type("offline typing");
    await p.waitForFunction(() => screenText().includes("offline typing"));
    assert(await p.evaluate(() => vm.sync()));
    r.state.mode = "open";
    await new Promise((q) => setTimeout(q, 5500));
    await cmd("reconnect", pkg);
    await cmd(
      "still here",
      "grep -qx offline project/trial.txt; test $(wc -l < /tmp/requests) = 1; cat /tmp/requests",
    );
    console.log("pass");
  } finally {
    console.log(r.state);
    r.close();
    await b.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
