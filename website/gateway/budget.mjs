import { DurableObject } from "cloudflare:workers";

const daySeconds = 86400;
export const lifetime = 365 * daySeconds;
// Nanodollars. Meta Ember 1.1 regular tariff, including reasoning in output.
const daily = 10_000_000_000,
  trial = 100_000_000;
export function charge(usage) {
  const { input_tokens: input, output_tokens: output } = usage;
  const cached = usage.input_tokens_details?.cached_tokens ?? 0;
  if (
    ![input, output, cached].every((n) => Number.isSafeInteger(n) && n >= 0) ||
    cached > input
  )
    throw Error("usage");
  return (input - cached) * 70 + cached * 2 + output * 350;
}

export class Budget extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS visitor(id TEXT PRIMARY KEY, expires INTEGER, credit INTEGER CHECK(credit BETWEEN 0 AND 100000000), day INTEGER, until INTEGER, pending TEXT, deadline INTEGER);
      CREATE INDEX IF NOT EXISTS active ON visitor(day,until);
      CREATE INDEX IF NOT EXISTS stale ON visitor(expires);
      CREATE TABLE IF NOT EXISTS attempt(id TEXT, request TEXT, day INTEGER, ceiling INTEGER, cost INTEGER, PRIMARY KEY(id,request), FOREIGN KEY(id) REFERENCES visitor(id) ON DELETE CASCADE);
      CREATE TABLE IF NOT EXISTS bill(day INTEGER PRIMARY KEY, total INTEGER CHECK(total BETWEEN 0 AND 10000000000));
    `);
  }

  now() {
    return Math.floor(Date.now() / 1000);
  }

  enroll(id) {
    this.ctx.storage.transactionSync(() => {
      const now = this.now();
      this.sql.exec("DELETE FROM visitor WHERE expires < ?", now - daySeconds);
      this.sql.exec(
        "DELETE FROM bill WHERE day < ?",
        Math.floor(now / daySeconds) - 2,
      );
      this.sql.exec(
        "INSERT INTO visitor(id,expires,credit) VALUES(?,?,?)",
        id,
        now + lifetime,
        trial,
      );
    });
  }

  known(id) {
    return (
      this.sql
        .exec("SELECT 1 FROM visitor WHERE id=? AND expires>?", id, this.now())
        .toArray().length === 1
    );
  }

  read(id) {
    return this.check(id, this.now()).status;
  }

  check(id, now) {
    const day = Math.floor(now / daySeconds);
    const [v] = this.sql.exec(
      "SELECT * FROM visitor WHERE id=? AND expires>?",
      id,
      now,
    );
    if (v?.pending && v.deadline > now) return { status: "busy" };
    const credit = v?.credit ?? trial;
    if (!credit) return { status: "personal" };
    const ready = { status: v ? "ready" : "verify", credit, day };
    if (v?.day === day && v.until > now) return ready;
    const [bill] = this.sql.exec("SELECT total FROM bill WHERE day=?", day);
    const free = daily - (bill?.total ?? 0);
    const { held, pending } = this.sql
      .exec(
        `SELECT coalesce(sum(credit),0) held,
      coalesce(sum(CASE WHEN deadline>? THEN ceiling ELSE 0 END),0) pending
      FROM visitor v LEFT JOIN attempt a ON a.id=v.id AND a.request=v.pending
      WHERE v.day=? AND until>?`,
        now,
        day,
        now,
      )
      .one();
    if (free + pending < credit) return { status: "global" };
    return free - held < credit ? { status: "busy" } : ready;
  }

  begin(id, request, input) {
    return this.ctx.storage.transactionSync(() => {
      const now = this.now();
      const { status, day, credit } = this.check(id, now);
      if (status !== "ready") return { status };
      if (
        this.sql
          .exec("SELECT 1 FROM attempt WHERE id=? AND request=?", id, request)
          .toArray().length
      )
        return { status: "busy" };
      if (!Number.isSafeInteger(input) || input <= 0 || input > 160000)
        return { status: "offline" };
      const output = Math.min(2048, Math.floor((credit - input * 70) / 350));
      if (output < 16) return { status: "limited" };
      const ceiling = input * 70 + output * 350;
      // Prepay the ceiling so a terminated Worker can only lose a refund.
      const deadline = now + 180;
      this.sql.exec(
        "UPDATE visitor SET day=?,until=?,pending=?,deadline=?,credit=credit-? WHERE id=?",
        day,
        deadline + 300,
        request,
        deadline,
        ceiling,
        id,
      );
      this.sql.exec(
        "INSERT INTO attempt VALUES(?,?,?,?,NULL)",
        id,
        request,
        day,
        ceiling,
      );
      this.sql.exec(
        "INSERT INTO bill VALUES(?,?) ON CONFLICT(day) DO UPDATE SET total=total+excluded.total",
        day,
        ceiling,
      );
      return { status, output };
    });
  }

  settle(id, request, cost) {
    return this.ctx.storage.transactionSync(() => {
      const now = this.now();
      const [a] = this.sql.exec(
        `SELECT a.* FROM attempt a JOIN visitor v ON v.id=a.id AND v.pending=a.request
        WHERE a.id=? AND request=? AND deadline>? AND cost IS NULL`,
        id,
        request,
        now,
      );
      if (!a) return false;
      if (cost === null) cost = a.ceiling;
      if (!Number.isSafeInteger(cost) || cost < 0 || cost > a.ceiling)
        throw Error("cost");
      const refund = a.ceiling - cost;
      this.sql.exec(
        "UPDATE visitor SET credit=credit+?,pending=NULL,until=? WHERE id=?",
        refund,
        now + 300,
        id,
      );
      this.sql.exec(
        "UPDATE attempt SET cost=? WHERE id=? AND request=?",
        cost,
        id,
        request,
      );
      this.sql.exec("UPDATE bill SET total=total-? WHERE day=?", refund, a.day);
      return true;
    });
  }
}
