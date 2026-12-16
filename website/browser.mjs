import assert from "node:assert/strict";
import { chromium } from "playwright";
import { readFileSync } from "node:fs";
const origin = "http://127.0.0.1:18779";
const live = process.argv.includes("--live");
const mobile = process.argv.includes("--mobile");
const browser = await chromium.launch({
  channel: process.env.CHROME_CHANNEL || "chrome",
});
try {
  const context = await browser.newContext(
    mobile
      ? {
          isMobile: true,
          hasTouch: true,
          viewport: { width: 390, height: 844 },
        }
      : {},
  );
  const p = await context.newPage();
  const errors = [];
  let calls = 0;
  p.on("pageerror", (e) => errors.push(e.message));
  p.on("console", (m) => {
    if (m.type() === "error") console.log(m.text().split("?")[0].slice(0, 160));
  });
  p.on("response", async (r) => {
    if (r.url().endsWith("/api/responses")) {
      calls++;
      console.log("inference", r.status());
    } else if (r.status() >= 400)
      console.log("status", new URL(r.url()).pathname, r.status());
  });
  if (!live) {
    await p.route("**/api/status", (r) =>
      r.fulfill({ json: { status: "ready" } }),
    );
    await p.route("**/api/responses", (r) => {
      const { input } = r.request().postDataJSON();
      const result = input.find(
        (item) =>
          item.type === "function_call_output" && item.call_id === "file_test",
      );
      if (result) assert.match(result.output, /RUI_VM_OK/);
      const item = result
        ? {
            type: "message",
            id: "test_answer",
            role: "assistant",
            content: [
              { type: "output_text", text: "RUI_VM_OK", annotations: [] },
            ],
          }
        : {
            type: "function_call",
            name: "bash",
            id: "test_action",
            call_id: "file_test",
            status: "completed",
            arguments: JSON.stringify({
              cmd: "echo RUI_VM_OK >trial-check.txt && cat trial-check.txt",
              description: "Verify the test file",
            }),
          };
      const events = [
        {
          type: "response.output_item.added",
          output_index: 0,
          item: { type: item.type, id: item.id },
        },
        { type: "response.output_item.done", output_index: 0, item },
        {
          type: "response.completed",
          response: {
            id: "test_" + item.id,
            status: "completed",
            model: "muse-ember-1.1",
            output: [item],
            usage: { input_tokens: 100, output_tokens: 20, total_tokens: 120 },
          },
        },
      ];
      return r.fulfill({
        contentType: "text/event-stream",
        body: events.map((e) => "data: " + JSON.stringify(e) + "\n\n").join(""),
      });
    });
  }
  const oauth = await p.request.get(origin + "/oauth/client.json", {
    maxRedirects: 0,
  });
  assert.equal(oauth.status(), 200);
  assert.equal(
    await oauth.text(),
    readFileSync("../src/oauth/client.json", "utf8"),
  );
  for (const path of ["/install", "/releases/latest"])
    assert.equal(
      (await p.request.get(origin + path, { maxRedirects: 0 })).status(),
      302,
    );
  const ready = async () => {
    await p.waitForSelector("body.live, .boot button:not([hidden])", {
      state: "attached",
      timeout: 90000,
    });
    assert(
      await p.locator("body.live").count(),
      await p.locator(".boot").innerText(),
    );
    await p.waitForTimeout(350);
  };
  const screen = async () =>
    (await p.locator(".xterm-rows").innerText()).replaceAll("\u00a0", " ");
  await p.goto(origin);
  await ready();
  assert.equal(calls, 0);
  console.log("opened", await p.locator(".health").innerText());
  const release = await p.evaluate(() =>
    localStorage.getItem("rui.workspace.v1"),
  );
  assert(JSON.parse(release).installed);
  await p.locator(".install").first().click();
  assert(await p.locator("dialog").isVisible());
  await p.locator(".dismiss").click();
  const other = await p.context().newPage();
  await other.goto(origin);
  await other.getByText("Rui is open in another tab").waitFor();
  await other.close();
  {
    const text =
      "Using Bash, create trial-check.txt containing only RUI_VM_OK in this project. Read it back with cat, then reply with its contents. No other edits.";
    await p.locator("#tty").click();
    await p.keyboard.insertText(text);
    await p.waitForTimeout(350);
    if (mobile) await p.locator("[data-key=Enter]").tap();
    else await p.keyboard.press("Enter");
    await p.waitForFunction(
      () =>
        document.querySelector(".health").textContent === "Saved locally" ||
        !document.querySelector("#notice").hidden,
      null,
      { timeout: 100000 },
    );
    assert(calls >= 2);
    assert(await p.locator("#notice").isHidden());
  }
  await p.route("**/ui.js", async (route) => {
    const r = await route.fetch();
    await route.fulfill({
      response: r,
      body: (await r.text()) + "\nwindow.testGuest=run;",
    });
  });
  const prior = calls;
  await p.reload();
  await ready();
  assert.equal(calls, prior);
  assert.equal(
    await p.evaluate(() => localStorage.getItem("rui.workspace.v1")),
    release,
  );
  {
    assert((await screen()).includes("RUI_VM_OK"));
    assert.equal(
      await p.evaluate(() => testGuest("cat project/trial-check.txt")),
      "RUI_VM_OK",
    );
    console.log("file verified after reload");
  }
  if (process.argv.includes("--network")) {
    await p.route("**/api/status", (r) =>
      r.fulfill({ json: { status: "personal", relay: true } }),
    );
    await p.evaluate(() => window.dispatchEvent(new Event("online")));
    await p.getByText("You’ve used your free trial.").waitFor();
    const result = await p.evaluate(() =>
      testGuest(
        "curl --max-time 20 -fsS https://registry.npmjs.org/is-number/-/is-number-7.0.0.tgz -o /tmp/test.tgz && tar xOzf /tmp/test.tgz package/package.json | head -3",
      ),
    );
    assert.match(result, /is-number/);
    assert.equal(calls, prior);
    console.log("network after exhaustion passed");
  }
  await p.locator("#tty").click();
  await p.keyboard.type("keep draft");
  await p.setViewportSize({ width: 390, height: 410 });
  await p.waitForTimeout(500);
  assert((await screen()).includes("keep draft"));
  if (!live) {
    let status = "personal";
    await p.route("**/api/status", (r) => r.fulfill({ json: { status } }));
    for (const [state, message] of [
      ["personal", "You’ve used your free trial."],
      ["global", "Today’s sponsored trials are full."],
    ]) {
      status = state;
      await p.evaluate(() => window.dispatchEvent(new Event("online")));
      await p.getByText(message).waitFor();
      await p.locator("#notice button").click();
      await p.getByText(/browser workspace stays here/).waitFor();
      await p.locator(".dismiss").click();
    }
    status = "ready";
    await p.evaluate(() => window.dispatchEvent(new Event("online")));
    await p.locator("#notice").waitFor({ state: "hidden" });
    assert((await screen()).includes("keep draft"));
    assert.equal(calls, prior);
    console.log("personal and global notices preserve draft without inference");
  }
  assert.deepEqual(errors, []);
  console.log("PASS restored, resize, lock, no implicit inference");
} finally {
  await browser.close();
}
