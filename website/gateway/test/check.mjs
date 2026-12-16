import assert from "node:assert/strict";

const base = "http://127.0.0.1:18781";
const get = (path, cookie = "") => fetch(base + path, { headers: { cookie } });
const post = (
  path,
  body,
  cookie = "",
  key = crypto.randomUUID(),
  origin = base,
) =>
  fetch(base + path, {
    method: "POST",
    headers: {
      origin,
      cookie,
      "Content-Type": "application/json",
      "X-Trial-Request": key,
    },
    body: JSON.stringify(body),
  });
const status = async (response) => (await (await response).json()).status;
const rpc = async (time, op, ...args) =>
  (await post("/ledger", { time, op, args })).json();
const at = 86390;
const begin = (id, time = at, request = "a") =>
  rpc(time, "begin", String(id), request, 10000);
const credit = async (cookie) => (await get("/credit", cookie)).json();
const payload = (text) => ({
  model: "preview",
  stream: true,
  prompt_cache_key: "rui",
  reasoning: { effort: "low" },
  input: [{ role: "user", content: [{ type: "input_text", text }] }],
  background: true,
  store: true,
  tools: [
    { type: "function", name: "bash", description: "execute" },
    { type: "web_search" },
  ],
});

if (process.argv[2] === "initial") {
  assert.equal((await get("/v1/responses")).status, 404);
  for (const [policy, code, expected] of [
    ["missing", 403, "restricted"],
    ["403", 403, "restricted"],
    ["302", 403, "restricted"],
    ["503", 503, "offline"],
    ["outage", 503, "offline"],
    ["204", 200, "verify"],
  ]) {
    const r = await get("/api/status?policy=" + policy);
    assert.equal(r.status, code);
    assert.equal(await status(r), expected);
    assert.equal(r.headers.get("Cache-Control"), "no-store");
    if (policy === "204") continue;
    for (const endpoint of ["verify", "network", "responses"]) {
      const blocked = await post(`/api/${endpoint}?policy=${policy}`, {});
      assert.equal(blocked.status, code);
      assert.equal(await status(blocked), expected);
      assert.equal(blocked.headers.has("Set-Cookie"), false);
    }
  }
  console.log("PASS hosted eligibility decisions and outage handling");
  const guest = await get("/api/status?remote");
  assert.deepEqual(await guest.json(), { status: "verify", siteKey: "public" });
  assert.equal(guest.headers.has("Set-Cookie"), false);
  assert.equal(await status(post("/api/responses", payload("ok"))), "verify");
  for (const token of ["host", "action", "fail", "pass"]) {
    const result = await post(
      "/api/verify?remote",
      { token },
      "",
      undefined,
      "https://example.org",
    );
    assert.equal(result.headers.has("Set-Cookie"), token === "pass");
    if (token === "pass")
      assert.match(
        result.headers.get("Set-Cookie"),
        /HttpOnly; SameSite=Strict; Secure/,
      );
  }
  const verified = await post("/api/verify", { token: "" });
  const cookie = verified.headers.get("Set-Cookie").split(";")[0];
  assert.equal(await status(get("/api/status", cookie)), "ready");
  assert.equal(
    (await post("/api/verify", {}, cookie)).headers.has("Set-Cookie"),
    false,
  );
  const send = (body, key, origin) =>
    post("/api/responses", body, cookie, key, origin);
  assert.equal(
    (await send(payload("ok"), undefined, "https://example.org")).status,
    403,
  );
  assert.equal((await send(payload("ok"), "invalid")).status, 400);
  for (const bad of [
    { model: "other" },
    { input: [{ type: "input_image" }] },
    { instructions: "a".repeat(120001) },
  ]) {
    assert.equal(await status(send({ ...payload("ok"), ...bad })), "offline");
  }
  assert.equal(await status(send(payload("reject"))), "offline");
  assert.equal(await credit(cookie), 100000000);
  const key = crypto.randomUUID();
  const result = await send(payload("ok"), key);
  assert.match(await result.text(), /response.completed/);
  assert.equal(await status(send(payload("ok"), key)), "busy");
  assert.equal(await credit(cookie), 100000000 - 14200);
  const stream = (await send(payload("ok"))).body.getReader();
  await stream.read();
  await stream.cancel();
  await new Promise((resolve) => setTimeout(resolve, 350));
  assert.equal(await credit(cookie), 100000000 - 28400);
  await (await send(payload("lost"))).text();
  assert.ok((await credit(cookie)) < 100000000 - 700000);
  console.log(
    "PASS eligibility, same origin, restricted provider request, duplicate, usage, cancellation and missing usage",
  );

  const ids = Array.from({ length: 135 }, (_, i) => i);
  await Promise.all(ids.map((i) => rpc(at, "enroll", String(i))));
  assert.equal((await begin(0)).status, "ready");
  const results = await Promise.all(ids.slice(1).map((i) => begin(i)));
  assert.equal(results.filter((x) => x.status === "ready").length, 99);
  assert.equal(results.filter((x) => x.status === "busy").length, 35);
  console.log("PASS 100 admitted, 35 busy");
} else {
  assert.equal((await begin(0)).status, "busy");
  assert.equal((await begin(0, 86400, "b")).status, "busy");
  const settled = await Promise.all(
    Array.from({ length: 20 }, () => rpc(86401, "settle", "0", "a", 500)),
  );
  assert.equal(settled.filter(Boolean).length, 1);
  assert.equal(await rpc(86401, "credit", "0"), 99999500);
  assert.equal((await begin(0, 86402)).status, "busy");
  assert.equal((await begin(0, 86402, "b")).status, "ready");
  assert.deepEqual(await rpc(86402, "snapshot"), [
    { day: 0, total: 99 * 1416800 + 500 },
    { day: 1, total: 1416800 },
  ]);
  assert.equal(await rpc(86403, "settle", "0", "b", 0), true);
  for (let i = 200; i < 299; i++) {
    await rpc(86600, "enroll", String(i));
    assert.equal((await begin(i, 86600, "c")).status, "ready");
  }
  assert.equal((await begin(100, 86702, "d")).status, "busy");
  assert.equal((await begin(100, 86703, "d")).status, "ready");
  const day = 172800;
  await rpc(day, "enroll", "tail");
  await rpc(day, "seed", "tail", 735000, 9999265000);
  assert.equal(await rpc(day, "read", "100"), "global");
  assert.equal(
    (await rpc(day, "begin", "tail", "large", 11000)).status,
    "limited",
  );
  assert.equal(await rpc(day, "read", "tail"), "ready");
  assert.deepEqual(await begin("tail", day), { status: "ready", output: 100 });
  assert.equal(await rpc(day, "settle", "tail", "a", 735000), true);
  assert.equal(await rpc(day + 86400, "read", "tail"), "personal");
  assert.equal(await rpc(day + 86400, "read", "100"), "ready");
  assert.equal(await rpc(day + 365 * 86400, "read", "tail"), "verify");
  await rpc(day + 367 * 86400, "enroll", "fresh");
  assert.equal(await rpc(day + 367 * 86400, "read", "tail"), "verify");
  console.log("PASS resize, personal and global exhaustion, visitor expiry");
  console.log(
    "PASS persisted pending, UTC rollover, one settlement, replay, five-minute idle expiry",
  );
}
