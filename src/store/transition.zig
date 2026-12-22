const std = @import("std");
const builtin = @import("builtin");
const round_order = @import("round_order.zig");
const store_core = @import("Store.zig");
const ReconcileSet = @import("domain/session_obligation.zig").ReconcileSet;
const store_access = @import("access.zig");
const Lane = store_core.Lane;
const ContentCopy = @import("domain/content.zig").ContentCopy;
const Faults = store_core.Faults;
const rsql = @import("rsql.zig");
const metrics = @import("engine/mysql_metrics.zig");
const engine = @import("engine.zig");
const creation = @import("domain/creation.zig");
const Queue = @import("queue.zig").Queue;

pub const Kind = round_order.Kind;
pub const Path = store_access.Path;
pub const Commit = round_order.Commit;
pub const Owner = store_access.Owner;
pub const Cohort = store_access.Unit.Cohort;

pub fn ownerOf(ref: []const u8) Owner {
    return if (ref.len == @sizeOf(store_access.Id)) .{ .session = ref[0..@sizeOf(store_access.Id)].* } else .host;
}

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

pub const Scan = enum { routed, opening };

pub fn Routed(comptime Result: type) type {
    return union(enum) { done: Result, routed: store_access.Id };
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
    return RoundOf(T.rounds, T.commit, GuardsOf(T), beginIndex(T), passOf(T), pathOf(T), if (@hasDecl(T, "scans_sessions")) T.scans_sessions else null);
}

fn RoundOf(comptime R: type, comptime commit: Commit, comptime Guards: type, comptime begin: ?u8, comptime pass: Pass, comptime path: store_access.Path, comptime scan: ?Scan) type {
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

        pub fn discovered(r: *Self, ref: *const store_access.Id) if (scan == .routed) ?store_access.Id else void {
            if (scan == null) @compileError("only a Session scan discovers members");
            const core = r.get();
            if (scan == .routed and !core.writer.lane.homes(ref)) {
                if (core.writer.queued != 0) @panic("a Session scan routes a Session before it writes");
                return ref.*;
            }
            core.writer.unit.on(.{ .discovered = ref });
            if (scan == .routed) return null;
        }

        pub fn rootReference(r: *Self, io: std.Io, out: *store_access.Id) !void {
            writes("draws no root reference");
            const lane = r.get().writer.lane;
            try creation.newHomedReference(io, out, lane.index, lane.count);
        }

        pub fn write(r: *Self, comptime S: type, args: S.Args) void {
            writes("queues no write: " ++ S.sql);
            r.get().writer.write(S, args);
        }

        pub fn registerCorpusPublication(r: *Self, session: []const u8, position: u64, search_kind: @import("../session_search.zig").Kind) !void {
            transacts("registers search publications");
            const writer = &r.get().writer;
            if (writer.transactionOpen()) try writer.lane.registerCorpusPublication(session, position, search_kind);
        }

        pub fn noteAppCallWaits(r: *Self) void {
            r.get().writer.lane.noteAppCallWaits();
        }

        pub fn obligationsChanged(r: *Self, head: rsql.SessionHead) void {
            transacts("changes obligations");
            r.get().writer.obligationsChanged(head);
        }

        pub fn reconcileEdges(r: *Self, keys: []const @import("../change_ring.zig").Id) !void {
            transacts("reconciles parent obligations");
            const core = r.get();
            std.debug.assert(core.edges == null and keys.len != 0);
            core.edges = .{};
            ReconcileSet.queueEdges(&core.writer, &core.edges.?, keys);
        }

        pub fn readRaw(r: *Self, content_id: u64, offset: u64, destination: []u8) error{}!void {
            const core = r.get();
            if (core.raw.destination != null) @panic("a raw round reads one window");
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

        pub fn activityPosition(r: *Self, head: rsql.SessionHead) !u64 {
            transacts("places Activity without changing obligations");
            return r.get().writer.activityPosition(head);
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

        pub fn contentSlot(r: *Self) u8 {
            const core = r.get();
            return if (core.inside()) core.writer.contentSlot() else core.reader.contentSlot();
        }

        pub fn contentCopies(r: *Self) u16 {
            const core = r.get();
            return if (core.inside()) core.writer.contentCopies() else core.reader.contentCopies();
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

        pub fn batchesContent(r: *Self) bool {
            transacts("streams content");
            return r.get().writer.lane.engine.batches();
        }

        pub fn contentCopy(r: *Self) !*ContentCopy {
            transacts("streams content");
            const core = r.get();
            if (core.copy) |copy| return copy;
            const copy = try std.heap.page_allocator.create(ContentCopy);
            copy.* = .{};
            core.copy = copy;
            return copy;
        }

        pub fn chunkFits(r: *Self, id: u64, index: u64, n: usize) !bool {
            transacts("streams content");
            return r.get().writer.chunkFits(id, index, n);
        }

        pub fn contentSink(r: *Self, content_id: u64, length: u64) !store_access.ContentSink {
            transacts("streams content");
            return r.get().writer.contentSink(content_id, length);
        }

        pub fn declarationArena(r: *Self) std.mem.Allocator {
            transacts("reads the declaration arena");
            return r.get().writer.lane.declarationArena();
        }

        pub fn resetDeclarations(r: *Self) void {
            transacts("resets the declaration arena");
            r.get().writer.lane.resetDeclarations();
        }

        pub fn configuring(r: *Self) @typeInfo(@TypeOf(Lane.configuring)).@"fn".return_type.? {
            transacts("leases the configuring scratch");
            return r.get().writer.lane.configuring();
        }

        pub fn settlementBatch(r: *Self) @typeInfo(@TypeOf(Lane.settlementBatch)).@"fn".return_type.? {
            transacts("leases the settlement scratch");
            return r.get().writer.lane.settlementBatch();
        }

        pub fn pendingLaunch(r: *Self, session: []const u8) ?@import("../attempt.zig").LaunchBinding {
            transacts("checks pending launch");
            return r.get().writer.lane.pendingLaunch(session);
        }

        pub fn canStartBash(r: *Self, capacity: @typeInfo(@TypeOf(Lane.canStartBash)).@"fn".param_types[1].?) bool {
            transacts("offers Bash");
            return r.get().writer.lane.canStartBash(capacity);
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
        const reads_raw = std.mem.findScalar(Kind, &R.kinds, .raw) != null;
        const pages = commit == .transaction and std.mem.findScalar(Kind, &R.kinds, .paged) != null;
        reader: if (reads_outside) *store_access.AccessOn(path, .read, error{}) else void,
        writer: switch (commit) {
            .none => void,
            .transaction => store_access.AccessOn(path, if (pass == .wide) .settlement else .write, Guards),
            .single => store_access.AccessOn(path, .single, Guards),
        },
        edges: if (commit == .transaction and store_core.Ordinary.contains(Guards, error.SetCountMiss)) ?ReconcileSet.Edges else void,
        faults: Faults,
        last: ?R.At = null,
        copy: if (pages) ?*ContentCopy else void,
        raw: if (reads_raw) struct { content_id: u64 = undefined, offset: u64 = undefined, destination: ?[]u8 = null } else void,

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

pub noinline fn run(entry: *const store_core.Entry, comptime T: type, t: *T, faults: Faults) Run(T).Error!T.Result {
    var resumable: Run(T) = undefined;
    resumable.start(entry, t, faults);
    defer resumable.deinit();
    return drive(Run(T).Error!T.Result, &resumable);
}

pub fn drive(comptime Outcome: type, resumable: anytype) Outcome {
    while (true) switch (resumable.advance()) {
        .pending => {
            if (builtin.is_test) Delay.note(@TypeOf(resumable.*));
            if (!resumable.answered()) resumable.awaitAnswer();
        },
        .done => |result| return result,
    };
}

pub const Delay = if (builtin.is_test) struct {
    remaining: u8 = 0,
    var turns = std.atomic.Value(u32).init(0);
    threadlocal var script: ?struct { driver: []const u8, polls: usize = 0 } = null;

    pub fn watch(comptime Driver: type) void {
        script = .{ .driver = @typeName(Driver) };
    }

    pub fn note(comptime Driver: type) void {
        if (script) |*expected| if (std.mem.eql(u8, expected.driver, @typeName(Driver))) {
            expected.polls += 1;
        };
    }

    pub fn stop() usize {
        defer script = null;
        return if (script) |expected| expected.polls else 0;
    }

    pub fn hold(d: *Delay) void {
        d.remaining = if (script != null) 3 else @intCast(turns.fetchAdd(1, .monotonic) % 4);
    }

    pub fn pending(d: *Delay) bool {
        if (d.remaining == 0) return false;
        d.remaining -= 1;
        return true;
    }
} else struct {
    pub inline fn hold(_: *Delay) void {}
    pub inline fn pending(_: *Delay) bool {
        return false;
    }
};

pub fn Progress(comptime Result: type) type {
    return union(enum) { pending, done: Result };
}

fn ErrorsOf(comptime f: anytype) type {
    return switch (@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?)) {
        .error_union => |u| u.error_set,
        else => error{},
    };
}

fn unitFor(comptime T: type, t: *const T) store_access.Unit {
    if (@hasDecl(T, "scans_sessions")) {
        if (@hasDecl(T, "owner") or @hasDecl(T, "cohort")) @compileError(@typeName(T) ++ " cannot combine a Session scan with a static owner");
        if (T.scans_sessions == .routed and !(@typeInfo(T.Result) == .@"union" and @hasField(T.Result, "routed"))) @compileError(@typeName(T) ++ " routes Sessions and must answer transition.Routed(...)");
        return .{};
    }
    if (@hasDecl(T, "cohort")) {
        if (@hasDecl(T, "owner")) @compileError(@typeName(T) ++ " declares both an owner and a cohort");
        return .{ .cohort = T.cohort(t) };
    }
    if (@hasDecl(T, "owner")) return .init(T.owner(t));
    if (comptime builtin.is_test and !std.mem.startsWith(u8, @typeName(T), "store.domain.")) return .init(.fixture);
    @compileError(@typeName(T) ++ " declares no owner");
}

pub fn Run(comptime T: type) type {
    comptime check(T);
    const State = CoreFor(T);
    const has_reader = @FieldType(State, "reader") != void;
    const Reader = if (has_reader) @typeInfo(@FieldType(State, "reader")).pointer.child else void;
    const Writer = @FieldType(State, "writer");
    const Declines = if (T.commit != .none and @typeInfo(T.Declined).error_set.error_names.?.len != 0) ErrorsOf(T.declined) else error{};
    const Commits = if (T.commit != .none) ErrorsOf(T.committed) else error{};
    return struct {
        const Self = @This();
        pub const Error = ErrorsOf(T.step) || T.rounds.Error || store_access.Failure || GuardsOf(T) || Commits || Declines;
        pub const Answer = (Error || error{StoreFenced} || if (T.commit == .none) error{SessionDamaged} else error{CanonicalRollbackFailed})!T.Result;

        const Window = struct { at: T.rounds.At, content_id: u64, offset: u64, destination: []u8 };
        const Waiting = union(enum) {
            none,
            round: T.rounds.At,
            raw: Window,
            abandon,
            edges,
            commit: if (T.commit != .none) store_access.WritePass(Writer.Error) else void,

            const Event = union(enum) { round: T.rounds.At, raw: Window, edges, commit, abandon, received };

            fn on(waiting: *Waiting, event: Event) void {
                std.debug.assert((waiting.* == .none) == (event != .received));
                waiting.* = switch (event) {
                    .round => |at| .{ .round = at },
                    .raw => |window| .{ .raw = window },
                    .commit => if (T.commit != .none) .{ .commit = .{} } else unreachable,
                    .edges => .edges,
                    .abandon => .abandon,
                    .received => .none,
                };
            }
        };

        t: *T,
        entry: store_core.Entry = undefined,
        core: State,
        reader: Reader,
        waiting: Waiting,
        cleanup: if (T.commit != .none) store_access.Abandon else void = undefined,
        outcome: Error!T.Result = undefined,
        decline: if (T.commit != .none) ?T.Declined else void = if (T.commit != .none) null else {},
        survey: if (T.commit != .none) store_core.SurveyPass else void,
        trips: if (store_core.metrics_enabled) metrics.Sample else void,
        delay: Delay,
        answer: Answer = undefined,

        pub fn start(r: *Self, entry: *const store_core.Entry, t: *T, faults: Faults) void {
            r.* = .{
                .t = t,
                .core = undefined,
                .reader = undefined,
                .waiting = .none,
                .survey = undefined,
                .trips = if (comptime store_core.metrics_enabled) entry.lane.metricSample() else {},
                .delay = .{},
            };
            r.core.faults = faults;
            r.core.last = null;
            if (State.reads_raw) r.core.raw = .{};
            if (State.pages) r.core.copy = null;
            if (@FieldType(State, "edges") != void) r.core.edges = null;
            if (has_reader) {
                r.core.reader = &r.reader;
                r.reader.initResumable(entry);
            }
            if (T.commit != .none) {
                r.core.writer.initUnit(entry, unitFor(T, t));
                if (comptime passOf(T) == .wide) {
                    if (!@hasDecl(T, "needsWidePass") or t.needsWidePass()) r.core.writer.reserveWidePass();
                }
            }
            if (has_reader and T.commit != .none) r.reader.readHeadsFor(&r.core.writer);
        }

        pub fn deinit(r: *Self) void {
            if (State.pages) if (r.core.copy) |copy| {
                copy.close();
                std.heap.page_allocator.destroy(copy);
            };
            if (T.commit != .none) r.core.writer.deinit();
            if (has_reader) r.reader.deinit();
        }

        pub fn enter(r: *Self, lane: *store_core.Lane, t: *T, faults: Faults) error{StoreFenced}!void {
            const entry = try store_core.enter(lane, .of(faults));
            r.start(&entry, t, faults);
            r.entry = entry;
        }

        pub fn leave(r: *Self, result: Error!T.Result) (Error || error{CanonicalRollbackFailed})!T.Result {
            r.deinit();
            const outcome = r.entry.finishTransaction(T.Ordinary, r.core.faults, result);
            if (comptime @hasDecl(T, "deinit")) r.t.deinit();
            r.entry.release();
            return outcome;
        }

        pub fn setItem(r: *Self, target: *store_core.Lane, t: *T, input: *const T.Input, faults: Faults) Queue.SetItem {
            t.* = .{ .input = input.* };
            r.t = t;
            r.core.faults = faults;
            const Hooks = struct {
                fn enter(item: *Queue.SetItem) bool {
                    const self: *Self = @ptrCast(@alignCast(item.run));
                    const lane: *store_core.Lane = @ptrCast(@alignCast(item.context));
                    const item_t = self.t;
                    const item_faults = self.core.faults;
                    self.enter(lane, item_t, item_faults) catch |err| {
                        self.answer = err;
                        return false;
                    };
                    return true;
                }

                fn end(item: *Queue.SetItem) void {
                    const self: *Self = @ptrCast(@alignCast(item.run));
                    if (item.began) self.answer = self.leave(self.outcome);
                }

                fn rerun(item: *Queue.SetItem) void {
                    const self: *Self = @ptrCast(@alignCast(item.run));
                    const lane: *store_core.Lane = @ptrCast(@alignCast(item.context));
                    const item_input: *const T.Input = @ptrCast(@alignCast(item.input.?));
                    const item_faults = self.core.faults;
                    self.answer = apply(lane, T, item_input.*, item_faults);
                }
            };
            const m: engine.Member = .of(Self, r, &target.engine);
            return .{ .context = target, .run = r, .input = input, .begin = &Hooks.enter, .end = &Hooks.end, .rerun = &Hooks.rerun, .advance = m.advance, .answered = m.answered, .awaitAnswer = m.awaitAnswer };
        }

        pub fn setAnswer(r: *const Self, item: Queue.SetItem) Answer {
            return if (item.completion.lost()) Queue.lostAnswer(Answer, r.answer) else r.answer;
        }

        pub fn readItem(r: *Self, target: *store_core.Lane, t: *T) Queue.SetItem {
            comptime std.debug.assert(T.commit == .none);
            const Hooks = struct {
                fn enter(item: *Queue.SetItem) bool {
                    const self: *Self = @ptrCast(@alignCast(item.run));
                    const lane: *store_core.Lane = @ptrCast(@alignCast(item.context));
                    const item_t = self.t;
                    self.enter(lane, item_t, .{}) catch |err| {
                        self.answer = err;
                        return false;
                    };
                    return true;
                }

                fn end(item: *Queue.SetItem) void {
                    const self: *Self = @ptrCast(@alignCast(item.run));
                    if (!item.began) return;
                    self.deinit();
                    self.answer = self.entry.finishSessionRead(T.Ordinary, self.outcome);
                    self.entry.release();
                }
            };
            r.t = t;
            r.core.faults = .{};
            const m: engine.Member = .of(Self, r, &target.engine);
            return .{ .context = target, .run = r, .begin = &Hooks.enter, .end = &Hooks.end, .advance = m.advance, .answered = m.answered, .awaitAnswer = m.awaitAnswer };
        }

        pub fn member(r: *Self) engine.Member {
            return .of(Self, r, &r.laneOf().engine);
        }

        pub fn settled(r: *Self) bool {
            switch (r.advance()) {
                .pending => {
                    if (builtin.is_test) Delay.note(Self);
                    return false;
                },
                .done => |result| {
                    r.outcome = result;
                    return true;
                },
            }
        }

        pub fn advance(r: *Self) Progress(Error!T.Result) {
            while (true) {
                if (r.waiting != .none) {
                    if (r.delay.pending()) return .pending;
                    if (!r.answered()) return .pending;
                    if (T.commit != .none and r.waiting == .abandon) return r.resumeAbandon();
                    if (@FieldType(State, "edges") != void and r.waiting == .edges) {
                        r.waiting.on(.received);
                        r.core.writer.receivePass(null);
                        if (r.core.writer.failure) |err| return r.finish(r.committed(err));
                        ReconcileSet.settleEdges(&r.core.writer, &r.core.edges.?, store_access.HeadChange.ObligationStatement) catch |err| return r.finish(r.committed(err));
                        r.sendCommit();
                        continue;
                    }
                    if (T.commit != .none and r.waiting == .commit and r.core.writer.resumeWrites(&r.waiting.commit, &r.survey, r.follow(), .commit)) {
                        r.delay.hold();
                        continue;
                    }
                    if (r.receive()) |ended| return r.finish(ended);
                }
                var round: Round(T) = .{ .core = &r.core };
                const next = T.step(r.t, &round, r.core.last) catch |err| return r.finish(err);
                switch (next) {
                    .round => |at| r.send(at),
                    .commit => if (T.commit == .none) unreachable else switch (round_order.ending(T.commit, .commit, .none)) {
                        .commit => if (@FieldType(State, "edges") != void and r.core.edges != null) {
                            r.core.writer.sendPass();
                            r.waiting.on(.edges);
                            r.delay.hold();
                        } else r.sendCommit(),
                        else => unreachable,
                    },
                    .done => |result| return r.finish(result),
                }
            }
        }

        pub fn answered(r: *Self) bool {
            return switch (r.waiting) {
                .none => true,
                .round => |at| if (r.onReader(at)) r.reader.answered() else r.core.writer.answered(),
                .raw => |raw| if (r.onReader(raw.at)) r.reader.rawAnswered() else r.core.writer.rawAnswered(),
                .abandon => if (T.commit != .none) r.cleanup.answered() else unreachable,
                .edges, .commit => if (T.commit != .none) r.core.writer.answered() else unreachable,
            };
        }

        pub fn awaitAnswer(r: *Self) void {
            switch (r.waiting) {
                .none => {},
                .round => |at| if (r.onReader(at)) r.reader.awaitAnswer() else r.core.writer.awaitAnswer(),
                .raw => |raw| if (r.onReader(raw.at)) r.reader.awaitRaw() else r.core.writer.awaitRaw(),
                .abandon => if (T.commit != .none) r.cleanup.awaitAnswer() else unreachable,
                .edges, .commit => if (T.commit != .none) r.core.writer.awaitAnswer() else unreachable,
            }
        }

        fn inside(r: *const Self, at: T.rounds.At) bool {
            _ = r;
            const begin = comptime beginIndex(T);
            return if (begin) |first| @backingInt(at) >= first else false;
        }

        inline fn onReader(r: *const Self, at: T.rounds.At) bool {
            if (comptime !has_reader) return false;
            if (comptime T.commit == .none) return true;
            return !r.inside(at);
        }

        fn send(r: *Self, at: T.rounds.At) void {
            const core = &r.core;
            if (builtin.is_test and !T.rounds.follows(core.last, at)) std.debug.panic(
                "{s} asked for round {s} after {s}: rounds run in declared order, and only a .paged one repeats",
                .{ @typeName(T), @tagName(at), if (core.last) |before| @tagName(before) else "none" },
            );
            const in = r.inside(at);
            std.debug.assert(in == core.opened());
            if (State.reads_raw and T.rounds.kind(at) == .raw) {
                const window = core.raw;
                const destination = window.destination orelse @panic("a raw round reads the window Round.readRaw asked for");
                core.raw = .{};
                if (has_reader and !in) {
                    r.reader.sendRaw(window.content_id, window.offset, destination.len);
                } else if (T.commit != .none) {
                    core.writer.sendRaw(window.content_id, window.offset, destination.len);
                } else unreachable;
                r.waiting.on(.{ .raw = .{ .at = at, .content_id = window.content_id, .offset = window.offset, .destination = destination } });
            } else if (State.reads_raw and core.raw.destination != null) {
                @panic("a window Round.readRaw asked for is read only by a .raw round");
            } else if (has_reader and !in) {
                if (T.commit != .none) std.debug.assert(core.writer.queued == 0);
                r.reader.sendRound();
                r.waiting.on(.{ .round = at });
            } else if (T.commit != .none) {
                core.writer.sendRound();
                r.waiting.on(.{ .round = at });
            } else unreachable;
            r.delay.hold();
        }

        fn sendCommit(r: *Self) void {
            if (T.commit == .none) unreachable;
            if (has_reader) std.debug.assert(r.reader.queued == 0);
            if (State.reads_raw) std.debug.assert(r.core.raw.destination == null);
            r.waiting.on(.commit);
            r.core.writer.sendCommit(&r.waiting.commit, &r.survey, r.follow());
            r.delay.hold();
        }

        fn follow(r: *Self) if (@hasDecl(T, "follow")) @TypeOf(T.follow(r.t)) else ?*store_access.Unfollowed {
            return if (comptime @hasDecl(T, "follow")) T.follow(r.t) else null;
        }

        fn receive(r: *Self) ?(Error!T.Result) {
            defer r.waiting.on(.received);
            switch (r.waiting) {
                .none, .abandon, .edges => unreachable,
                .round => |at| {
                    if (r.onReader(at)) {
                        r.reader.receiveRound() catch |err| return named(T, at, err, r.reader);
                    } else r.core.writer.receiveRound() catch |err| return named(T, at, err, &r.core.writer);
                    r.core.last = at;
                    return null;
                },
                .raw => |raw| {
                    if (r.onReader(raw.at)) {
                        r.reader.receiveRaw(raw.content_id, raw.offset, raw.destination) catch |err| return named(T, raw.at, err, r.reader);
                    } else r.core.writer.receiveRaw(raw.content_id, raw.offset, raw.destination) catch |err| return named(T, raw.at, err, &r.core.writer);
                    r.core.last = raw.at;
                    return null;
                },
                .commit => if (T.commit == .none) unreachable else {
                    return r.committed(r.core.writer.receiveCommit(&r.waiting.commit, &r.survey, r.follow()));
                },
            }
        }

        fn committed(r: *Self, committing: Error!void) Error!T.Result {
            const t = r.t;
            committing catch |err| {
                const declined: ?T.Declined = if (comptime @typeInfo(T.Declined).error_set.error_names.?.len != 0)
                    declinedBy(T, err)
                else
                    null;
                switch (round_order.ending(T.commit, .commit, if (declined != null) .declined else .other)) {
                    .declined_abandon_then_answer => if (comptime @typeInfo(T.Declined).error_set.error_names.?.len != 0) {
                        r.decline = declined;
                        return err;
                    } else unreachable,
                    .fail => return err,
                    else => unreachable,
                }
            };
            if (comptime @hasDecl(T, "announced")) if (T.announced(t)) |announcement| store_core.announce(r.core.writer.lane, announcement);
            return T.committed(t);
        }

        fn finish(r: *Self, result: Error!T.Result) Progress(Error!T.Result) {
            r.outcome = result;
            if (comptime @hasDecl(T, "failed")) if (result) |_| {} else |_| {
                if (T.commit == .none or r.decline == null) T.failed(r.t);
            };
            if (T.commit != .none and r.core.writer.phase != .ended) {
                r.cleanup = r.core.writer.startAbandon(r.core.faults);
                return r.resumeAbandon();
            }
            return r.complete(result);
        }

        fn resumeAbandon(r: *Self) Progress(Error!T.Result) {
            if (r.waiting == .abandon) r.waiting.on(.received);
            if (r.cleanup.advance() catch |err| return r.complete(err)) {
                r.waiting.on(.abandon);
                r.delay.hold();
                return .pending;
            }
            if (comptime @typeInfo(T.Declined).error_set.error_names.?.len != 0) {
                if (r.decline) |declined| return r.complete(T.declined(r.t, declined));
            }
            return r.complete(r.outcome);
        }

        fn complete(r: *Self, result: Error!T.Result) Progress(Error!T.Result) {
            if (comptime store_core.metrics_enabled) r.laneOf().noteTransition(comptime metrics.transitionName(T), r.trips);
            return .{ .done = result };
        }

        fn laneOf(r: *const Self) *Lane {
            return if (T.commit != .none) r.core.writer.lane else r.reader.lane;
        }
    };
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

pub fn apply(lane: *store_core.Lane, comptime T: type, input: T.Input, faults: Faults) !T.Result {
    var t: T = .{ .input = input };
    var r: Run(T) = undefined;
    try r.enter(lane, &t, faults);
    return r.leave(drive(Run(T).Error!T.Result, &r));
}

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

fn PlanGuards(comptime T: type) type {
    return error{SetCountMiss} || if (@hasDecl(T, "Guards")) T.Guards else error{};
}

fn PlanDeferred(comptime T: type) type {
    return if (@hasDecl(T, "Deferred")) T.Deferred else noreturn;
}

fn PlanAnswer(comptime T: type) type {
    return struct {
        verdict: union(enum) { committed: T.Result, declined, gone, deferred: PlanDeferred(T), failed: (T.Failure || PlanGuards(T) || error{ InvalidSession, StatementFailed, TooManyLookupKeys }) },
        effect: ?T.Effect = null,
    };
}

fn PlanWaiting(comptime Refusal: type) type {
    return union(enum) {
        none,
        read,
        abandon,
        reconcile,
        last: store_access.WritePass(Refusal),
        commit: store_access.WritePass(Refusal),

        const Self = @This();
        const Event = enum { read, reconcile, last, commit, abandon, received };

        fn on(waiting: *Self, event: Event) void {
            std.debug.assert((waiting.* == .none) == (event != .received));
            waiting.* = switch (event) {
                .read => .read,
                .abandon => .abandon,
                .reconcile => .reconcile,
                .last => .{ .last = .{} },
                .commit => .{ .commit = .{} },
                .received => .none,
            };
        }
    };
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
        if (changes and (!reconciles or !@hasDecl(T, "Reconcile"))) @compileError("a plan cannot write an obligation input without reconciling Session obligations");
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
        const Guards = PlanGuards(T);
        const Writer = store_access.AccessOn(pathOf(T), .write, Guards);
        const Deferred = PlanDeferred(T);
        const Follow = struct {
            read: if (@hasDecl(T, "follow")) @typeInfo(@TypeOf(T.follow)).@"fn".return_type.? else ?*store_access.Unfollowed = null,
            sent: bool = false,

            fn unsent(follow: *const @This()) @TypeOf(follow.read) {
                return if (follow.sent) null else follow.read;
            }
        };
        pub const Decision = union(enum) { proceed: T.Values, declined, gone, failed: T.Failure, deferred: Deferred };
        pub const Answer = PlanAnswer(T);
        pub const Options = struct {
            cap: usize = cohort_max,
            credit: usize = cohort_max,
            stop_on_first_deferred: bool = true,
            before_commit: ?anyerror = null,
            faults: Faults = .{},
            allocator: if (builtin.is_test) std.mem.Allocator else void = if (builtin.is_test) std.heap.page_allocator else {},
            testing: if (builtin.is_test) ?struct {
                context: *anyopaque,
                afterRead: *const fn (*anyopaque, []const T.Input) anyerror!void,
            } else void = if (builtin.is_test) null else {},
        };

        inputs: []T.Input,
        found: []?T.Read.Row,
        buffer: if (@hasDecl(T, "ReadBuffer")) T.ReadBuffer else void,
        lookup_rows: LookupRows,
        answers: []Answer,
        keys: T.Read.Args.Slice,
        lists: Lists,
        obligations: if (moves) Head.ObligationStatement.Args.Slice else void,
        single: [groupBytes(1)]u8 align(alignment),

        const alignment = @max(@alignOf(T.Input), @alignOf(?T.Read.Row), @alignOf(Answer));
        const Lists = blk: {
            var types: [T.writes.len]type = undefined;
            for (T.writes, &types) |S, *List| List.* = S.Args.Slice;
            break :blk @Tuple(&types);
        };

        pub fn groupBytes(width: usize) usize {
            std.debug.assert(width > 0 and width <= rsql.HeadsRead.capacity);
            var bytes: usize = 0;
            inline for (.{ T.Input, ?T.Read.Row, Answer }) |Item| {
                bytes = std.mem.alignForward(usize, bytes, @alignOf(Item)) + @sizeOf(Item) * width;
            }
            bytes += T.Read.Args.bufferBytes(width);
            inline for (T.writes) |S| bytes += S.Args.bufferBytes(width);
            if (moves) bytes += Head.ObligationStatement.Args.bufferBytes(width);
            return bytes;
        }

        fn prepare(plan: *Self, width: usize, space: []align(alignment) u8) void {
            var fixed = std.heap.FixedBufferAllocator.init(space);
            const arena = fixed.allocator();
            plan.inputs = arena.alloc(T.Input, width) catch unreachable;
            plan.found = arena.alloc(?T.Read.Row, width) catch unreachable;
            plan.answers = arena.alloc(Answer, width) catch unreachable;
            plan.keys = .init(arena.alloc(u8, T.Read.Args.bufferBytes(width)) catch unreachable);
            inline for (T.writes, 0..) |S, i| plan.lists[i] = .init(arena.alloc(u8, S.Args.bufferBytes(width)) catch unreachable);
            if (moves) plan.obligations = .init(arena.alloc(u8, Head.ObligationStatement.Args.bufferBytes(width)) catch unreachable);
            std.debug.assert(fixed.end_index == space.len);
            @memset(plan.found, null);
        }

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

        const Reader = store_access.AccessOn(pathOf(T), .read, error{});

        fn holds(context: *const anyopaque, ref: *const store_access.Id) bool {
            const plan: *const Self = @ptrCast(@alignCast(context));
            for (plan.inputs) |input| if (std.mem.eql(u8, &input.session, ref)) return true;
            return false;
        }

        fn queueRead(plan: *Self, r: *Resumable) void {
            const inputs = plan.inputs;
            const keys = &plan.keys;
            inline for (0..lookups.len) |k| r.lookup_keys[k] = .{};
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
                if (lookups.len != 0) T.lookupKeys(&input, r.entry.lane.engine.contentSlot(r.entry.lane.index), &r.lookup_keys);
            }
            if (keys.count == 0) return;
            r.reader.initResumable(r.entry);
            r.reading = true;
            r.reader.readHeadsFor(&r.writer);
            r.rows = .{ .found = plan.found[0..inputs.len], .inputs = inputs };
            if (@hasDecl(T, "ReadBuffer")) T.decodeInto(&r.rows.decoded, &plan.buffer);
            r.reader.readEach(T.Read, keys.args(), inputs.len + 1, &r.rows);
            inline for (lookups, 0..) |S, k| {
                plan.lookup_rows[k] = .{};
                if (r.lookup_keys[k].count != 0) r.reader.read(S, r.lookup_keys[k].args(), &plan.lookup_rows[k]);
            }
            r.reader.sendRound();
        }

        fn checkRead(plan: *Self, r: *Resumable) !void {
            const inputs = plan.inputs;
            try r.reader.receiveRound();
            if (r.rows.invalid) return error.CorruptStore;
            inline for (0..lookups.len) |k| for (plan.lookup_rows[k].slice()) |row| {
                for (inputs) |input| {
                    if (input.id == row.id) break;
                } else return error.CorruptStore;
            };
        }

        fn stage(plan: *Self, r: *Resumable) !bool {
            const entry = r.entry;
            const inputs = plan.inputs;
            const options = r.options;
            const writer = &r.writer;
            if (builtin.is_test) if (options.testing) |hook| try hook.afterRead(hook.context, inputs);
            var counts: [T.writes.len]u64 = @splat(0);
            r.pending = 0;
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
                        if (i == 0 and options.stop_on_first_deferred) return false;
                    } else unreachable,
                    .failed => |err| answer.* = .{ .verdict = .{ .failed = err } },
                    .proceed => |decided| {
                        var values = decided;
                        if (comptime @hasField(T.Values, "contents")) try values.contents.save(writer);
                        var issued: T.Identities = undefined;
                        inline for (comptime std.meta.fieldNames(T.Identities)) |name| {
                            @field(issued, name) = if (@FieldType(T.Identities, name) == ?u64 and !T.needsIdentity(&values, name)) null else try writer.identity(@field(store_core.Identity, name));
                        }
                        entry.lane.shard.touched.touch(&row.head.ref, row.head.workspace_key.get());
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
                                        .unknown => {
                                            r.unknown[r.pending] = row.head.ref;
                                            r.pending += 1;
                                        },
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
                    if (comptime Head.isStatement(S)) writer.writeHeads(list) else writer.writeStaged(S, list.args(), counts[w]);
                }
            }
            if (moves) {
                const list = &plan.obligations;
                if (list.count != 0) writer.writeCount(Head.ObligationStatement, list.args(), list.count);
            }
            if (writer.phase == .lazy) return false;
            if (options.before_commit) |fault| return fault;
            if (comptime @hasDecl(T, "follow")) r.follow.read = T.follow(plan.inputs[0], &plan.answers[0]);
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

        pub fn run(entry: *const store_core.Entry, inputs: []const T.Input, answers: []Answer, options: Options) Resumable.Error!Selection {
            var resumable: Resumable = undefined;
            resumable.start(entry, inputs, answers, options);
            defer resumable.deinit();
            return drive(Resumable.Error!Selection, &resumable);
        }

        pub const Resumable = struct {
            pub const Error = ErrorsOf(checkRead) || ErrorsOf(stage) || error{CorruptStore} || Writer.Error;

            entry: *const store_core.Entry,
            inputs: []const T.Input,
            answers: []Answer,
            options: Options,
            attempt: u1,
            selected: Selection,
            extra: ?[]align(alignment) u8,
            trips: if (store_core.metrics_enabled) metrics.Sample else void,
            plan: *Self,
            writer: Writer,
            opened: bool,
            reader: Reader,
            reading: bool,
            rows: PlanReader(T),
            lookup_keys: LookupKeys,
            follow: Follow,
            unknown: [rsql.HeadsRead.capacity]@import("../change_ring.zig").Id,
            pending: usize,
            edges: if (moves) ReconcileSet.Edges else void,
            waiting: PlanWaiting(Writer.Error),
            cleanup: store_access.Abandon,
            reason: anyerror,
            retryable: bool,
            survey: store_core.SurveyPass,
            delay: Delay,
            outcome: anyerror!Selection = undefined,

            pub fn start(r: *Resumable, entry: *const store_core.Entry, inputs: []const T.Input, answers: []Answer, options: Options) void {
                r.entry = entry;
                r.inputs = inputs;
                r.answers = answers;
                r.options = options;
                r.attempt = 0;
                r.extra = null;
                r.opened = false;
                r.reading = false;
                r.pending = 0;
                r.waiting = .none;
                r.delay = .{};
            }

            pub fn deinit(r: *Resumable) void {
                r.endAttempt();
            }

            pub fn settled(r: *Resumable) bool {
                switch (r.advance()) {
                    .pending => {
                        if (builtin.is_test) Delay.note(Resumable);
                        return false;
                    },
                    .done => |result| {
                        r.outcome = result;
                        return true;
                    },
                }
            }

            pub fn advance(r: *Resumable) Progress(Error!Selection) {
                while (true) {
                    if (!r.opened) if (r.begin()) |formed| return .{ .done = formed };
                    if (r.delay.pending()) return .pending;
                    if (!r.answered()) return .pending;
                    if (r.waiting == .abandon) {
                        r.waiting.on(.received);
                        if (r.resumeAbandon()) |ended| return .{ .done = ended };
                        continue;
                    }
                    const step = r.receive() catch |err| {
                        if (r.failed(err)) |ended| return .{ .done = ended };
                        continue;
                    };
                    if (step) |ended| return .{ .done = ended };
                }
            }

            pub fn answered(r: *Resumable) bool {
                return switch (r.waiting) {
                    .none => true,
                    .abandon => r.cleanup.answered(),
                    .read => r.reader.answered(),
                    .reconcile, .last, .commit => r.writer.answered(),
                };
            }

            pub fn awaitAnswer(r: *Resumable) void {
                switch (r.waiting) {
                    .none => {},
                    .abandon => r.cleanup.awaitAnswer(),
                    .read => r.reader.awaitAnswer(),
                    .reconcile, .last, .commit => r.writer.awaitAnswer(),
                }
            }

            fn hold(r: *Resumable, event: PlanWaiting(Writer.Error).Event) void {
                r.waiting.on(event);
                r.delay.hold();
            }

            fn begin(r: *Resumable) ?(Error!Selection) {
                const entry = r.entry;
                const options = r.options;
                const cap = if (entry.runsAlone()) @min(options.cap, 1) else @min(options.cap, cohort_max);
                const limit = if (r.attempt == 0) cap else 1;
                const formed = form(r.inputs, limit, options.credit);
                r.selected = if (lookups.len == 0) formed else fit(r.inputs, formed);
                if (r.selected.len == 0) {
                    if (formed.len == 0) return formed;
                    r.answers[formed.indices[0]] = .{ .verdict = .{ .failed = error.TooManyLookupKeys } };
                    return .{ .indices = formed.indices, .len = 1 };
                }
                std.debug.assert(r.answers.len >= r.inputs.len);
                const allocator = if (builtin.is_test) options.allocator else std.heap.page_allocator;
                r.extra = if (r.selected.len > 1) allocator.alignedAlloc(u8, .fromByteUnits(alignment), groupBytes(r.selected.len)) catch null else null;
                if (r.extra == null) r.selected.len = 1;
                r.trips = if (comptime store_core.metrics_enabled) entry.lane.metricSample() else {};
                r.plan = entry.lane.reportScratch(Self);
                r.plan.prepare(r.selected.len, r.extra orelse &r.plan.single);
                for (r.selected.slice(), 0..) |index, i| r.plan.inputs[i] = r.inputs[index];
                r.writer.initUnit(entry, .{ .cohort = .{ .context = r.plan, .holds = Self.holds } });
                r.opened = true;
                r.follow = .{};
                for (r.plan.inputs) |*input| if (!entry.lane.homes(&input.session)) return r.failed(error.SessionOutsideLane);
                r.plan.queueRead(r);
                if (r.reading) r.hold(.read);
                return null;
            }

            fn receive(r: *Resumable) !?(Error!Selection) {
                const waiting = r.waiting;
                switch (waiting) {
                    .none => {},
                    .abandon => unreachable,
                    .read => {
                        defer r.waiting.on(.received);
                        defer r.closeReader();
                        try r.plan.checkRead(r);
                    },
                    .reconcile => if (moves) {
                        r.waiting.on(.received);
                        r.writer.receivePass(null);
                        if (r.writer.failure) |err| return err;
                        try ReconcileSet.settleEdges(&r.writer, &r.edges, Head.ObligationStatement);
                        return r.sendCommit();
                    } else unreachable,
                    .last => {
                        if (r.writer.resumeWrites(&r.waiting.last, &r.survey, r.follow.read, .last)) {
                            r.delay.hold();
                            return null;
                        }
                        defer r.waiting.on(.received);
                        r.follow.sent = try r.writer.receiveLastWrites(&r.waiting.last, &r.survey, r.follow.read);
                    },
                    .commit => {
                        if (r.writer.resumeWrites(&r.waiting.commit, &r.survey, r.follow.unsent(), .commit)) {
                            r.delay.hold();
                            return null;
                        }
                        const refused = r.waiting.commit.shape == .refused;
                        const result = r.writer.receiveCommit(&r.waiting.commit, &r.survey, r.follow.unsent());
                        r.waiting.on(.received);
                        result catch |err| return r.abandon(err, refused and err == error.StatementFailed);
                        if (comptime @hasDecl(T, "follow")) T.followed(r.follow.read, &r.plan.answers[0]);
                        return r.scatter();
                    },
                }
                if (waiting == .last) {
                    if (!moves or r.pending == 0) return r.sendCommit();
                    r.edges = .{};
                    ReconcileSet.queueEdges(&r.writer, &r.edges, r.unknown[0..r.pending]);
                    r.writer.sendPass();
                    r.hold(.reconcile);
                    return null;
                }
                if (!try r.plan.stage(r)) return r.scatter();
                r.hold(.last);
                r.writer.sendLastWrites(&r.waiting.last, &r.survey, r.follow.read);
                return null;
            }

            fn sendCommit(r: *Resumable) ?(Error!Selection) {
                r.hold(.commit);
                r.writer.sendCommit(&r.waiting.commit, &r.survey, r.follow.unsent());
                return null;
            }

            fn scatter(r: *Resumable) ?(Error!Selection) {
                defer r.endAttempt();
                const plan = r.plan;
                const selected = r.selected;
                if (Deferred != noreturn and r.options.stop_on_first_deferred and plan.answers[0].verdict == .deferred) {
                    r.answers[selected.indices[0]] = plan.answers[0];
                    return .{ .indices = selected.indices, .len = 1 };
                }
                for (selected.slice(), 0..) |index, i| r.answers[index] = plan.answers[i];
                return selected;
            }

            fn failed(r: *Resumable, err: Error) ?(Error!Selection) {
                return r.abandon(err, err == error.StatementFailed or store_core.Ordinary.contains(Guards, err));
            }

            fn abandon(r: *Resumable, err: Error, retryable: bool) ?(Error!Selection) {
                r.closeReader();
                if (comptime @hasDecl(T, "follow")) T.followed(r.follow.read, null);
                r.reason = err;
                r.retryable = retryable;
                r.cleanup = r.writer.startAbandon(r.options.faults);
                return r.resumeAbandon();
            }

            fn resumeAbandon(r: *Resumable) ?(Error!Selection) {
                if (r.cleanup.advance() catch |abandoned| {
                    r.endAttempt();
                    return abandoned;
                }) {
                    r.hold(.abandon);
                    return null;
                }
                const err: Error = @errorCast(r.reason);
                const selected = r.selected;
                r.endAttempt();
                if (!r.retryable) return err;
                if (r.attempt == 0) {
                    r.attempt = 1;
                    return null;
                }
                r.answers[selected.indices[0]] = .{ .verdict = .{ .failed = @errorCast(err) } };
                return selected;
            }

            fn closeReader(r: *Resumable) void {
                if (!r.reading) return;
                r.reading = false;
                r.reader.deinit();
            }

            fn endAttempt(r: *Resumable) void {
                r.closeReader();
                if (r.opened) {
                    r.opened = false;
                    r.writer.deinit();
                    if (comptime store_core.metrics_enabled) r.entry.lane.noteCohort(comptime metrics.transitionName(T), r.selected.len, r.trips);
                }
                if (r.extra) |space| {
                    const allocator = if (builtin.is_test) r.options.allocator else std.heap.page_allocator;
                    allocator.free(space);
                    r.extra = null;
                }
            }
        };
    };
}

pub fn applyGroup(lane: *store_core.Lane, comptime T: type, ready: []const T.Input, answers: []Plan(T).Answer, options: Plan(T).Options) !Selection {
    const entry = try store_core.enter(lane, .fromControl(options.faults.control_trace));
    defer entry.release();
    return entry.finish(error{}, Plan(T).run(&entry, ready, answers, options));
}
