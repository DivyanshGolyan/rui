const phase = {
  down: "Not started", refused: "Refused: Store locked", ready: "Owns the Store",
  writing: "Writes sent, waiting for their OK",
  committing: "COMMIT sent, waiting for its OK", reconnect: "Connection lost",
  fenced: "Fenced, exits", closed: "Closed",
};
export const title = "Host A: a MySQL transaction across a lost connection";
export const state = (v) => {
  if (v.pc.A !== "lockWait") return phase[v.pc.A] ?? v.pc.A;
  return v.mode.A === "settle" ? "Waiting for the lock to check COMMIT" : "Waiting for the lock with no COMMIT pending";
};
export const group = (v) => (v.pc.A === "fenced" || v.pc.A === "refused" ? "stop" : ["reconnect","lockWait"].includes(v.pc.A) ? "recovery" : "normal");
export const step = (a, f, t) => {
  switch (a) {
    case "HostOpens": return "Host opens the Store (epoch + 1)";
    case "HostRefused": return "another session holds the lock";
    case "HostSendsBatch": return "Host sends one Access with its own COMMIT";
    case "HostWritesAccess": return f.gfrom.A === 0 ? "Host opens a transaction with an Access's writes" : "another Access's writes join it";
    case "HostWrote": return "the writes' OK arrives; the Access answers its caller";
    case "HostWriteFenced": return "the fence matches no row";
    case "HostCommitsGroup": return "Host sends the group's COMMIT";
    case "HostCommitted": return "COMMIT's OK arrives";
    case "HostFenceFailed": return "the fence matches no row";
    case "HostLosesConnection": return "the connection drops";
    case "HostReclaimReads": return t.pc.A === "fenced" ? "epoch changed or a stranger holds the lock" : "new session: epoch and lock holder match";
    case "HostReclaimsLock": {
      const h = f.pc.A === t.pc.A ? "B" : "A";
      const lock = `Host ${h} takes the lock`;
      if (t.pc[h] === "fenced") return `${lock} but the Store moved on`;
      if (t.seq[h] === f.seq[h] + 1) return `${lock} and confirms COMMIT had landed`;
      if (f.mode[h] === "settle") return `${lock} with no COMMIT recorded and will retry`;
      if (f.gfrom[h] === 0) return `${lock} with no open transaction`;
      return `${lock} to retry the unfinished writes`;
    }
    case "HostLockTimesOut": return "lock wait times out";
    case "HostLosesReclaim": return "the new connection drops";
    case "HostCloses": return "batches done, Host closes";
    case "ServerRuns": return "the server runs a message it received";
    case "ServerEndsSession": return "the server ends an unread session";
    case "ServerForgetsLock": return "the lock stops excluding the old session";
    case "Finished": return null;
    default: return a;
  }
};
export const colors = { normal: "blue", recovery: "orange", stop: "pink" };
