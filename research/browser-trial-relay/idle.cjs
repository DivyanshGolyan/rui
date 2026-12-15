const puppeteer = require("puppeteer-core");
(async () => {
  const b = await puppeteer.launch({
    executablePath:
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  });
  const r = require("./fixed.cjs")(true);
  try {
    const p = await b.newPage();
    await p.goto("http://127.0.0.1:18501/network.html");
    await p.waitForFunction(
      () => window.booted && screenText().includes("What would you like"),
    );
    await new Promise((q) => setTimeout(q, 4000));
    console.log(
      "no keyboard input; POST records",
      JSON.stringify(await p.evaluate(() => run("cat /tmp/requests"))),
    );
  } finally {
    r.close();
    await b.close();
  }
})();
