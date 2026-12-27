import assert from "node:assert/strict";
import test from "node:test";
import { state, step } from "./view.mjs";

const lost = { pc: { A: "lockWait" }, mode: { A: "settle" }, seq: { A: 1 }, gfrom: { A: 2 } };
const interrupted = { ...lost, mode: { A: "rewind" } };
const ready = { pc: { A: "ready" }, seq: { A: 1 }, gfrom: { A: 0 } };

test("the chart separates checking COMMIT from reconnecting before COMMIT", () => {
  assert.notEqual(state(lost), state(interrupted));
});

test("only the next sequence confirms a lost COMMIT", () => {
  assert.match(step("HostReclaimsLock", lost, { ...ready, seq: { A: 2 } }), /COMMIT had landed/);
  assert.match(step("HostReclaimsLock", lost, ready), /no COMMIT recorded.*retry/);
});

test("a loss before COMMIT rewinds unfinished writes", () => {
  assert.match(step("HostReclaimsLock", interrupted, ready), /retry the unfinished writes/);
});

test("an idle reconnect has nothing to retry", () => {
  const idle = { ...interrupted, gfrom: { A: 0 } };
  assert.match(step("HostReclaimsLock", idle, ready), /no open transaction/);
});

test("a new owner fences the old Host even when the database sequence advanced", () => {
  const moved = { ...lost, dbSeq: 2, dbEpoch: 2, epoch: { A: 1 } };
  assert.match(step("HostReclaimsLock", moved, { ...moved, pc: { A: "fenced" } }), /Store moved on/);
});

test("a reclaim by Host B reports its own outcome while Host A stays idle", () => {
  const before = {
    pc: { A: "ready", B: "lockWait" }, mode: { A: "none", B: "settle" },
    seq: { A: 0, B: 0 }, gfrom: { A: 0, B: 1 },
  };
  const after = { ...before, pc: { A: "ready", B: "ready" }, gfrom: { A: 0, B: 0 } };
  assert.match(step("HostReclaimsLock", before, after), /Host B.*no COMMIT recorded.*retry/);
  const saved = { ...after, seq: { A: 0, B: 1 } };
  assert.match(step("HostReclaimsLock", before, saved), /Host B.*COMMIT had landed/);
});
