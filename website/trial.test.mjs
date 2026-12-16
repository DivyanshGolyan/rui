import { test } from "node:test";
import assert from "node:assert/strict";
import { connect, frames } from "./site/trial.js";
import { autosave } from "./site/workspace.js";

test("guest requests survive a split header and multiple requests per chunk", async () => {
  const bytes = [
    new Uint8Array([2, 0]),
    new Uint8Array([0, 0, 123]),
    new Uint8Array([125, 2, 0, 0, 0, 91, 93]),
  ];
  const stream = frames(bytes);
  assert.equal(new TextDecoder().decode((await stream.next()).value), "{}");
  assert.equal(new TextDecoder().decode((await stream.next()).value), "[]");
  await assert.rejects(stream.next(), /stopped/);
});
test("invalid guest length is rejected before allocating", async () => {
  for (const length of [0, 1048577])
    await assert.rejects(
      frames([new Uint8Array(new Uint32Array([length]).buffer)]).next(),
      /length/,
    );
});
test("a flush in flight does not absorb a later request and storage failures remain visible", async () => {
  let count = 0,
    warning = 0;
  const saves = autosave(
    async () => {
      if (++count === 2) throw Error("disk");
    },
    () => {},
    () => warning++,
    null,
    { recent_messages: [] },
  );
  try {
    assert.deepEqual(await Promise.all([saves.flush(), saves.flush()]), [
      true,
      false,
    ]);
    assert.equal(await saves.flush(), false);
    assert.equal(warning, 1);
    assert.equal(count, 2);
  } finally {
    saves.stop();
  }
});

test("checking availability never enrolls a visitor or submits a turn", async (t) => {
  const calls = [], notices = [];
  t.mock.method(globalThis, "fetch", async (url) => {
    calls.push(url);
    return Response.json({ status: url === "/api/status" ? "verify" : "ready" });
  });
  const trial = connect((state) => notices.push(state));
  await trial.status();
  assert.deepEqual(calls, ["/api/status"]);
  assert.deepEqual(notices, ["ready"]);
  await Promise.all([trial.refresh(), trial.refresh()]);
  assert.deepEqual(calls, ["/api/status", "/api/status", "/api/verify"]);
  assert.deepEqual(notices, ["ready", "ready"]);
});
