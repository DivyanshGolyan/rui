const std = @import("std");
const watch = @import("github_pr_watch.zig");
const workflow = @import("github_workflow_attempt.zig");
const rest_link = @import("github_rest_link.zig");
const requests = @import("github_workflow_requests.zig");

pub const Read = requests.Read;
const Value = std.json.Value;
const max_rows = watch.observation_page_size * watch.observation_page_limit;
pub const exact_limit = 3;

pub fn exactReads(due: []const workflow.Attempt.Key, rotation: *usize, storage: *[exact_limit]workflow.Attempt.Key) []const workflow.Attempt.Key {
    const keys = storage[0..@min(due.len, exact_limit)];
    for (keys, 0..) |*key, offset| key.* = due[(rotation.* +% offset) % due.len];
    rotation.* +%= exact_limit;
    return keys;
}
pub const Checkpoint = struct {
    head: ?watch.Digest,
    confirmed: []const workflow.Identity,
    rotation: usize,
};

pub const State = struct {
    head: ?watch.Digest = null,
    confirmed: [max_rows]workflow.Identity = undefined,
    len: usize = 0,
    rotation: usize = 0,

    pub fn init(self: *State) void {
        self.reset(null);
    }

    pub fn selectHead(self: *State, head: watch.Digest) void {
        if (self.head == null or !std.mem.eql(u8, &self.head.?, &head)) self.reset(head);
    }

    pub fn checkpoint(self: *const State) Checkpoint {
        return .{ .head = self.head, .confirmed = self.confirmed[0..self.len], .rotation = self.rotation };
    }

    pub fn restore(self: *State, saved: Checkpoint) !void {
        if (saved.confirmed.len > self.confirmed.len) return error.InvalidBaseline;
        self.head = saved.head;
        self.rotation = saved.rotation;
        self.len = saved.confirmed.len;
        @memcpy(self.confirmed[0..self.len], saved.confirmed);
    }

    fn reset(self: *State, head: ?watch.Digest) void {
        self.head = head;
        self.len = 0;
        self.rotation = 0;
    }

    pub fn identity(self: *const State, run: workflow.RunId) ?workflow.Identity {
        for (self.confirmed[0..self.len]) |entry| if (entry.run == run) return entry;
        return null;
    }

    fn revoke(self: *State, run: workflow.RunId) void {
        for (self.confirmed[0..self.len]) |*entry| if (entry.run == run) {
            entry.transition(.contradicted);
            return;
        };
    }

    fn remember(self: *State, entry: workflow.Identity) void {
        for (self.confirmed[0..self.len]) |*saved| if (saved.run == entry.run) {
            saved.* = entry;
            return;
        };
        if (self.len == self.confirmed.len) return;
        self.confirmed[self.len] = entry;
        self.len += 1;
    }

    fn admit(self: *State, run: workflow.Run, attribution: workflow.Attribution, incomplete: *bool) ?workflow.Attempt {
        switch (attribution) {
            .attributed => |confirmed| {
                self.remember(confirmed);
                return run.attempt;
            },
            .unavailable => incomplete.* = true,
            .conflict => self.revoke(run.attempt.key.run),
            .rejected => {},
        }
        return null;
    }

    fn isRevoked(self: *const State, run: workflow.RunId) bool {
        return if (self.identity(run)) |saved| saved.isRevoked() else false;
    }

    fn recoverable(self: *const State, run: workflow.RunId) ?workflow.Identity {
        const known = self.identity(run) orelse return null;
        return if (known.isRevoked()) null else known;
    }

    fn retainAttributed(self: *const State, rows: []workflow.Attempt) []const workflow.Attempt {
        var kept: usize = 0;
        for (rows) |attempt| {
            if (self.isRevoked(attempt.key.run)) continue;
            rows[kept] = attempt;
            kept += 1;
        }
        return rows[0..kept];
    }

    fn retainPrior(self: *const State, keys: []workflow.Attempt.Key, recovered: []const workflow.Attempt) []const workflow.Attempt.Key {
        var kept: usize = 0;
        for (keys) |key| {
            if (self.recoverable(key.run) == null or workflow.Attempt.indexOf(recovered, key) != null) continue;
            keys[kept] = key;
            kept += 1;
        }
        return keys[0..kept];
    }
};

const partial: Sample = .{};

pub const Sample = watch.AttemptSample;

pub const WirePull = struct {
    number: u64,
    base: struct { repo: struct { id: workflow.RepoId } },
    head: struct { ref: []const u8, repo: struct { id: workflow.RepoId, owner: struct { login: []const u8 } } },
};

const CandidatePull = struct {
    number: u64,
    created_at: []const u8,
    base: struct { repo: struct { id: workflow.RepoId } },
    head: struct { ref: []const u8, repo: struct { id: workflow.RepoId } },
};

pub fn pullFromJson(a: std.mem.Allocator, root: Value) error{OutOfMemory}!?WirePull {
    return decode(WirePull, a, root);
}

pub fn sample(a: std.mem.Allocator, reader: anytype, pr: watch.PrKey, head: watch.Digest, pull: WirePull, state: *State, tracker: *const watch.AttemptTracker) !Sample {
    state.selectHead(head);
    if (pull.number != pr.number) return partial;
    const watched: workflow.Pull = .{ .key = .{ .base_repo = pull.base.repo.id, .number = pull.number }, .source_repo = pull.head.repo.id, .source_ref = pull.head.ref, .head = head };
    var discovered: []workflow.Run = &.{};
    var list_complete = false;
    var expected: ?usize = null;
    var count: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const request: requests.Rest = .{ .runs = .{ .head = head, .page = @intCast(page) } };
        const reply = (try reader.read(.{ .rest = request })) orelse return partial;
        const total = integer(field(reply.value, "total_count")) orelse return partial;
        const rows = array(field(reply.value, "workflow_runs")) orelse return partial;
        if (total > max_rows or rows.len > watch.observation_page_size or count + rows.len > total) return partial;
        if (expected) |prior| {
            if (prior != total) return partial;
        } else {
            discovered = try a.alloc(workflow.Run, @intCast(total));
            expected = total;
        }
        const more = (try nextPage(a, reply.link, request, pr, page)) orelse return partial;
        if (more != (count + rows.len < total) or (more and rows.len != watch.observation_page_size)) return partial;
        for (rows) |row| {
            const run = (workflow.Run.parse(a, row) catch |err| switch (err) {
                error.InvalidResponse => return partial,
                error.OutOfMemory => return err,
            }) orelse return partial;
            if (!run.matchesHead(head)) return partial;
            for (discovered[0..count]) |existing| if (existing.attempt.key.run == run.attempt.key.run) return partial;
            discovered[count] = run;
            count += 1;
        }
        if (!more) {
            list_complete = true;
            break;
        }
    }
    if (!list_complete) return partial;
    var proof: Proof = .{ .pr = pr };
    var attribution_incomplete = false;
    const current = try a.alloc(workflow.Attempt, count);
    var current_len: usize = 0;
    for (discovered[0..count]) |run| {
        const attribution = try proof.attribute(a, reader, run, watched, pull.head.repo.owner.login, state.identity(run.attempt.key.run));
        if (state.admit(run, attribution, &attribution_incomplete)) |attempt| {
            current[current_len] = attempt;
            current_len += 1;
        }
    }
    const plan = tracker.plan(a, head, current[0..current_len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ConflictingCurrentAttempts, error.CapacityExceeded => return partial,
    };
    var selected: [exact_limit]workflow.Attempt.Key = undefined;
    const keys = exactReads(plan.due, &state.rotation, &selected);
    const exact = try a.alloc(workflow.Attempt, keys.len);
    var exact_len: usize = 0;
    for (keys) |key| {
        const identity = state.recoverable(key.run) orelse continue;
        const reply = (try reader.read(.{ .rest = .{ .exact_attempt = key } })) orelse continue;
        const prior = (workflow.Run.parse(a, reply.value) catch |err| switch (err) {
            error.InvalidResponse => continue,
            error.OutOfMemory => return err,
        }) orelse continue;
        if (!std.meta.eql(prior.attempt.key, key) or prior.attempt.status != .completed) continue;
        const attribution = try proof.attribute(a, reader, prior, watched, pull.head.repo.owner.login, identity);
        if (state.admit(prior, attribution, &attribution_incomplete)) |attempt| {
            exact[exact_len] = attempt;
            exact_len += 1;
        }
    }
    for (plan.current, 0..) |index, i| current[i] = current[index];
    const recovered = state.retainAttributed(exact[0..exact_len]);
    return .{
        .coverage = .complete,
        .attribution_incomplete = attribution_incomplete,
        .current = state.retainAttributed(current[0..plan.current.len]),
        .exact = recovered,
        .outstanding = state.retainPrior(plan.due, recovered),
        .retained = state.retainPrior(plan.retained, &.{}),
    };
}

const Proof = struct {
    pr: watch.PrKey,
    evidence: workflow.Evidence = .{},
    rollup_read: bool = false,
    candidates_read: bool = false,

    fn attribute(self: *Proof, a: std.mem.Allocator, reader: anytype, run: workflow.Run, watched: workflow.Pull, owner: []const u8, saved: ?workflow.Identity) !workflow.Attribution {
        var decision = run.attribute(watched, saved, self.evidence);
        if (decision == .unavailable and decision.unavailable == .rollup and !self.rollup_read) {
            self.rollup_read = true;
            self.evidence.rollup = try rollup(a, reader, watched);
            decision = run.attribute(watched, saved, self.evidence);
        }
        if (decision == .unavailable and decision.unavailable == .candidates and !self.candidates_read) {
            self.candidates_read = true;
            if (try candidates(a, reader, self.pr, watched, owner)) |items| self.evidence.candidates = .{ .complete = items };
            decision = run.attribute(watched, saved, self.evidence);
        }
        return decision;
    }
};

fn candidates(a: std.mem.Allocator, reader: anytype, pr: watch.PrKey, watched: workflow.Pull, owner: []const u8) !?[]const workflow.Candidate {
    var result: []workflow.Candidate = &.{};
    var len: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const request: requests.Rest = .{ .candidates = .{ .source_owner = owner, .source_ref = watched.source_ref, .page = @intCast(page) } };
        const reply = (try reader.read(.{ .rest = request })) orelse return null;
        const rows = array(reply.value) orelse return null;
        if (rows.len > watch.observation_page_size) return null;
        const more = (try nextPage(a, reply.link, request, pr, page)) orelse return null;
        if (more and rows.len != watch.observation_page_size) return null;
        if (page == 1) result = try a.alloc(workflow.Candidate, if (rows.len == watch.observation_page_size) max_rows else rows.len);
        for (rows) |row| {
            const p = (try decode(CandidatePull, a, row)) orelse return null;
            if (p.number == 0 or p.base.repo.id != watched.key.base_repo or @backingInt(p.head.repo.id) == 0 or !std.mem.eql(u8, p.head.ref, watched.source_ref)) return null;
            for (result[0..len]) |existing| if (existing.pull.number == p.number) return null;
            result[len] = .{ .pull = .{ .base_repo = p.base.repo.id, .number = p.number }, .source_repo = p.head.repo.id, .source_ref = watched.source_ref, .created_at = workflow.Timestamp.parse(p.created_at) catch return null, .final_closed_at = null };
            len += 1;
        }
        if (!more and rows.len < watch.observation_page_size) return result[0..len];
    }
    return null;
}

fn rollup(a: std.mem.Allocator, reader: anytype, watched: workflow.Pull) !?[]const workflow.RollupLink {
    var result: []workflow.RollupLink = &.{};
    var len: usize = 0;
    var cursors: [watch.observation_page_limit][]const u8 = undefined;
    var after: ?[]const u8 = null;
    var expected: ?u64 = null;
    var count: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const reply = (try reader.read(.{ .rollup = .{ .page = @intCast(page), .after = after } })) orelse return null;
        if (field(reply.value, "errors") != .null) return null;
        const pull = field(field(field(reply.value, "data"), "repository"), "pullRequest");
        if (integer(field(pull, "number")) != watched.key.number or !matchesHead(field(pull, "headRefOid"), watched.head)) return null;
        const status = field(pull, "statusCheckRollup");
        if (!matchesHead(field(field(status, "commit"), "oid"), watched.head)) return null;
        const contexts = field(status, "contexts");
        const total = integer(field(contexts, "totalCount")) orelse return null;
        const rows = array(field(contexts, "nodes")) orelse return null;
        if (total > max_rows or rows.len > watch.observation_page_size or count + rows.len > total) return null;
        if (expected) |prior| {
            if (prior != total) return null;
        } else {
            result = try a.alloc(workflow.RollupLink, @intCast(total));
            expected = total;
        }
        count += rows.len;
        for (rows) |row| {
            const name = field(row, "__typename");
            if (name != .string) return null;
            if (std.mem.eql(u8, name.string, "StatusContext")) continue;
            if (!std.mem.eql(u8, name.string, "CheckRun")) return null;
            const suite = field(row, "checkSuite");
            if (suite != .object) return null;
            const run = suite.object.get("workflowRun") orelse return null;
            if (run == .null) continue;
            const suite_id = integer(field(suite, "databaseId")) orelse return null;
            const run_id = integer(field(run, "databaseId")) orelse return null;
            if (suite_id == 0 or run_id == 0) return null;
            result[len] = .{ .pull = watched.key, .head = watched.head, .run = @fromBackingInt(run_id), .suite = @fromBackingInt(suite_id) };
            len += 1;
        }
        const info = field(contexts, "pageInfo");
        const more = field(info, "hasNextPage");
        if (more != .bool or more.bool != (count < total)) return null;
        if (!more.bool) return result[0..len];
        const cursor = field(info, "endCursor");
        if (rows.len == 0 or cursor != .string or cursor.string.len == 0) return null;
        for (cursors[0 .. page - 1]) |prior| if (std.mem.eql(u8, prior, cursor.string)) return null;
        cursors[page - 1] = cursor.string;
        after = cursor.string;
    }
    return null;
}

fn decode(comptime T: type, a: std.mem.Allocator, value: Value) error{OutOfMemory}!?T {
    return std.json.parseFromValueLeaky(T, a, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn array(value: Value) ?[]const Value {
    return if (value == .array) value.array.items else null;
}

fn integer(value: Value) ?u64 {
    return if (value == .integer) std.math.cast(u64, value.integer) else null;
}

fn matchesHead(value: Value, digest: watch.Digest) bool {
    if (value != .string) return false;
    const actual = workflow.sha(value.string) catch return false;
    return std.mem.eql(u8, &actual, &digest);
}

fn nextPage(a: std.mem.Allocator, header: ?[]const u8, request: requests.Rest, pr: watch.PrKey, current: usize) !?bool {
    const link = header orelse return false;
    const path = request.path(a, pr) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer a.free(path);
    return rest_link.validate(link, path, .{ .sequential = current }) catch null;
}
