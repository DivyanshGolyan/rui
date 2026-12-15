const { chromium } = require("playwright");
const fs = require("node:fs");
(async () => {
  const b = await chromium.launch({
    executablePath:
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  });
  const p = await b.newPage();
  try {
    p.on("pageerror", (e) => console.error(e.message));
    await p.goto("http://127.0.0.1:18496/?build");
    await p.waitForFunction(
      () =>
        window.booted ||
        document.querySelector("#log").textContent.includes("Error"),
      null,
      { timeout: 40000 },
    );
    console.log(await p.locator("#log").innerText());
    const buf = Buffer.from(await p.evaluate(() => window.archive), "base64");
    console.log(buf.length);
    fs.writeFileSync(process.argv[2] || "seed.tgz", buf);
  } finally {
    await b.close();
  }
})();
