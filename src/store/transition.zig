const std = @import("std");
const builtin = @import("builtin");
const round_order = @import("round_order.zig");
const store_core = @import("Store.zig");
const store_access = @import("access.zig");
const Store = store_core.Store;
const Faults = store_core.Faults;
const rsql = @import("rsql.zig");
const metrics = @import("engine/mysql_metrics.zig");

pub const Kind = round_order.Kind;
pub const Path = store_access.Path;
pub const Commit = round_order.Commit;

pub const Pass = enum {
    ordinary,
    wide,
};

pub fn rounds(comptime spec: anytype) type {
    const names = @typeInfo(@TypeOf(spec)).@"struct".field_names;
    var values: [names.len]u8 = undefined;
    var declared_kinds: [names.len]Kind = undefined;
    var Named: type = error{};
    for (&values, names, 0..) |*value, name, i| {
        value.* = i;
        const round = @field(spec, name);
        const declared: Kind = round[0];
        declared_kinds[i] = declared;
        if (round.len >= 2) Named = Named || @TypeOf(round[1]);
        if (round.len == 3) for (round[2]) |pair| {
            Named = Named || @TypeOf(pair[1]);
        };
    }
    const Tags = if (names.len == 0) @Enum(noreturn, .exhaustive, &.{}, &.{}) else @Enum(u8, .exhaustive, names, &values);
    const always_rounds = round_order.budget(&declared_kinds, .none);
    const all_kinds = declared_kinds;
    const FailedError = Named;
    return struct {
        pub const At = Tags;
        pub const Error = FailedError;
        pub const always = always_rounds;
        pub const kinds = all_kinds;

        pub fn kind(at: At) Kind {
            return switch (at) {
                inline else => |tag| @field(spec, @tagName(tag))[0],
            };
        }

        pub fn failed(at: At, access: anytype) ?Error {
            return switch (at) {
                inline else => |tag| {
                    const round = @field(spec, @tagName(tag));
                    if (round.len == 3) if (store_access.failedName(access, round[2])) |name| return name;
                    return if (round.len >= 2) round[1] else null;
                },
            };
        }

        pub fn follows(last: ?At, next: At) bool {
            return round_order.follows(&kinds, if (last) |before| @backingInt(before) else null, @backingInt(next));
        }
    };
}

pub fn Next(comptime T: type) type {
    return NextOf(T.rounds.At, T.commit, T.Result);
}

fn NextOf(comptime At: type, comptime commit: Commit, comptime Result: type) type {
    return union(enum) {
        round: At,
        commit: if (commit == .none) noreturn else void,
        done: Result,
    };
}

pub fn Round(comptime T: type) type {
    return RoundOf(T.rounds, T.commit, GuardsOf(T), beginIndex(T), passOf(T), pathOf(T));
}

fn RoundOf(comptime R: type, comptime commit: Commit, comptime Guards: type, comptime begin: ?u8, comptime pass: Pass, comptime path: store_access.Path) type {
    return struct {
        const Self = @This();
        core: *anyopaque,

        fn get(r: *Self) *Core(R, commit, Guards, begin, pass, path) {
            return @ptrCast(@alignCast(r.core));
        }

        fn writes(comptime what: []const u8) void {
            if (commit == .none) @compileError("a transition that commits nothing " ++ what);
        }

        fn transacts(comptime what: []const u8) void {
            if (commit != .transaction) @compileError("only a transaction " ++ what);
        }

        pub fn read(r: *Self, comptime S: type, args: S.Args, destination: *S.Result) void {
            const core = r.get();
            if (core.inside()) core.writer.read(S, args, destination) else core.reader.read(S, args, destination);
        }

        pub fn readInto(r: *Self, comptime S: type, args: S.Args, row: *S.Row, found: *store_access.Found) void {
            const core = r.get();
            if (core.inside()) core.writer.readInto(S, args, row, found) else core.reader.readInto(S, args, row, found);
        }

        pub fn readEach(r: *Self, comptime S: type, args: S.Args, limit: u64, visitor: anytype) void {
            const core = r.get();
            if (core.inside()) core.writer.readEach(S, args, limit, visitor) else core.reader.readEach(S, args, limit, visitor);
        }

        pub fn readEachFrom(r: *Self, comptime S: type, args: *const S.Args, limit: u64, visitor: anytype) void {
            const core = r.get();
            if (core.inside()) core.writer.readEachFrom(S, args, limit, visitor) else core.reader.readEachFrom(S, args, limit, visitor);
        }

        pub fn write(r: *Self, comptime S: type, args: S.Args) void {
            writes("queues no write: " ++ S.sql);
            r.get().writer.write(S, args);
        }

        pub fn registerCorpusPublication(r: *Self, session: []const u8, position: u64, search_kind: @import("../session_search.zig").Kind) !void {
            transacts("registers search publications");
            const writer = &r.get().writer;
            if (writer.transactionOpen()) try writer.store.registerCorpusPublication(session, position, search_kind);
        }

        pub fn noteAppCallWaits(r: *Self) void {
            r.get().writer.store.noteAppCallWaits();
        }

        pub fn obligationsChanged(r: *Self, head: rsql.SessionHead) void {
            transacts("changes obligations");
            r.get().writer.obligationsChanged(head);
        }

        pub fn readRaw(r: *Self, content_id: u64, offset: u64, destination: []u8) error{}!void {
            const core = r.get();
            if (core.raw != null) @panic("a raw round reads one window");
            core.raw = .{ .content_id = content_id, .offset = offset, .destination = destination };
        }

        pub fn writeCount(r: *Self, comptime S: type, args: S.Args, rows: u64) void {
            writes("queues no write: " ++ S.sql);
            r.get().writer.writeCount(S, args, rows);
        }

        pub fn positions(r: *Self, head: rsql.SessionHead) error{TooManyPositionClaims}!*store_access.Positions {
            transacts("claims positions");
            return r.get().writer.positions(head);
        }

        pub fn stopped(r: *Self, head: rsql.SessionHead) void {
            transacts("marks a stop");
            r.get().writer.stopped(head);
        }

        pub fn created(r: *Self, head: rsql.SessionHead, state: @import("../session_state.zig").State) void {
            transacts("creates a Session");
            r.get().writer.created(head, state);
        }

        pub fn second(r: *Self) !u64 {
            transacts("reads the transaction second");
            return r.get().writer.second();
        }

        pub fn identity(r: *Self, comptime column: store_core.Identity) !u64 {
            transacts("takes identities");
            return r.get().writer.identity(column);
        }

        pub fn writeContent(r: *Self, content_id: u64, bytes: []const u8) void {
            transacts("writes content");
            r.get().writer.writeContent(content_id, bytes);
        }

        pub fn insertedContent(r: *Self, digest: *const [32]u8, length: u64, private: bool) ?u64 {
            transacts("inserts content");
            return r.get().writer.insertedContent(digest, length, private);
        }

        pub fn recordInserted(r: *Self, digest: *const [32]u8, length: u64, private: bool, content_id: u64) void {
            transacts("inserts content");
            r.get().writer.recordInserted(digest, length, private, content_id);
        }

        pub fn recordContentRow(r: *Self, content_id: u64) void {
            transacts("inserts content");
            r.get().writer.recordContentRow(content_id);
        }

        pub fn pendContentRow(r: *Self, row: *const store_access.ContentRow) bool {
            transacts("inserts content");
            return r.get().writer.pendContentRow(row);
        }

        pub fn contentSink(r: *Self, content_id: u64, length: u64) !store_access.ContentSink {
            transacts("streams content");
            return r.get().writer.contentSink(content_id, length);
        }

        pub fn declarationArena(r: *Self) std.mem.Allocator {
            transacts("reads the declaration arena");
            return r.get().writer.store.declarationArena();
        }

        pub fn resetDeclarations(r: *Self) void {
            transacts("resets the declaration arena");
            r.get().writer.store.resetDeclarations();
        }

        pub fn configuring(r: *Self) @typeInfo(@TypeOf(Store.configuring)).@"fn".return_type.? {
            transacts("leases the configuring scratch");
            return r.get().writer.store.configuring();
        }

        pub fn attemptTimings(r: *Self, operation: u64) @import("../model_timing.zig").Values {
            writes("ends no Attempt");
            return r.get().writer.attemptTimings(operation);
        }

        pub fn transactionOpen(r: *Self) bool {
            transacts("opens a transaction");
            return r.get().writer.transactionOpen();
        }

        pub fn faults(r: *Self) Faults {
            return r.get().faults;
        }
    };
}

fn beginIndex(comptime T: type) ?u8 {
    const at: T.rounds.At = T.begin orelse return null;
    return @backingInt(at);
}

fn passOf(comptime T: type) Pass {
    return if (@hasDecl(T, "pass")) T.pass else .ordinary;
}

fn pathOf(comptime T: type) store_access.Path {
    return if (@hasDecl(T, "path")) T.path else .loop;
}

fn GuardsOf(comptime T: type) type {
    return if (T.commit == .none) error{} else T.Guards;
}

fn CoreFor(comptime T: type) type {
    return Core(T.rounds, T.commit, GuardsOf(T), beginIndex(T), passOf(T), pathOf(T));
}

fn Core(comptime R: type, comptime commit: Commit, comptime Guards: type, comptime begin: ?u8, comptime pass: Pass, comptime path: store_access.Path) type {
    const reads_outside = (begin orelse 1) > 0;
    return struct {
        const Self = @This();
        reader: if (reads_outside) *store_access.AccessOn(path, .read, error{}) else void,
        writer: switch (commit) {
            .none => void,
            .transaction => store_access.AccessOn(path, if (pass == .wide) .settlement else .write, Guards),
            .single => store_access.AccessOn(path, .single, Guards),
        },
        faults: Faults,
        last: ?R.At = null,
        raw: ?struct { content_id: u64, offset: u64, destination: []u8 } = null,

        fn opened(core: *const Self) bool {
            return round_order.opened(begin, if (core.last) |last| @backingInt(last) else null);
        }

        inline fn inside(core: *const Self) bool {
            return round_order.inside(commit, begin, if (core.last) |last| @backingInt(last) else null);
        }
    };
}

fn check(comptime T: type) void {
    const commits: comptime_int = @intFromBool(T.commit != .none);
    if (T.round_budget != round_order.budget(&T.rounds.kinds, T.commit)) @compileError(std.fmt.comptimePrint(
        "{s}.round_budget is {d}, but it declares {d} .always rounds and {d} commit",
        .{ @typeName(T), T.round_budget, T.rounds.always, commits },
    ));
    if (@sizeOf(T) > 1024) @compileError(std.fmt.comptimePrint(
        "{s} is {d} bytes; a transition value holds at most 1 KiB",
        .{ @typeName(T), @sizeOf(T) },
    ));
    if (passOf(T) == .wide and T.commit != .transaction) @compileError(@typeName(T) ++ ": only a transaction steps a wide pass");
    if (beginIndex(T)) |begin| {
        if (T.commit == .none) @compileError(@typeName(T) ++ " opens a transaction but commits nothing");
        for (0..begin) |i| if (T.rounds.kind(@fromBackingInt(@intCast(i))) != .always)
            @compileError(@typeName(T) ++ ": every round before begin is .always");
    }
    if (T.commit != .none) outer: for (@typeInfo(T.Declined).error_set.error_names.?) |name| {
        for (@typeInfo(T.Guards).error_set.error_names.?) |guard| if (std.mem.eql(u8, name, guard)) continue :outer;
        @compileError(@typeName(T) ++ " declines error." ++ name ++ ", which none of its Guards reports");
    };
}

pub noinline fn run(entry: *const store_core.Entry, comptime T: type, t: *T, faults: Faults) !T.Result {
    comptime check(T);
    const trips = if (comptime store_core.metrics_enabled) entry.store.metricTrips() else {};
    defer if (comptime store_core.metrics_enabled) entry.store.noteTransition(comptime metrics.transitionName(T), trips);
    const State = CoreFor(T);
    var core: State = undefined;
    var reader: if (@FieldType(State, "reader") != void) @typeInfo(@FieldType(State, "reader")).pointer.child else void = undefined;
    if (@FieldType(State, "reader") != void) core.reader = &reader;
    core.faults = faults;
    core.last = null;
    core.raw = null;
    if (@FieldType(State, "reader") != void) core.reader.init(entry);
    if (T.commit != .none) core.writer.init(entry);
    if (@FieldType(State, "reader") != void and T.commit != .none) core.reader.readHeadsFor(&core.writer);
    defer if (@FieldType(State, "reader") != void) core.reader.deinit();
    defer if (T.commit != .none) core.writer.deinit();
    const result = drive(T, t, &core);
    if (comptime @hasDecl(T, "failed")) if (result) |_| {} else |_| T.failed(t);
    if (T.commit != .none) return core.writer.end(core.faults, result) else return result;
}

fn drive(comptime T: type, t: *T, core: *CoreFor(T)) !T.Result {
    var round: Round(T) = .{ .core = core };
    while (true) switch (try T.step(t, &round, core.last)) {
        .round => |at| try runRound(T, core, at),
        .commit => if (T.commit == .none) unreachable else switch (round_order.ending(T.commit, .commit, .none)) {
            .commit => return commitRun(T, t, core, null),
            else => unreachable,
        },
        .done => |result| {
            if (comptime round_order.ending(T.commit, .done, .none) == .abandon_then_answer) try core.writer.abandon(core.faults);
            return result;
        },
    };
}

noinline fn runRound(comptime T: type, core: *CoreFor(T), at: T.rounds.At) !void {
    if (builtin.is_test and !T.rounds.follows(core.last, at)) std.debug.panic(
        "{s} asked for round {s} after {s}: rounds run in declared order, and only a .paged one repeats",
        .{ @typeName(T), @tagName(at), if (core.last) |before| @tagName(before) else "none" },
    );
    const begin = comptime beginIndex(T);
    const inside = if (begin) |first| @backingInt(at) >= first else false;
    std.debug.assert(inside == core.opened());
    if (T.rounds.kind(at) == .raw) {
        const window = core.raw orelse @panic("a raw round reads the window Round.readRaw asked for");
        core.raw = null;
        if (@FieldType(CoreFor(T), "reader") != void and !inside) {
            core.reader.readRaw(window.content_id, window.offset, window.destination) catch |err| return named(T, at, err, core.reader);
        } else if (T.commit != .none) {
            core.writer.readRaw(window.content_id, window.offset, window.destination) catch |err| return named(T, at, err, &core.writer);
        } else unreachable;
    } else if (core.raw != null) {
        @panic("a window Round.readRaw asked for is read only by a .raw round");
    } else if (@FieldType(CoreFor(T), "reader") != void and !inside) {
        if (T.commit != .none) std.debug.assert(core.writer.queued == 0);
        core.reader.run() catch |err| return named(T, at, err, core.reader);
    } else {
        core.writer.run() catch |err| return named(T, at, err, &core.writer);
    }
    core.last = at;
}

noinline fn commitRun(comptime T: type, t: *T, core: *CoreFor(T), carry: ?*store_access.Carry) !T.Result {
    if (@FieldType(CoreFor(T), "reader") != void) std.debug.assert(core.reader.queued == 0);
    std.debug.assert(core.raw == null);
    const follow = if (comptime @hasDecl(T, "follow")) T.follow(t) else @as(?*store_access.Unfollowed, null);
    const committing = core.writer.commitCarrying(follow, carry);
    committing catch |err| {
        const declined: ?T.Declined = if (comptime @typeInfo(T.Declined).error_set.error_names.?.len != 0)
            declinedBy(T, err)
        else
            null;
        switch (round_order.ending(T.commit, .commit, if (declined != null) .declined else .other)) {
            .declined_abandon_then_answer => if (comptime @typeInfo(T.Declined).error_set.error_names.?.len != 0) {
                if (carry) |c| c.carried = false;
                try core.writer.abandon(core.faults);
                return T.declined(t, declined.?);
            } else unreachable,
            .fail => return err,
            else => unreachable,
        }
    };
    if (comptime @hasDecl(T, "announced")) if (T.announced(t)) |announcement| store_core.announce(core.writer.store, announcement);
    return T.committed(t);
}

fn named(comptime T: type, at: T.rounds.At, err: anytype, access: anytype) (@TypeOf(err) || T.rounds.Error) {
    if (err == error.StatementFailed) if (T.rounds.failed(at, access)) |failed| return failed;
    return err;
}

fn declinedBy(comptime T: type, err: anyerror) ?T.Declined {
    const names = @typeInfo(T.Declined).error_set.error_names orelse return null;
    inline for (names) |name| if (err == @field(anyerror, name)) return @errorCast(err);
    return null;
}

pub fn apply(self: *Store, comptime T: type, input: T.Input, faults: Faults) !T.Result {
    const entry = try store_core.enter(self, .fromControl(faults.control_trace));
    defer entry.release();
    var t: T = .{ .input = input };
    defer if (comptime @hasDecl(T, "deinit")) t.deinit();
    return entry.finishTransaction(T.Ordinary, faults, run(&entry, T, &t, faults));
}

pub fn Chained(comptime A: type, comptime B: type) type {
    return struct { settled: A.Result, then: ?(anyerror!B.Result) };
}

fn checkChain(comptime A: type, comptime B: type) void {
    if (A.commit != .transaction or B.commit != .transaction) @compileError("a chain runs two transactions");
    const first = beginIndex(B) orelse @compileError(@typeName(B) ++ ": a chained phase opens with a read round outside its transaction");
    if (first == 0 or B.rounds.kinds[0] != .always) @compileError(@typeName(B) ++ ": a chained phase opens with an .always read round outside its transaction");
    if (!@hasDecl(A, "handOff")) @compileError(@typeName(A) ++ " says with handOff(*A, *B) whether its committed writes hand off to " ++ @typeName(B));
}

pub noinline fn runChained(entry: *const store_core.Entry, comptime A: type, a: *A, comptime B: type, b: *B, faults: Faults) !Chained(A, B) {
    comptime check(A);
    comptime check(B);
    comptime checkChain(A, B);
    const State = CoreFor(A);
    var core: State = undefined;
    var reader: if (@FieldType(State, "reader") != void) @typeInfo(@FieldType(State, "reader")).pointer.child else void = undefined;
    if (@FieldType(State, "reader") != void) core.reader = &reader;
    core.faults = faults;
    core.last = null;
    core.raw = null;
    if (@FieldType(State, "reader") != void) core.reader.init(entry);
    core.writer.init(entry);
    if (@FieldType(State, "reader") != void) core.reader.readHeadsFor(&core.writer);
    defer if (@FieldType(State, "reader") != void) core.reader.deinit();
    defer core.writer.deinit();
    var link: Link(B) = undefined;
    link.open(entry, b, faults);
    defer link.close();
    const driven = driveHanding(A, a, &core, B, &link);
    if (comptime @hasDecl(A, "failed")) if (driven) |_| {} else |_| A.failed(a);
    const settled = try core.writer.end(core.faults, driven);
    return .{ .settled = settled, .then = if (link.handed) link.finish() else null };
}

fn driveHanding(comptime A: type, a: *A, core: *CoreFor(A), comptime B: type, link: *Link(B)) !A.Result {
    var round: Round(A) = .{ .core = core };
    while (true) switch (try A.step(a, &round, core.last)) {
        .round => |at| try runRound(A, core, at),
        .commit => {
            if (!A.handOff(a, link.b)) return commitRun(A, a, core, null);
            link.handed = true;
            var carry = link.carry();
            const batches = core.writer.store.engine.batches();
            const settled = commitRun(A, a, core, if (batches) &carry else null);
            link.carried = carry.carried;
            if (settled) |_| {} else |_| link.handed = false;
            return settled;
        },
        .done => |result| {
            if (comptime round_order.ending(A.commit, .done, .none) == .abandon_then_answer) try core.writer.abandon(core.faults);
            return result;
        },
    };
}

fn Link(comptime B: type) type {
    return struct {
        const Self = @This();
        const State = CoreFor(B);

        b: *B,
        core: State,
        reader: @typeInfo(@FieldType(State, "reader")).pointer.child,
        handed: bool,
        asked_first: bool,
        carried: bool,
        asked: anyerror!Next(B),
        read: anyerror!void,

        fn open(link: *Self, entry: *const store_core.Entry, b: *B, faults: Faults) void {
            link.b = b;
            link.handed = false;
            link.asked_first = false;
            link.carried = false;
            link.asked = error.StatementFailed;
            link.read = error.StatementFailed;
            link.core.faults = faults;
            link.core.last = null;
            link.core.raw = null;
            link.core.reader = &link.reader;
            link.reader.init(entry);
            link.core.writer = .openKeepingHeads(entry);
            link.reader.readHeadsFor(&link.core.writer);
        }

        fn close(link: *Self) void {
            link.reader.deinit();
            if (link.core.writer.queued != 0 or link.core.writer.phase == .opened) link.core.writer.deinit();
        }

        fn carry(link: *Self) store_access.Carry {
            return .{ .context = link, .queue = queue, .step = stepCarried };
        }

        fn queue(context: *anyopaque) bool {
            const link: *Self = @ptrCast(@alignCast(context));
            var round: Round(B) = .{ .core = &link.core };
            link.asked_first = true;
            link.asked = B.step(link.b, &round, null);
            const next = link.asked catch null;
            const queued = if (next) |asked| asked == .round else false;
            if (!queued and link.reader.queued != 0) @panic("a chained phase queues its first round only when it asks for it");
            return queued;
        }

        fn stepCarried(context: *anyopaque) bool {
            const link: *Self = @ptrCast(@alignCast(context));
            link.read = link.reader.stepCarried();
            return if (link.read) |_| true else |_| false;
        }

        fn finish(link: *Self) anyerror!B.Result {
            const result = link.drive();
            if (comptime @hasDecl(B, "failed")) if (result) |_| {} else |_| B.failed(link.b);
            return link.core.writer.end(link.core.faults, result);
        }

        fn drive(link: *Self) anyerror!B.Result {
            if (!link.asked_first) return transition_drive(B, link.b, &link.core);
            switch (try link.asked) {
                .round => |at| {
                    std.debug.assert(link.carried);
                    link.read catch |err| return named(B, at, err, link.core.reader);
                    link.core.last = at;
                    return transition_drive(B, link.b, &link.core);
                },
                .done => |result| {
                    if (comptime round_order.ending(B.commit, .done, .none) == .abandon_then_answer) try link.core.writer.abandon(link.core.faults);
                    return result;
                },
                .commit => unreachable,
            }
        }
    };
}

const transition_drive = drive;

pub const cohort_max = @import("build_options").cohort_width;
comptime {
    if (cohort_max == 0 or cohort_max > rsql.HeadsRead.capacity) @compileError("a cohort holds 1 to rsql.HeadsRead.capacity members");
}

pub const Selection = struct {
    indices: [rsql.HeadsRead.capacity]usize = undefined,
    len: usize = 0,

    pub fn slice(self: *const Selection) []const usize {
        return self.indices[0..self.len];
    }
};

pub fn form(ready: anytype, cap: usize, credit: usize) Selection {
    var selected: Selection = .{};
    const limit = @min(cap, credit, selected.indices.len);
    next: for (ready, 0..) |key, i| {
        if (selected.len == limit) break;
        for (ready[0..i]) |earlier| if (std.mem.eql(u8, &key.session, &earlier.session)) continue :next;
        selected.indices[selected.len] = i;
        selected.len += 1;
    }
    return selected;
}

pub fn Matching(comptime Row: type) type {
    return struct {
        rows: []const Row,
        id: u64,
        at: usize = 0,

        pub fn next(m: *@This()) ?*const Row {
            while (m.at < m.rows.len) {
                m.at += 1;
                if (m.rows[m.at - 1].id == m.id) return &m.rows[m.at - 1];
            }
            return null;
        }
    };
}

fn PlanReader(comptime T: type) type {
    return struct {
        found: []?T.Read.Row,
        inputs: []const T.Input,
        decoded: T.Read.Row = undefined,
        invalid: bool = false,

        pub fn visit(reader: *@This(), row: *T.Read.Row) bool {
            for (reader.inputs, 0..) |input, i| {
                if (input.id != row.id or !std.mem.eql(u8, &row.head.ref, &input.session)) continue;
                if (reader.found[i] != null) break;
                reader.found[i] = row.*;
                if (@hasDecl(T, "ReadBuffer")) T.retain(&reader.found[i].?, input);
                return true;
            }
            reader.invalid = true;
            return false;
        }
    };
}

pub fn WriteRows(comptime statements: anytype) type {
    var types: [statements.len]type = undefined;
    for (statements, &types) |S, *Row| Row.* = if (store_access.HeadChange.isStatement(S)) ?store_access.HeadChange else ?S.Args.Row;
    return @Tuple(&types);
}

pub fn Plan(comptime T: type) type {
    const lookups = if (@hasDecl(T, "lookups")) T.lookups else .{};
    const Head = store_access.HeadChange;
    const moves = comptime blk: {
        @setEvalBranchQuota(2_000_000);
        var changes = false;
        var reconciles = false;
        for (T.writes) |S| {
            if (S == Head.AdmissionStatement) reconciles = true;
            if (@import("domain/session_obligation.zig").moves(S.sql)) changes = true;
        }
        if (changes and !reconciles) @compileError("a plan cannot write an obligation input without reconciling Session obligations");
        break :blk changes;
    };
    comptime {
        @setEvalBranchQuota(10_000_000);
        const writes = T.writes ++ if (moves) .{Head.ObligationStatement} else .{};
        rsql.checkPlanRead(T.Read, writes);
        for (lookups) |S| rsql.checkPlanRead(S, writes);
    }
    return struct {
        const Self = @This();
        const Guards = error{SetCountMiss} || if (@hasDecl(T, "Guards")) T.Guards else error{};
        const Writer = store_access.AccessOn(pathOf(T), .write, Guards);
        const Deferred = if (@hasDecl(T, "Deferred")) T.Deferred else noreturn;
        pub const Decision = union(enum) { proceed: T.Values, declined, gone, failed: T.Failure, deferred: Deferred };
        pub const Answer = struct {
            verdict: union(enum) { committed: T.Result, declined, gone, deferred: Deferred, failed: (T.Failure || Guards || error{ InvalidSession, StatementFailed, TooManyLookupKeys }) },
            effect: ?T.Effect = null,
        };
        pub const Options = struct {
            first_read: ?*const T.Read.Row = null,
            cap: usize = cohort_max,
            credit: usize = cohort_max,
            before_commit: ?anyerror = null,
            faults: Faults = .{},
            testing: if (builtin.is_test) ?struct {
                context: *anyopaque,
                afterRead: *const fn (*anyopaque, []const T.Input) anyerror!void,
            } else void = if (builtin.is_test) null else {},
        };

        inputs: [rsql.HeadsRead.capacity]T.Input,
        found: [rsql.HeadsRead.capacity]?T.Read.Row,
        buffer: if (@hasDecl(T, "ReadBuffer")) T.ReadBuffer else void,
        lookup_rows: LookupRows,
        answers: [rsql.HeadsRead.capacity]Answer,
        lists: Lists,
        obligations: if (moves) Head.ObligationStatement.Args.Buffer else void,

        const Lists = blk: {
            var types: [T.writes.len]type = undefined;
            for (T.writes, &types) |S, *List| List.* = S.Args.Buffer;
            break :blk @Tuple(&types);
        };
        pub const LookupKeys = blk: {
            var types: [lookups.len]type = undefined;
            for (lookups, &types) |S, *Keys| Keys.* = S.Args.Buffer;
            break :blk @Tuple(&types);
        };
        const LookupRows = blk: {
            var types: [lookups.len]type = undefined;
            for (lookups, &types) |S, *Rows| Rows.* = S.Result;
            break :blk @Tuple(&types);
        };
        pub const Matches = blk: {
            var types: [lookups.len]type = undefined;
            for (lookups, &types) |S, *Match| Match.* = Matching(S.Row);
            break :blk @Tuple(&types);
        };
        pub const Writes = WriteRows(T.writes);

        fn read(plan: *Self, entry: *const store_core.Entry, inputs: []const T.Input, writer: *Writer) !void {
            var keys: T.Read.Args.Buffer = .{};
            var lookup_keys: LookupKeys = undefined;
            inline for (0..lookups.len) |k| lookup_keys[k] = .{};
            for (inputs, 0..) |input, i| {
                plan.answers[i] = .{ .verdict = .gone };
                if (!@import("../session_id.zig").valid(&input.session)) {
                    plan.answers[i].verdict = .{ .failed = error.InvalidSession };
                    continue;
                }
                var key: T.Read.Args.Row = undefined;
                inline for (comptime std.meta.fieldNames(T.Read.Args.Row)) |name| {
                    @field(key, name) = @field(input, name);
                }
                keys.add(key);
                if (lookups.len != 0) T.lookupKeys(&input, &lookup_keys);
            }
            if (keys.count == 0) return;
            var reader = store_access.AccessOn(pathOf(T), .read, error{}).open(entry);
            defer reader.deinit();
            reader.readHeadsFor(writer);
            var rows: PlanReader(T) = .{ .found = plan.found[0..inputs.len], .inputs = inputs };
            if (@hasDecl(T, "ReadBuffer")) T.decodeInto(&rows.decoded, &plan.buffer);
            reader.readEach(T.Read, keys.args(), inputs.len + 1, &rows);
            inline for (lookups, 0..) |S, k| {
                plan.lookup_rows[k] = .{};
                if (lookup_keys[k].count != 0) reader.read(S, lookup_keys[k].args(), &plan.lookup_rows[k]);
            }
            try reader.run();
            if (rows.invalid) return error.CorruptStore;
            inline for (0..lookups.len) |k| for (plan.lookup_rows[k].slice()) |row| {
                for (inputs) |input| {
                    if (input.id == row.id) break;
                } else return error.CorruptStore;
            };
        }

        fn stage(plan: *Self, entry: *const store_core.Entry, inputs: []const T.Input, options: Options, writer: *Writer) !bool {
            if (options.first_read) |row| {
                std.debug.assert(inputs.len == 1 and row.id == inputs[0].id and std.mem.eql(u8, &row.head.ref, &inputs[0].session));
                plan.found[0] = row.*;
                plan.answers[0] = .{ .verdict = .gone };
            } else try plan.read(entry, inputs, writer);
            if (builtin.is_test) if (options.testing) |hook| try hook.afterRead(hook.context, inputs);
            var counts: [T.writes.len]u64 = @splat(0);
            var unknown: std.StaticBitSet(rsql.HeadsRead.capacity) = .empty;
            if (moves) plan.obligations = .{};
            for (inputs, 0..) |input, i| {
                const answer = &plan.answers[i];
                const row = if (plan.found[i]) |*found| found else continue;
                const head = writer.heads_read.?.find(&row.head.ref);
                const decision = if (lookups.len == 0) T.decide(row, input, head) else T.decide(row, input, head, plan.matches(input.id));
                switch (decision) {
                    .gone => answer.* = .{ .verdict = .gone },
                    .declined => answer.* = .{ .verdict = .declined },
                    .deferred => |reason| if (Deferred != noreturn) {
                        answer.* = .{ .verdict = .{ .deferred = reason } };
                        if (i == 0) return false;
                    } else unreachable,
                    .failed => |err| answer.* = .{ .verdict = .{ .failed = err } },
                    .proceed => |decided| {
                        var values = decided;
                        if (comptime @hasField(T.Values, "contents")) try values.contents.save(writer);
                        var issued: T.Identities = undefined;
                        inline for (comptime std.meta.fieldNames(T.Identities)) |name| {
                            @field(issued, name) = if (@FieldType(T.Identities, name) == ?u64 and !T.needsIdentity(&values, name)) null else try writer.identity(@field(store_core.Identity, name));
                        }
                        entry.store.touchedSessions().touch(&row.head.ref, row.head.workspace_key.get());
                        const batch = if (@hasDecl(T, "collect")) try T.collect(&values, issued, head) else .{
                            .rows = T.rows(&values, issued),
                            .counts = @as([T.writes.len]u64, @splat(1)),
                            .result = T.result(values),
                            .effect = T.effect(input, issued),
                        };
                        var reconciled = false;
                        inline for (batch.rows, T.writes, 0..) |item, S, w| if (item) |value| {
                            counts[w] = try std.math.add(u64, counts[w], batch.counts[w]);
                            writer.stageRow(S, &plan.lists[w], value, batch.counts[w], inputs.len == 1);
                            if (comptime Head.isStatement(S)) {
                                if (moves) {
                                    writer.openedCall(value.opened_call);
                                    reconciled = true;
                                    switch (value.obligation()) {
                                        .unchanged => {},
                                        .changed => |change| plan.obligations.add(change),
                                        .unknown => unknown.set(i),
                                    }
                                }
                            }
                        };
                        if (moves and !reconciled) return error.CorruptStore;
                        answer.* = .{ .verdict = .{ .committed = batch.result }, .effect = batch.effect };
                    },
                }
            }
            inline for (T.writes, 0..) |S, w| {
                const list = &plan.lists[w];
                if (list.count != 0) {
                    if (comptime Head.isStatement(S)) writer.writeHeads(list) else writer.writeCount(S, list.args(), counts[w]);
                }
            }
            if (moves) {
                const list = &plan.obligations;
                if (list.count != 0) writer.writeCount(Head.ObligationStatement, list.args(), list.count);
                var it = unknown.iterator(.{});
                while (it.next()) |i| writer.obligationsChanged(plan.found[i].?.head);
            }
            if (writer.phase == .lazy) return false;
            try writer.stepQueued();
            if (options.before_commit) |fault| return fault;
            return true;
        }

        fn matches(plan: *const Self, id: u64) Matches {
            var found: Matches = undefined;
            inline for (0..lookups.len) |k| found[k] = .{ .rows = plan.lookup_rows[k].slice(), .id = id };
            return found;
        }

        fn fit(inputs: []const T.Input, formed: Selection) Selection {
            var used: [lookups.len]usize = @splat(0);
            var fitted: Selection = .{};
            for (formed.slice()) |index| {
                const counts: [lookups.len]usize = T.lookupCounts(&inputs[index]);
                inline for (lookups, 0..) |S, k| if (used[k] + counts[k] > S.Args.max) return fitted;
                inline for (0..lookups.len) |k| used[k] += counts[k];
                fitted.indices[fitted.len] = index;
                fitted.len += 1;
            }
            return fitted;
        }

        pub fn run(entry: *const store_core.Entry, inputs: []const T.Input, answers: []Answer, options: Options) !Selection {
            const cap = if (entry.runsAlone()) @min(options.cap, 1) else @min(options.cap, cohort_max);
            for ([_]usize{ cap, 1 }, 0..) |limit, attempt| {
                const formed = form(inputs, limit, options.credit);
                const selected = if (lookups.len == 0) formed else fit(inputs, formed);
                if (selected.len == 0) {
                    if (formed.len == 0) return formed;
                    answers[formed.indices[0]] = .{ .verdict = .{ .failed = error.TooManyLookupKeys } };
                    return .{ .indices = formed.indices, .len = 1 };
                }
                std.debug.assert(answers.len >= inputs.len);
                const trips = if (comptime store_core.metrics_enabled) entry.store.metricTrips() else {};
                defer if (comptime store_core.metrics_enabled) entry.store.noteCohort(comptime metrics.transitionName(T), selected.len, trips);
                const plan = entry.store.reportScratch(Self);
                for (selected.slice(), 0..) |index, i| plan.inputs[i] = inputs[index];
                @memset(plan.found[0..selected.len], null);
                inline for (0..T.writes.len) |w| plan.lists[w] = .{};
                var writer = if (attempt == 0 and options.first_read != null) Writer.openKeepingHeads(entry) else Writer.open(entry);
                var current = options;
                if (attempt != 0) current.first_read = null;
                defer writer.deinit();
                const save = plan.stage(entry, plan.inputs[0..selected.len], current, &writer) catch |err| {
                    try writer.abandon(options.faults);
                    if (err != error.StatementFailed and !store_core.Ordinary.contains(Guards, err)) return err;
                    if (attempt == 0) continue;
                    const answer = &answers[selected.indices[0]];
                    answer.* = .{ .verdict = .{ .failed = @errorCast(err) } };
                    if (@hasDecl(T, "refused")) answer.effect = T.refused(err, &plan.answers[0]);
                    return selected;
                };
                if (save) {
                    if (comptime @hasDecl(T, "follow")) {
                        const follow = T.follow(plan.inputs[0], &plan.answers[0]);
                        defer T.followed(follow, &plan.answers[0]);
                        try writer.end(options.faults, writer.commitFollowed(follow));
                    } else try writer.end(options.faults, writer.commit());
                }
                for (selected.slice(), 0..) |index, i| answers[index] = plan.answers[i];
                return selected;
            }
            unreachable;
        }
    };
}

pub fn applyGroup(self: *Store, comptime T: type, ready: []const T.Input, answers: []Plan(T).Answer, options: Plan(T).Options) !Selection {
    const entry = try store_core.enter(self, .fromControl(options.faults.control_trace));
    defer entry.release();
    return entry.finish(error{}, Plan(T).run(&entry, ready, answers, options));
}
