const std = @import("std");
const Cause = @import("../write_batch.zig").CommitCause;
const pages = @import("../../os/pages.zig");
const change_ring = @import("../../change_ring.zig");
const store_slice = @import("../../store_slice.zig");
const prefix = @import("build_options").store_metrics_prefix;

pub const enabled = @import("../wire/mysql_connection.zig").metrics_enabled;

pub const Width = enum { model_completion, model_admission, bash_admission };
pub const width_buckets = 18;
pub const transition_slots = 64;
pub const name_bytes = 56;
pub const hold_buckets = 32;
pub const set_buckets = 17;

pub const Transition = extern struct {
    name: [name_bytes]u8 = @splat(0),
    runs: u64 = 0,
    trips: u64 = 0,
    in_pass: u64 = 0,
    passes: [width_buckets]u64 = @splat(0),
    cohorts: [width_buckets]u64 = @splat(0),
    wait_ns: u64 = 0,
};

pub const Sample = struct {
    trips: u64 = 0,
    wait_ns: u64 = 0,
};

pub const Homes = extern struct {
    changed: u64 = 0,
    everything: u64 = 0,
    no_session: u64 = 0,
    one_session: u64 = 0,
    many_one_home2: u64 = 0,
    span_home2: u64 = 0,
    span_home4: u64 = 0,

    pub fn add(self: *Homes, other: Homes) void {
        self.changed += other.changed;
        self.everything += other.everything;
        self.no_session += other.no_session;
        self.one_session += other.one_session;
        self.many_one_home2 += other.many_one_home2;
        self.span_home2 += other.span_home2;
        self.span_home4 += other.span_home4;
    }
};

pub const Sets = extern struct {
    widths: [set_buckets]u64 = @splat(0),
    wall_ns: [set_buckets]u64 = @splat(0),
    shared_waits: u64 = 0,
    shared_wait_ns: u64 = 0,
    shared_lane_ns: u64 = 0,
    page_joined: u64 = 0,
    page_fallbacks: u64 = 0,
    admit_joined: u64 = 0,
    admit_fallbacks: u64 = 0,

    pub fn drove(self: *Sets, width: usize, wall_ns: u64) void {
        const at = @min(width, set_buckets - 1);
        self.widths[at] += 1;
        self.wall_ns[at] += wall_ns;
    }

    pub fn waitedTogether(self: *Sets, lanes: usize, wall_ns: u64) void {
        self.shared_waits += 1;
        self.shared_wait_ns += wall_ns;
        self.shared_lane_ns += wall_ns * @as(u64, lanes);
    }
};

pub fn homeSpread(touched: *const change_ring.Touched) Homes {
    var spread: Homes = .{ .changed = 1 };
    if (touched.everything) {
        spread.everything = 1;
        return spread;
    }
    const sessions = touched.listed();
    switch (sessions.len) {
        0 => spread.no_session = 1,
        1 => spread.one_session = 1,
        else => {
            const first2 = store_slice.home(&sessions[0].session, 2);
            const first4 = store_slice.home(&sessions[0].session, 4);
            var same2 = true;
            var same4 = true;
            for (sessions[1..]) |entry| {
                same2 = same2 and store_slice.home(&entry.session, 2) == first2;
                same4 = same4 and store_slice.home(&entry.session, 4) == first4;
            }
            if (same2) spread.many_one_home2 = 1 else spread.span_home2 = 1;
            spread.span_home4 = @intFromBool(!same4);
        },
    }
    return spread;
}

pub const Counters = extern struct {
    version: u64 = 9,
    round_trips: u64 = 0,
    sql_bytes: u64 = 0,
    commits: u64 = 0,
    inline_commits: u64 = 0,
    calls: u64 = 0,
    query_ns: u64 = 0,
    groups: [66]u64 = @splat(0),
    causes: [std.enums.values(Cause).len]u64 = @splat(0),
    rewinds: u64 = 0,
    group_rollbacks: u64 = 0,
    passes: u64 = 0,
    widths: [std.enums.values(Width).len][width_buckets]u64 = @splat(@splat(0)),
    transitions: [transition_slots]Transition = @splat(.{}),
    homes: Homes = .{},
    lane: u64 = 0,
    lanes: u64 = 1,
    wait_ns: u64 = 0,
    holds: [hold_buckets]u64 = @splat(0),
    sets: Sets = .{},

    pub fn synchronous(self: *Counters, site: enum { answer, raw }, elapsed: u64) void {
        const name = switch (site) {
            .answer => "blocking SQL answer",
            .raw => "blocking content window",
        };
        self.ran(name, 1, elapsed);
    }

    pub fn ran(self: *Counters, name: []const u8, trips: u64, wait_ns: u64) void {
        const slot = self.slotOf(name);
        slot.runs += 1;
        slot.trips += trips;
        slot.in_pass += 1;
        slot.wait_ns += wait_ns;
    }

    pub fn ranCohort(self: *Counters, name: []const u8, members: usize, trips: u64, wait_ns: u64) void {
        const slot = self.slotOf(name);
        slot.runs += members;
        slot.trips += trips;
        slot.in_pass += members;
        slot.cohorts[bucket(members)] += 1;
        slot.wait_ns += wait_ns;
    }

    pub fn held(self: *Counters, ns: u64) void {
        self.holds[@min(hold_buckets - 1, std.math.log2_int(u64, 1 + ns / 1000))] += 1;
    }

    pub fn sample(self: *const Counters) Sample {
        return .{ .trips = self.round_trips, .wait_ns = self.wait_ns };
    }

    fn slotOf(self: *Counters, name: []const u8) *Transition {
        const kept = name[0..@min(name.len, name_bytes)];
        return for (&self.transitions) |*slot| {
            const current = std.mem.sliceTo(&slot.name, 0);
            if (current.len == 0) {
                @memcpy(slot.name[0..kept.len], kept);
                break slot;
            }
            if (std.mem.eql(u8, current, kept)) break slot;
        } else &self.transitions[transition_slots - 1];
    }

    pub fn passed(self: *Counters, widths: std.enums.EnumArray(Width, usize)) void {
        self.passes += 1;
        for (std.enums.values(Width)) |width| self.widths[@backingInt(width)][bucket(widths.get(width))] += 1;
        for (&self.transitions) |*slot| {
            if (slot.in_pass == 0) continue;
            slot.passes[bucket(slot.in_pass)] += 1;
            slot.in_pass = 0;
        }
    }

    fn bucket(count: usize) usize {
        return @min(count, width_buckets - 1);
    }

    pub fn create(io: std.Io, lane: u8, lanes: u8) !*Counters {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}{d}.{d}.mysql", .{ prefix, std.c.getpid(), lane });
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.setLength(io, @sizeOf(Counters));
        const bytes = try pages.mapWritable(io, file, @sizeOf(Counters));
        const counters: *Counters = @ptrCast(bytes.ptr);
        counters.* = .{ .lane = lane, .lanes = lanes };
        return counters;
    }

    pub fn destroy(self: *Counters) void {
        std.posix.munmap(@alignCast(std.mem.asBytes(self)));
    }
};

pub const Group = struct {
    cause: Cause = .standalone,
    calls: usize = 0,
    saved: usize = 0,
    with_writes: bool = false,
    begun_ns: u64 = 0,

    pub fn control(self: *Group, which: @import("../write_batch.zig").Control) void {
        switch (which) {
            .begin, .rollback => self.* = .{},
            .savepoint => self.saved = self.calls,
            .rollback_to => self.calls = self.saved,
            .release, .commit => {},
        }
    }

    pub fn bind(self: *Group, comptime sql: []const u8, rows: u64) void {
        if (comptime std.mem.startsWith(u8, sql, "INSERT INTO model_call(")) self.calls += rows;
    }

    pub const Delivery = enum { separate, with_writes };

    pub fn sending(self: *Group, delivery: Delivery) void {
        self.with_writes = delivery == .with_writes;
    }

    pub fn committed(self: *Group, counters: *Counters, now_ns: u64) void {
        if (self.begun_ns != 0) counters.held(now_ns -| self.begun_ns);
        counters.commits += 1;
        counters.causes[@backingInt(self.cause)] += 1;
        counters.inline_commits += @intFromBool(self.with_writes);
        counters.calls += self.calls;
        counters.groups[@min(self.calls, counters.groups.len - 1)] += 1;
        self.* = .{};
    }
};

pub fn transitionName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const plain = full[0..comptime std.mem.indexOfScalar(u8, full, '(') orelse full.len];
    const start = if (comptime std.mem.lastIndexOfScalar(u8, plain, '.')) |dot| dot + 1 else 0;
    return full[start..];
}

test "MySQL metrics name a transition by its declaration, keeping a generic's arguments" {
    const Plain = struct {};
    try std.testing.expectEqualStrings("Plain", transitionName(Plain));
    try std.testing.expectEqualStrings("Width", transitionName(Width));
    const name = transitionName(std.EnumArray(Width, usize));
    try std.testing.expect(std.mem.startsWith(u8, name, "EnumArray("));
}

test "MySQL metrics classify a commit by the lane homes its Sessions span" {
    var none: change_ring.Touched = .{};
    try std.testing.expectEqual(Homes{ .changed = 1, .no_session = 1 }, homeSpread(&none));

    var alone: change_ring.Touched = .{};
    alone.add(.{ .session = "sess01".*, .workspace = 1 });
    try std.testing.expectEqual(Homes{ .changed = 1, .one_session = 1 }, homeSpread(&alone));

    var sameHome: change_ring.Touched = .{};
    sameHome.add(.{ .session = "sess01".*, .workspace = 1 });
    sameHome.add(.{ .session = "sess05".*, .workspace = 1 });
    try std.testing.expectEqual(Homes{ .changed = 1, .many_one_home2 = 1 }, homeSpread(&sameHome));

    var sharedHome2Only: change_ring.Touched = .{};
    sharedHome2Only.add(.{ .session = "sess01".*, .workspace = 1 });
    sharedHome2Only.add(.{ .session = "sess03".*, .workspace = 1 });
    try std.testing.expectEqual(Homes{ .changed = 1, .many_one_home2 = 1, .span_home4 = 1 }, homeSpread(&sharedHome2Only));

    var splitHome2: change_ring.Touched = .{};
    splitHome2.add(.{ .session = "sess01".*, .workspace = 1 });
    splitHome2.add(.{ .session = "sess02".*, .workspace = 1 });
    try std.testing.expectEqual(Homes{ .changed = 1, .span_home2 = 1, .span_home4 = 1 }, homeSpread(&splitHome2));

    var everything: change_ring.Touched = .{};
    everything.add(.{ .session = "sess01".*, .workspace = 1 });
    everything.rolledBack();
    try std.testing.expectEqual(Homes{ .changed = 1, .everything = 1 }, homeSpread(&everything));

    var total: Homes = .{};
    total.add(homeSpread(&sameHome));
    total.add(homeSpread(&splitHome2));
    try std.testing.expectEqual(Homes{ .changed = 2, .many_one_home2 = 1, .span_home2 = 1, .span_home4 = 1 }, total);
}

test "MySQL metrics count a cohort's members as runs, its trips once, and its size" {
    var counters: Counters = .{};
    const widths: std.enums.EnumArray(Width, usize) = .init(.{ .model_completion = 0, .model_admission = 0, .bash_admission = 5 });
    counters.ranCohort("AdmitNextBash", 5, 2, 0);
    counters.ranCohort("AdmitNextBash", 1, 2, 0);
    counters.passed(widths);
    counters.ranCohort("AdmitNextBash", 16, 3, 0);
    counters.passed(widths);
    const admit = counters.transitions[0];
    try std.testing.expectEqual(22, admit.runs);
    try std.testing.expectEqual(7, admit.trips);
    try std.testing.expectEqual(1, admit.passes[6]);
    try std.testing.expectEqual(1, admit.passes[16]);
    try std.testing.expectEqual(1, admit.cohorts[1]);
    try std.testing.expectEqual(1, admit.cohorts[5]);
    try std.testing.expectEqual(1, admit.cohorts[16]);
}

test "MySQL metrics count runs and trips per transition and how many of each ran in one pass" {
    var counters: Counters = .{};
    const widths: std.enums.EnumArray(Width, usize) = .init(.{ .model_completion = 0, .model_admission = 3, .bash_admission = 40 });
    counters.ran("SettleAttempt", 2, 0);
    counters.ran("SettleAttempt", 2, 0);
    counters.ran("Admit", 1, 0);
    counters.passed(widths);
    counters.passed(widths);
    counters.ran("SettleAttempt", 3, 0);
    counters.passed(widths);
    const settle = counters.transitions[0];
    try std.testing.expectEqualStrings("SettleAttempt", std.mem.sliceTo(&settle.name, 0));
    try std.testing.expectEqual(3, settle.runs);
    try std.testing.expectEqual(7, settle.trips);
    try std.testing.expectEqual(0, settle.in_pass);
    try std.testing.expectEqual(1, settle.passes[1]);
    try std.testing.expectEqual(1, settle.passes[2]);
    try std.testing.expectEqual(1, counters.transitions[1].passes[1]);
    try std.testing.expectEqual(3, counters.passes);
    try std.testing.expectEqual(3, counters.widths[@backingInt(Width.model_completion)][0]);
    try std.testing.expectEqual(3, counters.widths[@backingInt(Width.model_admission)][3]);
    try std.testing.expectEqual(3, counters.widths[@backingInt(Width.bash_admission)][width_buckets - 1]);
}

test "MySQL metrics fold transitions past the last slot into it and cut long names" {
    var counters: Counters = .{};
    var name: [8]u8 = undefined;
    for (0..transition_slots + 2) |at| counters.ran(std.fmt.bufPrint(&name, "T{d}", .{at}) catch unreachable, 1, 0);
    try std.testing.expectEqual(3, counters.transitions[transition_slots - 1].runs);
    const long: [name_bytes + 9]u8 = @splat('L');
    var fresh: Counters = .{};
    fresh.ran(&long, 1, 0);
    fresh.ran(&long, 1, 0);
    try std.testing.expectEqual(2, fresh.transitions[0].runs);
    try std.testing.expectEqual(name_bytes, std.mem.sliceTo(&fresh.transitions[0].name, 0).len);
}

test "MySQL metrics include zero-call groups and distinguish overflow from a full group" {
    var counters: Counters = .{};
    for ([_]usize{ 0, 1, 64, 65, 70 }) |calls| {
        var group: Group = .{};
        group.control(.begin);
        for (0..calls) |_| group.bind("INSERT INTO model_call(operation_id) VALUES(?1)", 1);
        group.sending(if (calls == 1) .with_writes else .separate);
        group.committed(&counters, 0);
    }
    try std.testing.expectEqual(5, counters.commits);
    try std.testing.expectEqual(1, counters.inline_commits);
    try std.testing.expectEqual(200, counters.calls);
    try std.testing.expectEqual(1, counters.groups[0]);
    try std.testing.expectEqual(1, counters.groups[64]);
    try std.testing.expectEqual(2, counters.groups[65]);
}

test "MySQL metrics count every model call a set insert adds" {
    var counters: Counters = .{};
    var group: Group = .{};
    group.control(.begin);
    group.bind("INSERT INTO model_call(operation_id) SELECT k.id FROM @rows(?1) k", 16);
    group.bind("INSERT INTO model_call_output(operation_id) SELECT k.id FROM @rows(?1) k", 16);
    group.committed(&counters, 0);
    try std.testing.expectEqual(16, counters.calls);
    try std.testing.expectEqual(1, counters.groups[16]);
}

test "MySQL metrics count only surviving model calls at confirmation across rollback and retry" {
    const call = "INSERT INTO model_call(operation_id) VALUES(?1)";
    for (std.enums.values(Group.Delivery)) |delivery| {
        for ([_]bool{ false, true }) |rollback| {
            for ([_]bool{ false, true }) |retry| {
                var counters: Counters = .{};
                var group: Group = .{};
                group.control(.begin);
                group.bind("INSERT INTO model_call_output(operation_id) VALUES(?1)", 1);
                group.bind("UPDATE model_call SET attempt_ordinal=2", 1);
                group.sending(delivery);
                group.committed(&counters, 0);
                if (retry) {
                    group.control(.begin);
                    group.bind(call, 1);
                    group.sending(.with_writes);
                    group.control(.rollback);
                }
                group.control(.begin);
                group.bind(call, 1);
                group.control(.savepoint);
                group.bind(call, 1);
                group.control(.release);
                group.control(.savepoint);
                group.bind(call, 1);
                group.control(if (rollback) .rollback_to else .release);
                group.sending(delivery);
                try std.testing.expectEqual(1, counters.commits);
                try std.testing.expectEqual(0, counters.calls);
                group.committed(&counters, 0);
                const calls: usize = if (rollback) 2 else 3;
                try std.testing.expectEqual(2, counters.commits);
                try std.testing.expectEqual(calls, counters.calls);
                try std.testing.expectEqual(1, counters.groups[0]);
                try std.testing.expectEqual(1, counters.groups[calls]);
                try std.testing.expectEqual(@as(u64, if (delivery == .with_writes) 2 else 0), counters.inline_commits);
            }
        }
    }
}

test "MySQL metrics count one cause per confirmation independently of inline delivery" {
    var counters: Counters = .{};
    var group: Group = .{};
    for (std.enums.values(Cause)) |cause| {
        for (std.enums.values(Group.Delivery)) |delivery| {
            group.control(.begin);
            group.cause = cause;
            group.sending(delivery);
            group.committed(&counters, 0);
        }
        try std.testing.expectEqual(2, counters.causes[@backingInt(cause)]);
    }
    try std.testing.expectEqual(counters.causes.len, counters.inline_commits);
    try std.testing.expectEqual(2 * counters.causes.len, counters.commits);
}

test "MySQL metrics bucket a hold by its microseconds and saturate the last bucket" {
    var counters: Counters = .{};
    for ([_]u64{ 0, 999, 1000, 2999, 3000 }) |ns| counters.held(ns);
    try std.testing.expectEqual(2, counters.holds[0]);
    try std.testing.expectEqual(2, counters.holds[1]);
    try std.testing.expectEqual(1, counters.holds[2]);
    counters.held(std.math.maxInt(u64));
    try std.testing.expectEqual(1, counters.holds[hold_buckets - 1]);
}

test "MySQL metrics hold a commit group from its BEGIN to its commit" {
    var counters: Counters = .{};
    var group: Group = .{};
    group.control(.begin);
    group.begun_ns = 1_000;
    group.committed(&counters, 1_000 + 3_000);
    group.committed(&counters, 5);
    try std.testing.expectEqual(2, counters.commits);
    try std.testing.expectEqual(1, counters.holds[2]);
    var total: u64 = 0;
    for (counters.holds) |count| total += count;
    try std.testing.expectEqual(1, total);
}

test "MySQL metrics add the wait a transition spends on the wire to its slot and sample the lane" {
    var counters: Counters = .{};
    counters.ran("Admit", 1, 40);
    counters.ranCohort("Admit", 2, 1, 60);
    try std.testing.expectEqual(100, counters.transitions[0].wait_ns);
    counters.round_trips = 3;
    counters.wait_ns = 7;
    const sampled = counters.sample();
    try std.testing.expectEqual(3, sampled.trips);
    try std.testing.expectEqual(7, sampled.wait_ns);
}

test "MySQL metrics lay out version 9 as the counted words of its fields" {
    const transition_words = name_bytes / 8 + 3 + 2 * width_buckets + 1;
    const words = 7 + 66 + std.enums.values(Cause).len + 3 + std.enums.values(Width).len * width_buckets + transition_slots * transition_words + 7 + 3 + hold_buckets + 2 * set_buckets + 7;
    try std.testing.expectEqual(transition_words * 8, @sizeOf(Transition));
    try std.testing.expectEqual(words * 8, @sizeOf(Counters));
}

test "MySQL metrics bucket a set by its width and sum shared waits over the lanes they cover" {
    const drives = [_]struct { width: usize, wall_ns: u64, bucket: usize }{
        .{ .width = 0, .wall_ns = 5, .bucket = 0 },
        .{ .width = 2, .wall_ns = 7, .bucket = 2 },
        .{ .width = 16, .wall_ns = 11, .bucket = 16 },
        .{ .width = 40, .wall_ns = 13, .bucket = 16 },
    };
    for (drives) |drive| {
        var sets: Sets = .{};
        sets.drove(drive.width, drive.wall_ns);
        for (0..set_buckets) |at| {
            try std.testing.expectEqual(@as(u64, if (at == drive.bucket) 1 else 0), sets.widths[at]);
            try std.testing.expectEqual(@as(u64, if (at == drive.bucket) drive.wall_ns else 0), sets.wall_ns[at]);
        }
    }
    var sets: Sets = .{};
    sets.waitedTogether(2, 100);
    sets.waitedTogether(5, 30);
    try std.testing.expectEqual(2, sets.shared_waits);
    try std.testing.expectEqual(130, sets.shared_wait_ns);
    try std.testing.expectEqual(350, sets.shared_lane_ns);
}
