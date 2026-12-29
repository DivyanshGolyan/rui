const Slots = @This();

table: SlotTable = .{},
pool: *execution.CustodyPool,
changes: u64 = 0,
quiet_deadline_ns: i96 = std.math.maxInt(i96),

const server_host = @import("server_host.zig");
const diagnostics = @import("diagnostic.zig");
const std = @import("std");
const pause = @import("testing/pause.zig");
const connection = @import("connection.zig");
const server_mcp = @import("server_mcp.zig");
const action_attempt = @import("action_attempt.zig");
const bash = @import("bash.zig");
const bash_lanes = @import("bash_lanes.zig");
const change_ring = @import("change_ring.zig");
const execution = @import("execution.zig");
const failure_report = @import("failure_report.zig");
const model_adapter = @import("model_adapter.zig");
const named_scratch = @import("named_scratch.zig");
const platform = @import("platform.zig");
const provider = @import("provider.zig");
const providers = @import("providers.zig");
const protocol = @import("protocol.zig");
const wire_request = @import("wire_request.zig");
const store_module = @import("store.zig");
const store_slice = @import("store_slice.zig");
const model_refusals = @import("model_refusals.zig");

const SlotTable = @import("slot_table.zig").Table(ExecutionSlot, Shelf, shelfOf);

pub const Entry = SlotTable.Entry;

pub fn reserve(self: *Slots) !usize {
    const calls = self.capacity();
    self.table = try .reserve(calls);
    return calls;
}

pub fn deinit(self: *Slots) void {
    self.table.deinit();
}

pub fn grow(self: *Slots) !usize {
    try self.pool.growWhenFull();
    const wanted = self.pool.grown();
    try self.table.grow(wanted);
    return wanted;
}

pub fn capacity(self: *const Slots) usize {
    return self.pool.capacity();
}

pub fn running(self: *const Slots) usize {
    return self.pool.running();
}

pub fn freeSlots(self: *const Slots) usize {
    return self.pool.freeSlots();
}

const Status = struct {
    occupied: usize,
    revision: u64,
    len: usize,
    preparing: usize,
    authenticating: bool,
    bash_open: bool,
    has_bash: bool,
    has_transport: bool,
};

pub fn status(self: *const Slots) Status {
    const auth = self.table.count(.model_authenticating);
    const preparing_bash = self.table.count(.bash_preparing);
    return .{
        .occupied = self.table.occupied,
        .revision = self.changes,
        .len = self.table.entries().len,
        .preparing = self.table.count(.model_preparing) + auth,
        .authenticating = auth != 0,
        .bash_open = preparing_bash < store_module.cohort_max,
        .has_bash = preparing_bash + self.table.count(.bash) + self.table.count(.bash_quiet) != 0,
        .has_transport = self.table.count(.launching) + self.table.count(.provider) != 0,
    };
}

pub fn dispatchCapacity(self: *const Slots) execution.DispatchCapacity {
    var credit = self.pool.dispatchCapacity(true);
    credit.bash_open = credit.bash_open and self.status().bash_open;
    return credit;
}

pub fn each(self: *Slots, shelf: Shelf) SlotTable.Iterator {
    return self.table.each(shelf);
}

pub fn nextFailure(self: *Slots) ?*ExecutionSlot {
    const slot = self.table.first(.model_failure_preparing) orelse return null;
    self.table.requeue(slot);
    return slot;
}

pub fn at(self: *Slots, index: usize) *ExecutionSlot {
    return self.table.at(index);
}

pub fn indexOf(self: *const Slots, slot: *const ExecutionSlot) usize {
    return self.table.indexOf(slot);
}

pub fn nextMessageWatch(self: *Slots, cursor: *execution.CustodyPool.WatchCursor, generation: u64) ?execution.CustodyPool.MessageWatch {
    return self.pool.nextMessageWatch(cursor, generation);
}

pub fn nextBackgroundDue(self: *Slots, observed: std.Io.Clock.Timestamp, home: @import("store_slice.zig").Home) ?store_module.ActionAttemptBinding {
    return self.pool.nextBackgroundFor(observed, home, self);
}

pub fn finishingBash(self: *const Slots, index: usize, observed: std.Io.Clock.Timestamp) bool {
    const entries = self.table.entries();
    if (index >= entries.len) return false;
    const slot = &entries[index].slot;
    return slot.* == .bash and slot.bash.execution.defersBackground(observed);
}

pub fn take(self: *Slots) ?execution.CustodyToken {
    return self.pool.reserve();
}

pub fn giveBack(self: *Slots, unused: []const execution.CustodyToken) void {
    for (unused) |token| self.pool.releaseUnused(token) catch unreachable;
}

pub fn modelTiming(self: *Slots, token: execution.CustodyToken) !*@import("model_timing.zig").Attempt {
    return self.pool.modelTiming(token);
}

pub fn authorizeLaunch(self: *Slots, slot: *const ExecutionSlot, now: std.Io.Clock.Timestamp) !void {
    const owner = &slot.provider.owner;
    try self.pool.consumeLaunchAuthority(owner.token, .{ .model = owner.binding }, now, null);
}

pub fn claimTerminalDelivery(self: *Slots, token: execution.CustodyToken) bool {
    return self.pool.claimTerminalDelivery(token);
}

pub const AttemptOwner = struct {
    renewal: ?diagnostics.Fact = null,
    token: execution.CustodyToken = undefined,
    binding: store_module.AttemptBinding = undefined,
    watch: ?store_module.Watch = null,
    purpose: store_module.ModelOperationKind = undefined,
    decoded: store_module.ModelOperationKind = .assistant_response,
    model: model_refusals.Model = .{},
};

pub const Completed = struct {
    node: std.DoublyLinkedList.Node = .{},
    slot: usize,
};

pub const ProviderSlot = struct {
    completion: ?provider.Completion = null,
    completed: Completed = undefined,
    owner: AttemptOwner,
    rejection: providers.Credential.Rejection = .settle,
    refusals: []const connection.RefusalRule = &.{},
    transfer: provider.Transfer = undefined,
    awaiting_sync: ?store_module.Ticket = null,
    gate: pause.Gate = if (pause.Gate == void) {} else .unpassed,
};

const NamedScratchSlot = struct {
    token: execution.CustodyToken,
    owner: named_scratch.Owner,
};

const BashSlot = struct {
    completed: ?Completed = null,
    attempt: action_attempt.Attempt,
    execution: *bash.Execution,
    stop_accepted: bool = false,
    gate: pause.Gate = if (pause.Gate == void) {} else .unpassed,
    delivery: union(enum) {
        open,
        closed: struct {
            closing: action_attempt.Closing,
            reclaim_at: std.Io.Clock.Timestamp,
            reclaim_failed: bool = false,
        },
    } = .open,
};

const BashPreparedCleanupSlot = struct {
    binding: store_module.ActionAttemptBinding,
    closing: action_attempt.Closing,
    cleanup: bash.PreparedCleanup,
};

const BashPreparingSlot = struct {
    attempt: action_attempt.Attempt,
    lane: u8 = 0,
    stage: BashStage = .queued,
    awaiting_sync: ?store_module.Ticket = null,
    gate: pause.Gate = if (pause.Gate == void) {} else .unpassed,
};

const BashStage = bash_lanes.Stage;

pub const ModelPreparingSlot = struct {
    gate: pause.Gate = if (pause.Gate == void) {} else .unpassed,
    token: execution.CustodyToken,
    binding: store_module.AttemptBinding,
    queued: bool = false,
    session: change_ring.Id = undefined,
    watch: ?store_module.Watch = null,
    purpose: ?store_module.ModelOperationKind = null,
    decoded: store_module.ModelOperationKind = .assistant_response,
    model: model_refusals.Model = .{},
};

pub const ModelAuthenticatingSlot = struct {
    owner: ModelPreparingSlot,
    requested: bool = false,
    cancelled: bool = false,
};

const RefreshReport = struct {
    const Part = struct { text: protocol.Bounded(failure_report.max_part_bytes) = .{}, cut: bool = false };
    code: Part = .{},
    message: Part = .{},

    pub fn init(report: *const failure_report.Report) RefreshReport {
        var saved: RefreshReport = .{};
        inline for (.{ "code", "message" }) |field| {
            const part = &@field(report, field);
            @field(saved, field).text.set(part.text.slice()) catch unreachable;
            @field(saved, field).cut = part.cut;
        }
        return saved;
    }

    pub fn restore(self: *const RefreshReport) failure_report.Report {
        return failure_report.Report.restore(
            if (self.code.text.len == 0) null else self.code.text.slice(),
            self.code.cut,
            if (self.message.text.len == 0) null else self.message.text.slice(),
            self.message.cut,
        ) catch unreachable;
    }
};

pub const ModelRefreshingSlot = struct {
    claim_ticket: ?store_module.Ticket = null,
    claim_saving: bool = false,
    owner: struct {
        token: execution.CustodyToken,
        binding: store_module.AttemptBinding,
        watch: ?store_module.Watch = null,
    },
    name: ?connection.Name = null,
    refresh: providers.Credential.Refresh,
    evidence: diagnostics.Evidence = .{},
    request_id: protocol.Bounded(256),
    report: RefreshReport = .{},
    requested: bool = false,
    cancelled: bool = false,
};

pub const PendingFailure = struct {
    floor: store_module.HistoryFloorPreparation,
    code: protocol.Bounded(96),
    diagnostic: protocol.Bounded(512),
    report: failure_report.Report,
    request_id: protocol.Bounded(256),
    kind: std.meta.Tag(store_module.ModelFailure),
    evidence: diagnostics.Evidence,

    pub fn init(self: *PendingFailure, operation: u64, failure: store_module.ModelFailure) void {
        self.code = .{};
        self.diagnostic = .{};
        self.request_id = .{};
        self.kind = failure;
        self.evidence = failure.evidence();
        self.code.set(failure.code()) catch unreachable;
        self.report = failure.report().*;
        if (failure.diagnostic()) |detail| self.diagnostic.set(detail) catch unreachable;
        switch (failure) {
            .uncorrelated, .unanswered => {},
            .correlated => |record| self.request_id = record.request_id,
            .rejected => |record| self.request_id = record.request_id,
        }
        self.floor.init(operation);
    }

    pub fn value(self: *const PendingFailure) store_module.ModelFailure {
        return switch (self.kind) {
            .uncorrelated => .{ .uncorrelated = self.code.slice() },
            .unanswered => .{ .unanswered = .{ .code = self.code.slice(), .report = self.report, .evidence = self.evidence } },
            .correlated => .{ .correlated = .{ .code = self.code.slice(), .request_id = self.request_id, .report = self.report, .evidence = self.evidence } },
            .rejected => .{ .rejected = .{ .code = self.code.slice(), .request_id = self.request_id, .report = self.report, .diagnostic = self.diagnostic.slice(), .evidence = self.evidence } },
        };
    }
};

const ModelFailurePreparingSlot = struct {
    owner: AttemptOwner,
    response: provider.SealedResponse,

    pub fn deinit(self: *ModelFailurePreparingSlot) void {
        self.response.state(PendingFailure).floor.deinit();
        self.response.deinit();
    }
};

comptime {
    if (@sizeOf(ModelFailurePreparingSlot) > @sizeOf(ProviderSlot) or @alignOf(ModelFailurePreparingSlot) > @alignOf(ProviderSlot))
        @compileError("pending overflow failure exceeds an existing provider slot");
}

pub const ExecutionSlot = union(enum) {
    free,
    saving_failure: struct { token: execution.CustodyToken, binding: execution.CustodyBinding },
    model_preparing: ModelPreparingSlot,
    model_authenticating: ModelAuthenticatingSlot,
    model_refreshing: ModelRefreshingSlot,
    model_failure_preparing: ModelFailurePreparingSlot,
    provider: ProviderSlot,
    bash_preparing: BashPreparingSlot,
    bash: BashSlot,
    bash_prepared_cleanup: BashPreparedCleanupSlot,
    named_scratch: NamedScratchSlot,
};

const Shelf = enum { free, saving_failure, model_preparing, model_authenticating, model_refreshing, model_failure_preparing, launching, provider, bash_preparing, bash, bash_quiet, bash_prepared_cleanup, named_scratch };

fn shelfOf(slot: *const ExecutionSlot) Shelf {
    return switch (slot.*) {
        .free => .free,
        .saving_failure => .saving_failure,
        .model_preparing => .model_preparing,
        .model_authenticating => .model_authenticating,
        .model_refreshing => .model_refreshing,
        .model_failure_preparing => .model_failure_preparing,
        .provider => |*active| if (active.awaiting_sync != null) .launching else .provider,
        .bash_preparing => .bash_preparing,
        .bash => |*active| if (active.execution.awaitsEvents()) .bash_quiet else .bash,
        .bash_prepared_cleanup => .bash_prepared_cleanup,
        .named_scratch => .named_scratch,
    };
}

pub fn testExecution(leader: std.process.Child.Id, started: std.Io.Clock.Timestamp, timeout_ms: u64, exit_watch: ?std.posix.fd_t) bash.Execution {
    comptime std.debug.assert(@import("builtin").is_test);
    var lifecycle: @import("BashLifecycle.zig") = .start(started, timeout_ms);
    for ([_]@TypeOf(lifecycle).Stream{ .stdout, .stderr }) |stream| _ = lifecycle.apply(.{ .pipe = .{ .stream = stream, .read = .end, .at = started } });
    return .{
        .lifecycle = lifecycle,
        .leader = leader,
        .exit_watch = exit_watch,
        .pgid = leader,
        .pipes = .initFill(null),
        .stdout_capture = undefined,
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = timeout_ms,
        .faults = .{},
    };
}

test "a slot's shelf is its tag, except for a provider call waiting for a sync and a Bash command awaiting events" {
    const ticket: store_module.Ticket = .{ .lane = 0, .serial = undefined };
    const started: std.Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(1_000_000_000), .clock = .awake };
    const set: bash.ReadySet = try .open();
    defer set.close();
    const idle: bash.ReadySet = try .open();
    defer idle.close();
    var busy = testExecution(1, started, 100, null);
    var quiet = testExecution(1, started, 100, idle.handle);
    watchBash(&quiet, set, 0);
    const cases = [_]struct { slot: ExecutionSlot, shelf: Shelf }{
        .{ .slot = .free, .shelf = .free },
        .{ .slot = .{ .saving_failure = undefined }, .shelf = .saving_failure },
        .{ .slot = .{ .model_preparing = undefined }, .shelf = .model_preparing },
        .{ .slot = .{ .model_authenticating = undefined }, .shelf = .model_authenticating },
        .{ .slot = .{ .model_refreshing = undefined }, .shelf = .model_refreshing },
        .{ .slot = .{ .model_failure_preparing = undefined }, .shelf = .model_failure_preparing },
        .{ .slot = .{ .provider = .{ .owner = .{} } }, .shelf = .provider },
        .{ .slot = .{ .provider = .{ .owner = .{}, .awaiting_sync = ticket } }, .shelf = .launching },
        .{ .slot = .{ .bash_preparing = undefined }, .shelf = .bash_preparing },
        .{ .slot = .{ .bash = .{ .attempt = undefined, .execution = &busy } }, .shelf = .bash },
        .{ .slot = .{ .bash = .{ .attempt = undefined, .execution = &quiet } }, .shelf = .bash_quiet },
        .{ .slot = .{ .bash_prepared_cleanup = undefined }, .shelf = .bash_prepared_cleanup },
        .{ .slot = .{ .named_scratch = undefined }, .shelf = .named_scratch },
    };
    comptime std.debug.assert(cases.len == std.meta.fieldNames(ExecutionSlot).len + 2);
    for (cases) |case| try std.testing.expectEqual(case.shelf, shelfOf(&case.slot));
}

const SlotCustody = enum { free, attached, detached };

fn slotCustody(slot: *const ExecutionSlot) SlotCustody {
    return switch (slot.*) {
        .free => .free,
        .saving_failure, .model_preparing, .model_authenticating, .model_refreshing, .model_failure_preparing, .provider, .bash_preparing => .attached,
        .bash => |*active| switch (active.delivery) {
            .open => .attached,
            .closed => .detached,
        },
        .bash_prepared_cleanup, .named_scratch => .detached,
    };
}

fn slotToken(slot: *const ExecutionSlot) ?execution.CustodyToken {
    return switch (slot.*) {
        .free => null,
        .saving_failure => |*active| active.token,
        .model_preparing => |*active| active.token,
        .model_authenticating => |*active| active.owner.token,
        .model_refreshing => |*active| active.owner.token,
        .model_failure_preparing => |*active| active.owner.token,
        .provider => |*active| active.owner.token,
        .bash_preparing => |*active| active.attempt.token,
        .bash => |*active| active.attempt.token,
        .bash_prepared_cleanup => |*retained| retained.closing.token,
        .named_scratch => |*retained| retained.token,
    };
}

fn slotBinding(slot: *const ExecutionSlot) ?execution.CustodyBinding {
    return switch (slot.*) {
        .free, .bash_prepared_cleanup, .named_scratch => null,
        .saving_failure => |*active| active.binding,
        .model_preparing => |*active| .{ .model = active.binding },
        .model_authenticating => |*active| .{ .model = active.owner.binding },
        .model_refreshing => |*active| .{ .model = active.owner.binding },
        .model_failure_preparing => |*active| .{ .model = active.owner.binding },
        .provider => |*active| .{ .model = active.owner.binding },
        .bash_preparing => |*active| .{ .action = active.attempt.binding },
        .bash => |*active| .{ .action = active.attempt.binding },
    };
}

pub fn attachSlot(self: *Slots, token: execution.CustodyToken, permit: *store_module.DispatchPermit) !*ExecutionSlot {
    const slot = self.at(token.index);
    std.debug.assert(slot.* == .free);
    const binding = self.pool.attach(token, permit) catch |err| {
        self.pool.releaseUnused(token) catch unreachable;
        return err;
    };
    self.table.set(slot, .{ .model_preparing = .{ .token = token, .binding = binding } });
    self.changes +%= 1;
    return slot;
}

fn isActionSlot(slot: *const ExecutionSlot) bool {
    return switch (slot.*) {
        .bash_preparing, .bash, .bash_prepared_cleanup => true,
        else => false,
    };
}

pub fn moveSlot(
    self: *Slots,
    lifecycle: *server_host.Lifecycle,
    slot: *ExecutionSlot,
    comptime arm: std.meta.Tag(ExecutionSlot),
    payload: @FieldType(ExecutionSlot, @tagName(arm)),
) void {
    const token = slotToken(slot);
    const from = slotCustody(slot);
    const action = isActionSlot(slot) or comptime switch (arm) {
        .bash_preparing, .bash, .bash_prepared_cleanup => true,
        else => false,
    };
    self.table.set(slot, @unionInit(ExecutionSlot, @tagName(arm), payload));
    self.changes +%= 1;
    if (slotToken(slot)) |kept| std.debug.assert(token == null or std.meta.eql(kept, token.?));
    if (action) return;
    const to = slotCustody(slot);
    if (from == .attached and to != .attached) {
        std.debug.assert(!self.pool.holdsUndeliveredAction(token.?) or !lifecycle.launchAllowed());
        self.pool.detach(token.?) catch unreachable;
    }
    switch (to) {
        .attached => std.debug.assert(from == .attached),
        .detached => {},
        .free => self.pool.cleanupComplete(token.?) catch unreachable,
    }
}

const Search = union(enum) {
    saving_failure: execution.CustodyBinding,
    operation: u64,
    action: u64,
    binding: execution.CustodyBinding,
    transfer: *provider.Transfer,
    quiet: u32,
};

pub fn find(self: *Slots, key: Search) ?*ExecutionSlot {
    return switch (key) {
        .operation => |id| findOperation(&self.table, id),
        .action => |id| findAction(&self.table, id),
        .binding => |binding| findBinding(&self.table, binding, model_shelves ++ action_shelves),
        .saving_failure => |binding| findBinding(&self.table, binding, .{.saving_failure}),
        .transfer => |transfer| slotOfTransfer(&self.table, transfer),
        .quiet => |index| if (shelfOf(self.at(index)) == .bash_quiet) self.at(index) else null,
    };
}

const model_shelves = .{ .launching, .provider, .model_preparing, .model_authenticating, .model_refreshing, .model_failure_preparing };
const action_shelves = .{ .bash_preparing, .bash, .bash_quiet };

fn findOperation(slots: *SlotTable, operation_id: u64) ?*ExecutionSlot {
    inline for (model_shelves) |kind| {
        var walk = slots.each(kind);
        while (walk.next()) |slot| if (slotBinding(slot).?.model.operation_id == operation_id) return slot;
    }
    return null;
}

pub const RunningOperations = struct {
    ids: []const u64 = &.{},

    pub fn collect(slots: *Slots, allocator: std.mem.Allocator) !RunningOperations {
        var count: usize = 0;
        inline for (model_shelves) |kind| count += slots.table.count(kind);
        const ids = try allocator.alloc(u64, count);
        var filled: usize = 0;
        inline for (model_shelves) |kind| {
            var walk = slots.each(kind);
            while (walk.next()) |slot| : (filled += 1) ids[filled] = slotBinding(slot).?.model.operation_id;
        }
        std.debug.assert(filled == count);
        std.mem.sortUnstable(u64, ids, {}, std.sort.asc(u64));
        return .{ .ids = ids };
    }

    pub fn deinit(self: RunningOperations, allocator: std.mem.Allocator) void {
        allocator.free(self.ids);
    }

    pub fn filter(self: *const RunningOperations) store_module.ActiveOperationFilter {
        return .{ .context = self, .containsFn = contains, .maximum_exclusions = self.ids.len };
    }

    fn contains(context: *const anyopaque, operation_id: u64) bool {
        const self: *const RunningOperations = @ptrCast(@alignCast(context));
        return std.sort.binarySearch(u64, self.ids, operation_id, orderId) != null;
    }

    fn orderId(wanted: u64, held: u64) std.math.Order {
        return std.math.order(wanted, held);
    }
};

test "running operations hold exactly the model calls that own a slot" {
    var entries: [6]Entry = @splat(.{});
    var slots: Slots = .{ .table = .of(&entries), .pool = undefined };
    const token: execution.CustodyToken = .{ .index = 0, .generation = 1 };
    for ([_]u64{ 9, 2, 5 }, 0..) |operation, index| {
        slots.table.set(slots.at(index), .{ .model_preparing = .{ .token = token, .binding = .{ .session = @splat(1), .turn_id = 1, .operation_id = operation, .attempt_ordinal = 1 } } });
    }
    const found: RunningOperations = try .collect(&slots, std.testing.allocator);
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u64, &.{ 2, 5, 9 }, found.ids);
    for (0..11) |operation| try std.testing.expectEqual(operation == 2 or operation == 5 or operation == 9, found.filter().contains(operation));
}

fn findAction(slots: *SlotTable, action_id: u64) ?*ExecutionSlot {
    inline for (action_shelves) |kind| {
        var walk = slots.each(kind);
        while (walk.next()) |slot| if (slotBinding(slot).?.action.action_id == action_id) return slot;
    }
    return null;
}

fn findBinding(slots: *SlotTable, binding: execution.CustodyBinding, comptime shelves: anytype) ?*ExecutionSlot {
    inline for (shelves) |kind| {
        var walk = slots.each(kind);
        while (walk.next()) |slot| if (std.meta.eql(slotBinding(slot).?, binding)) return slot;
    }
    return null;
}

test "loops can hold the same binding at the same index independently" {
    var records: [2][1]execution.CustodyRecord = @splat(@splat(.{}));
    var entries: [2][1]Entry = undefined;
    var pools: [2]execution.CustodyPool = undefined;
    var loops: [2]Slots = undefined;
    const model: store_module.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 };
    var lifecycle: server_host.Lifecycle = .{ .io = std.testing.io, .lease = undefined };
    var probes: server_host.Probes = .{};
    const shared = .{ .lifecycle = &lifecycle, .probes = &probes };
    for (&loops, &pools, &records, &entries) |*loop, *pool, *storage, *rows| {
        pool.* = .initialize(storage);
        loop.* = .{ .pool = pool, .table = testSlots(rows, &.{}) };
        var permit: store_module.DispatchPermit = .{ .binding = model };
        const slot = try loop.attachSlot(loop.take().?, &permit);
        try std.testing.expectEqual(loop.at(0), slot);
    }
    loops[0].release(loops[0].at(0), &shared);
    try std.testing.expect(loops[0].find(.{ .binding = .{ .model = model } }) == null);
    try std.testing.expectEqual(loops[1].at(0), loops[1].find(.{ .binding = .{ .model = model } }).?);
    try std.testing.expectEqual(@as(u64, 1), loops[1].status().revision);
    try std.testing.expectEqual(@as(usize, 0), loops[1].freeSlots());
    loops[1].release(loops[1].at(0), &shared);
    for (&loops) |*loop| try std.testing.expectEqual(@as(usize, 1), loop.freeSlots());
}

test "slot lookup matches the entire binding even when IDs overlap" {
    const model: store_module.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 };
    const action: store_module.ActionAttemptBinding = .{ .session = model.session, .turn_id = 1, .parent_operation_id = 2, .action_id = 2 };
    var entries: [3]SlotTable.Entry = undefined;
    var slots = testSlots(&entries, &.{
        .free,
        .{ .provider = .{ .owner = .{ .binding = model } } },
        .{ .bash_preparing = .{ .attempt = .{ .parts = undefined, .token = undefined, .labels = undefined, .background_after_ms = null, .binding = action } } },
    });
    var retry = model;
    retry.attempt_ordinal += 1;
    var other = action;
    other.parent_operation_id += 1;
    const cases = [_]struct { binding: execution.CustodyBinding, expected: ?*ExecutionSlot }{
        .{ .binding = .{ .model = model }, .expected = slots.at(1) },
        .{ .binding = .{ .action = action }, .expected = slots.at(2) },
        .{ .binding = .{ .model = retry }, .expected = null },
        .{ .binding = .{ .action = other }, .expected = null },
    };
    var owner: Slots = .{ .pool = undefined, .table = slots };
    for (cases) |case| try std.testing.expectEqual(case.expected, owner.find(.{ .binding = case.binding }));
}

fn slotOfTransfer(slots: *SlotTable, transfer: *provider.Transfer) ?*ExecutionSlot {
    const base = @intFromPtr(slots.entries().ptr);
    const address = @intFromPtr(transfer);
    if (address < base or address >= base + slots.entries().len * @sizeOf(SlotTable.Entry)) return null;
    const slot = slots.at((address - base) / @sizeOf(SlotTable.Entry));
    if (slot.* != .provider or &slot.provider.transfer != transfer) return null;
    return slot;
}

pub fn dueBash(self: *Slots, now: std.Io.Clock.Timestamp) ?DueBash {
    if (now.raw.nanoseconds < self.quiet_deadline_ns) return null;
    self.quiet_deadline_ns = std.math.maxInt(i96);
    return .{ .slots = self, .now = now, .walk = self.each(.bash_quiet) };
}

const DueBash = struct {
    slots: *Slots,
    now: std.Io.Clock.Timestamp,
    walk: SlotTable.Iterator,

    pub fn next(self: *DueBash) ?*ExecutionSlot {
        while (self.walk.next()) |slot| {
            if (slot.bash.execution.due(self.now)) return slot;
            self.slots.lowerQuietDeadline(slot);
        }
        return null;
    }
};

fn lowerQuietDeadline(self: *Slots, slot: *const ExecutionSlot) void {
    self.quiet_deadline_ns = @min(self.quiet_deadline_ns, slot.bash.execution.deadlineNs());
}

pub fn changeBash(self: *Slots, slot: *ExecutionSlot, comptime method: anytype, args: anytype) @typeInfo(@TypeOf(method)).@"fn".return_type.? {
    const Change = struct {
        args: @TypeOf(args),
        result: @typeInfo(@TypeOf(method)).@"fn".return_type.? = undefined,

        fn apply(change: *@This(), changed: *ExecutionSlot) void {
            change.result = @call(.auto, method, .{changed.bash.execution} ++ change.args);
        }
    };
    var change: Change = .{ .args = args };
    self.table.update(slot, &change, Change.apply);
    if (shelfOf(slot) == .bash_quiet) self.lowerQuietDeadline(slot);
    return change.result;
}

pub fn startBash(self: *Slots, lifecycle: *server_host.Lifecycle, slot: *ExecutionSlot, command: *bash.Execution, ready: ?bash.ReadySet) void {
    const preparing = &slot.bash_preparing;
    self.moveSlot(lifecycle, slot, .bash, .{
        .attempt = preparing.attempt,
        .execution = command,
    });
    if (ready) |set| self.changeBash(slot, watchBash, .{ set, @as(u32, @intCast(self.indexOf(slot))) });
}

test "automatic background selects running Bash while a command exits and another awaits the Store" {
    const started = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    const before_pause = std.Io.Timestamp.fromNanoseconds(24 * std.time.ns_per_s).withClock(.awake);
    const after_pause = std.Io.Timestamp.fromNanoseconds(31 * std.time.ns_per_s).withClock(.awake);
    const home: store_slice.Home = .{ .index = 0, .count = 1 };
    var records: [3]execution.CustodyRecord = @splat(.{});
    var pool = execution.CustodyPool.initialize(&records);
    var entries: [3]Entry = undefined;
    var slots: Slots = .{ .pool = &pool, .table = testSlots(&entries, &.{}) };
    var commands = [_]bash.Execution{ testExecution(1, started, 60_000, null), testExecution(2, started, 60_000, null), testExecution(3, started, 60_000, null) };
    var tokens: [3]execution.CustodyToken = undefined;
    var bindings: [3]store_module.ActionAttemptBinding = undefined;
    for (&tokens, &bindings, &commands, 0..) |*token, *binding, *command, index| {
        token.* = slots.take().?;
        var permit: store_module.ActionDispatchPermit = .{ .binding = .{ .session = switch (index) {
            0 => "abcdef".*,
            1 => "bcdefg".*,
            else => "cdefgh".*,
        }, .turn_id = 1, .parent_operation_id = 2, .action_id = index + 1 } };
        binding.* = try pool.attach(token.*, &permit);
        try pool.consumeLaunchAuthority(token.*, .{ .action = binding.* }, started, 30_000);
        slots.table.set(slots.at(token.index), .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = token.*, .labels = undefined, .binding = binding.*, .background_after_ms = 30_000 },
            .execution = command,
        } });
    }
    try std.testing.expectEqual(null, slots.nextBackgroundDue(before_pause, home));

    const draining = &commands[0].lifecycle;
    draining.* = .start(started, 60_000);
    _ = draining.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = after_pause, .check_group = true } });
    _ = draining.apply(.{ .group_checked = .{ .alone = true, .at = after_pause } });
    _ = draining.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = after_pause } });
    _ = draining.apply(.group_absent);
    _ = draining.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 2 * bash.copy_window_bytes } });
    _ = draining.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = after_pause } });

    const exiting = &commands[1].lifecycle;
    _ = exiting.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = after_pause, .check_group = true } });
    _ = exiting.apply(.group_check_asked);
    try std.testing.expectEqual(bindings[2], slots.nextBackgroundDue(after_pause, home).?);
    try std.testing.expectEqual(null, slots.nextBackgroundDue(after_pause, home));
    for (0..2) |_| {
        _ = draining.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .bytes = bash.copy_window_bytes }, .at = after_pause } });
        try std.testing.expectEqual(null, slots.nextBackgroundDue(after_pause, home));
    }
    _ = draining.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = after_pause } });
    try std.testing.expect(commands[0].retired());

    const finished = slots.at(tokens[0].index);
    finished.bash.completed = .{ .slot = tokens[0].index };
    var ready: std.DoublyLinkedList = .{};
    ready.append(&finished.bash.completed.?.node);

    const cutoff = exiting.process.grace.kill_at;
    try std.testing.expectEqual(bindings[1], slots.nextBackgroundDue(cutoff, home).?);
    try std.testing.expectEqual(null, slots.nextBackgroundDue(cutoff, home));
    try std.testing.expectEqual(&finished.bash.completed.?.node, ready.popFirst().?);
    try pool.checkAttached(tokens[0], .{ .action = bindings[0] });
    try std.testing.expect(slots.claimTerminalDelivery(tokens[0]));
    try pool.detach(tokens[0]);
    try pool.cleanupComplete(tokens[0]);
    try std.testing.expectEqual(@as(usize, 1), slots.freeSlots());
}

test "quiet Bash deadlines retain their order and expire exactly once across the full timeout range" {
    const last_ms = std.math.maxInt(u64) / std.time.ns_per_ms;
    const started = std.Io.Timestamp.fromNanoseconds(std.math.maxInt(u64) % std.time.ns_per_ms).withClock(.awake);
    const timeouts = [_]u64{ std.math.maxInt(i64), last_ms + 1, last_ms, 10 };
    var entries: [timeouts.len]Entry = undefined;
    var slots: Slots = .{ .table = testSlots(&entries, &.{}), .pool = undefined };
    var lifecycle: server_host.Lifecycle = undefined;
    const ready = try bash.ReadySet.open();
    defer ready.close();
    var commands: [timeouts.len]bash.Execution = undefined;
    var watches: [timeouts.len]?bash.ReadySet = @splat(null);
    defer for (watches) |watch| if (watch) |set| set.close();
    for (timeouts, 0..) |ms, index| {
        watches[index] = try bash.ReadySet.open();
        commands[index] = testExecution(1, started, ms, watches[index].?.handle);
        const slot = slots.at(index);
        slots.table.set(slot, .{ .bash_preparing = .{ .attempt = .{
            .parts = undefined,
            .token = .{ .index = @intCast(index), .generation = 1 },
            .labels = undefined,
            .background_after_ms = null,
            .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 1, .action_id = index },
        } } });
        slots.startBash(&lifecycle, slot, &commands[index], ready);
    }

    const Service = struct {
        fn expire(command: *bash.Execution, now: std.Io.Clock.Timestamp) ?bash.Execution.TimeoutAction {
            command.faults.lifecycle = .signal;
            return command.applyDueDeadline(now);
        }
    };
    var remaining: usize = timeouts.len;
    while (remaining > 0) {
        remaining -= 1;
        const expected_ns = started.raw.nanoseconds + @as(i96, timeouts[remaining]) * std.time.ns_per_ms;
        const before = std.Io.Timestamp.fromNanoseconds(expected_ns - 1).withClock(.awake);
        const now = std.Io.Timestamp.fromNanoseconds(expected_ns).withClock(.awake);
        try std.testing.expect(slots.dueBash(before) == null);
        var due = slots.dueBash(now) orelse return error.TestExpectedResult;
        const slot = due.next() orelse return error.TestExpectedResult;
        try std.testing.expectEqual(slots.at(remaining), slot);
        const expiry = slots.changeBash(slot, Service.expire, .{now}) orelse return error.TestExpectedResult;
        try std.testing.expectEqual(expected_ns, expiry.deadline_ns);
        try std.testing.expect(expiry.signal_failed);
        try std.testing.expect(due.next() == null);
        try std.testing.expect(slots.dueBash(now) == null);
    }
}

test "Bash deadline traces report the original nanoseconds at launch and after late service" {
    const started = std.Io.Timestamp.fromNanoseconds(551_615).withClock(.awake);
    var command = testExecution(1, started, std.math.maxInt(i64), null);
    command.faults.lifecycle = .signal;
    const established = command.deadlineNs();
    const late = std.Io.Timestamp.fromNanoseconds(established + 1).withClock(.awake);
    const expiry = command.applyDueDeadline(late) orelse return error.TestExpectedResult;
    const binding: store_module.ActionAttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 1, .action_id = 1 };
    var probes = server_host.Probes.init(std.testing.io, .{ .phase_trace = true });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(std.testing.io, "trace", .{ .read = true });
    defer output.close(std.testing.io);
    const saved = std.c.dup(2);
    if (saved < 0) return error.TestRedirectFailed;
    defer _ = std.c.close(saved);
    {
        if (std.c.dup2(output.handle, 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved, 2) == 2);
        probes.traceActionDeadline("bash_deadline_established", established, false, binding);
        probes.traceActionDeadline("bash_deadline_serviced", expiry.deadline_ns, expiry.signal_failed, binding);
    }
    var bytes: [1024]u8 = undefined;
    const written = bytes[0..try output.readPositionalAll(std.testing.io, &bytes, 0)];
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, written, "\"deadline_ns\":\"9223372036854775807551615\""));
}

fn watchBash(command: *bash.Execution, set: bash.ReadySet, token: u32) void {
    set.watch(command, token);
}

pub fn setLaunchTicket(self: *Slots, slot: *ExecutionSlot, awaited: ?store_module.Ticket) void {
    self.table.update(slot, awaited, struct {
        fn apply(ticket: ?store_module.Ticket, changed: *ExecutionSlot) void {
            changed.provider.awaiting_sync = ticket;
        }
    }.apply);
}

pub const Release = enum { shutdown, superseded };

const SlotRelease = enum { keep, cancel_preparation, flag_cancelled, drop_auth_request, finish, drop_failure, drop_transfer, discard_bash, stop_bash };

fn slotRelease(kind: std.meta.Tag(ExecutionSlot), why: Release) SlotRelease {
    return switch (kind) {
        .free, .bash_prepared_cleanup, .named_scratch => .keep,
        .saving_failure => if (why == .shutdown) .finish else .keep,
        .model_preparing => .cancel_preparation,
        .model_authenticating => if (why == .shutdown) .drop_auth_request else .flag_cancelled,
        .model_refreshing => if (why == .shutdown) .finish else .flag_cancelled,
        .model_failure_preparing => .drop_failure,
        .provider => .drop_transfer,
        .bash_preparing => .discard_bash,
        .bash => if (why == .shutdown) .stop_bash else .keep,
    };
}

test "a superseded launch lets go only of work not yet running, and a shutdown of everything" {
    for ([_]struct { std.meta.Tag(ExecutionSlot), SlotRelease, SlotRelease }{
        .{ .provider, .drop_transfer, .drop_transfer },
        .{ .bash, .keep, .stop_bash },
        .{ .bash_preparing, .discard_bash, .discard_bash },
        .{ .model_authenticating, .flag_cancelled, .drop_auth_request },
        .{ .model_refreshing, .flag_cancelled, .finish },
        .{ .saving_failure, .keep, .finish },
    }) |case| {
        const kind, const superseded, const shutdown = case;
        try std.testing.expectEqual(superseded, slotRelease(kind, .superseded));
        try std.testing.expectEqual(shutdown, slotRelease(kind, .shutdown));
    }
}

const Cleanup = enum { done, dropped_transfer, cancel_preparation, drop_auth_request, discard_bash };

pub fn cancel(self: *Slots, slot: *ExecutionSlot, why: Release, shared: anytype) Cleanup {
    switch (slotRelease(slot.*, why)) {
        .keep => {},
        .cancel_preparation => return .cancel_preparation,
        .drop_auth_request => return .drop_auth_request,
        .discard_bash => return .discard_bash,
        .flag_cancelled => switch (slot.*) {
            .model_authenticating => |*active| active.cancelled = true,
            .model_refreshing => |*active| active.cancelled = true,
            else => unreachable,
        },
        .finish => self.release(slot, shared),
        .drop_failure => {
            slot.model_failure_preparing.deinit();
            self.release(slot, shared);
        },
        .drop_transfer => {
            slot.provider.transfer.deinit();
            self.release(slot, shared);
            return .dropped_transfer;
        },
        .stop_bash => if (!slot.bash.execution.retired()) {
            self.changeBash(slot, bash.Execution.requestInfrastructureShutdown, .{std.Io.Clock.Timestamp.now(shared.io, .awake)});
        },
    }
    return .done;
}

pub fn retire(self: *Slots, slot: *ExecutionSlot, run: anytype) void {
    if (slotBinding(slot)) |binding| {
        if (run.awaitingFailure(binding)) return self.moveSlot(run.shared.lifecycle, slot, .saving_failure, .{ .token = slotToken(slot).?, .binding = binding });
    }
    self.release(slot, &run.shared);
}

fn release(self: *Slots, slot: *ExecutionSlot, shared: anytype) void {
    const traced = if (shared.probes.hooks.phase_trace) self.pool.binding(slotToken(slot).?) catch unreachable else null;
    switch (slot.*) {
        .bash_preparing => |*active| {
            const closing = active.attempt.close();
            self.moveSlot(shared.lifecycle, slot, .free, {});
            closing.finish();
        },
        else => self.moveSlot(shared.lifecycle, slot, .free, {}),
    }
    if (traced) |binding| switch (binding) {
        .model => |model| shared.probes.traceOperation("cleanup_completed", model),
        .action => |action| shared.probes.traceAction("cleanup_completed", action),
    };
}

pub fn checkSlotCustodyAgreement(slots: []const SlotTable.Entry, custody: *execution.CustodyPool, mcp: ?*const server_mcp.Calls) !void {
    var represented: usize = 0;
    for (slots, 0..) |*slot_entry, i| {
        const slot = &slot_entry.slot;
        const token = slotToken(slot) orelse continue;
        switch (slotCustody(slot)) {
            .free => unreachable,
            .attached => try custody.checkAttached(token, slotBinding(slot).?),
            .detached => try custody.checkDetached(token, slotBinding(slot)),
        }
        represented += 1;
        if (mcp) |calls| if (calls.holdsToken(token)) return error.DuplicateExecutionToken;
        for (slots[i + 1 ..]) |*later| {
            const other = slotToken(&later.slot) orelse continue;
            if (other.index == token.index and other.generation == token.generation) return error.DuplicateExecutionToken;
        }
    }
    if (mcp) |calls| represented += try calls.checkCustody(custody);
    if (represented != custody.occupied()) return error.OrphanedExecutionCustody;
}

pub fn checkSharedPreparation(
    slots: []const SlotTable.Entry,
    model_preparations: []const ?*model_adapter.Preparation,
    bash_preparation: ?*const bash.Preparation,
) !void {
    std.debug.assert(model_preparations.len <= store_module.max_lanes);
    var model_slots: [store_module.max_lanes]?store_module.AttemptBinding = @splat(null);
    var bash_slot: ?store_module.ActionAttemptBinding = null;
    for (slots) |*entry| switch (entry.slot) {
        .model_preparing => |*active| if (!active.queued) {
            if (model_preparations.len == 0) return error.PreparationOwnershipMismatch;
            const lane = store_slice.home(&active.binding.session, @intCast(model_preparations.len));
            if (model_slots[lane] != null) return error.PreparationOwnershipMismatch;
            model_slots[lane] = active.binding;
        },
        .bash_preparing => |*active| if (active.stage == .preparing) {
            if (bash_slot != null) return error.PreparationOwnershipMismatch;
            bash_slot = active.attempt.binding;
        },
        else => {},
    };
    for (model_preparations, model_slots[0..model_preparations.len]) |maybe_preparation, model_slot| {
        if (maybe_preparation) |preparation| {
            const binding = model_slot orelse return error.PreparationOwnershipMismatch;
            try preparation.checkIntegrity(binding);
        } else if (model_slot != null) {
            return error.PreparationOwnershipMismatch;
        }
    }
    if (bash_slot) |slot_binding| {
        const preparation = bash_preparation orelse return error.PreparationOwnershipMismatch;
        if (preparation.action_id != slot_binding.action_id) return error.PreparationOwnershipMismatch;
    }
}

pub fn testSlots(entries: []SlotTable.Entry, initial: []const ExecutionSlot) SlotTable {
    comptime std.debug.assert(@import("builtin").is_test);
    for (entries) |*entry| entry.* = .{};
    var table: SlotTable = .of(entries);
    for (initial, 0..) |slot, index| table.set(table.at(index), slot);
    return table;
}

pub fn testEntries(comptime n: usize, slots: [n]ExecutionSlot) [n]SlotTable.Entry {
    comptime std.debug.assert(@import("builtin").is_test);
    var entries: [n]SlotTable.Entry = undefined;
    for (&entries, slots) |*entry, slot| entry.* = .{ .slot = slot };
    return entries;
}

test "execution slots change only through attachSlot and moveSlot" {
    const source = @embedFile("server_execution.zig") ++ "\n" ++ @embedFile("server_execution_slots.zig");
    var production: std.ArrayList(u8) = .empty;
    defer production.deinit(std.testing.allocator);
    var rest: []const u8 = source;
    while (std.mem.indexOf(u8, rest, "\ntest \"")) |start| {
        try production.appendSlice(std.testing.allocator, rest[0..start]);
        const end = std.mem.indexOfPos(u8, rest, start, "\n}\n") orelse return error.UnterminatedTest;
        rest = rest[end + 2 ..];
    }
    try production.appendSlice(std.testing.allocator, rest);
    const code = production.items;
    inline for (.{ ".slots.table", ".slots.pool", ".slots.changes", ".slots.quiet_deadline_ns" }) |field| {
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, field));
    }
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "self.table" ++ ".set("));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, "slot.*" ++ " = "));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "self.changes" ++ " +%= 1;"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "self.table" ++ ".update("));
    for ([_][]const u8{ "service(", "requestStop(", "requestInfrastructureShutdown(", "askedGroupCheck(", "answerGroupCheck(" }) |change| {
        var path: [64]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, try std.fmt.bufPrint(&path, "execution.{s}", .{change})));
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "provider.awaiting_sync" ++ " = "));
    inline for (comptime std.meta.fieldNames(ExecutionSlot)) |arm| {
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, " = ." ++ arm ++ ";"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, " = .{ ." ++ arm ++ " ="));
    }
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, "]" ++ " = ."));
}

test "a completed Transfer finds its own slot and nothing else" {
    var entries: [3]SlotTable.Entry = undefined;
    var slots = testSlots(&entries, &.{ .free, .{ .provider = .{ .owner = .{} } }, .{ .provider = .{ .owner = .{} } } });
    try std.testing.expectEqual(slots.at(1), slotOfTransfer(&slots, &slots.at(1).provider.transfer).?);
    try std.testing.expectEqual(slots.at(2), slotOfTransfer(&slots, &slots.at(2).provider.transfer).?);
    var first_only = testSlots(entries[0..1], &.{});
    try std.testing.expect(slotOfTransfer(&first_only, &slots.at(1).provider.transfer) == null);
    const stale = &slots.at(2).provider.transfer;
    slots.set(slots.at(2), .free);
    try std.testing.expect(slotOfTransfer(&slots, stale) == null);
}

test "execution slots agree with custody across the complete population" {
    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);

    var model_permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const model_token = custody.reserve().?;
    const model_binding = try custody.attach(model_token, &model_permit);
    var action_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 1,
        .action_id = 2,
    } };
    const action_token = custody.reserve().?;
    const action_binding = try custody.attach(action_token, &action_permit);

    var slots = testEntries(2, .{
        .{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } },
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = action_token, .labels = undefined, .background_after_ms = null, .binding = action_binding },
            .execution = undefined,
        } },
    });
    try checkSlotCustodyAgreement(&slots, &custody, null);

    slots[0].slot = .{ .provider = .{ .owner = .{
        .token = model_token,
        .binding = .{ .session = "abcdef".*, .turn_id = 9, .operation_id = 9, .attempt_ordinal = 9 },
    } } };
    try std.testing.expectError(error.ForeignLaunchAuthority, checkSlotCustodyAgreement(&slots, &custody, null));
    slots[0].slot = .{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } };
    try checkSlotCustodyAgreement(&slots, &custody, null);

    var orphan = testEntries(2, .{
        .{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } },
        .free,
    });
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&orphan, &custody, null));
    try custody.detach(action_token);
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&orphan, &custody, null));
    var empty = testEntries(2, .{ .free, .free });
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&empty, &custody, null));
    try custody.cleanupComplete(action_token);
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&empty, &custody, null));
    try custody.detach(model_token);
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&empty, &custody, null));
    try custody.cleanupComplete(model_token);
    try checkSlotCustodyAgreement(&empty, &custody, null);

    const retoken = custody.reserve().?;
    var repermit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 3,
        .operation_id = 3,
        .attempt_ordinal = 1,
    } };
    const rebinding = try custody.attach(retoken, &repermit);
    var shared = testEntries(2, .{
        .{ .provider = .{ .owner = .{ .token = retoken, .binding = rebinding } } },
        .{ .provider = .{ .owner = .{ .token = retoken, .binding = rebinding } } },
    });
    try std.testing.expectError(error.DuplicateExecutionToken, checkSlotCustodyAgreement(&shared, &custody, null));

    try custody.detach(retoken);
    try custody.cleanupComplete(retoken);
    const reused = custody.reserve().?;
    var reused_permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .operation_id = 2,
        .attempt_ordinal = 1,
    } };
    const reused_binding = try custody.attach(reused, &reused_permit);
    var stale = testEntries(1, .{
        .{ .provider = .{ .owner = .{ .token = retoken, .binding = rebinding } } },
    });
    try std.testing.expectError(error.StaleCustody, checkSlotCustodyAgreement(&stale, &custody, null));
    var current = testEntries(1, .{
        .{ .provider = .{ .owner = .{ .token = reused, .binding = reused_binding } } },
    });
    try checkSlotCustodyAgreement(&current, &custody, null);
    try custody.detach(reused);
    try custody.cleanupComplete(reused);
}

test "closed Bash payloads keep their typed binding identity" {
    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const now = std.Io.Clock.Timestamp.now(std.testing.io, .awake);

    var first_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 1,
        .action_id = 1,
    } };
    const first_token = custody.reserve().?;
    const first_binding = try custody.attach(first_token, &first_permit);
    var second_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .parent_operation_id = 2,
        .action_id = 2,
    } };
    const second_token = custody.reserve().?;
    const second_binding = try custody.attach(second_token, &second_permit);
    try custody.detach(first_token);
    try custody.detach(second_token);

    var slots = testEntries(2, .{
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = first_token, .labels = undefined, .background_after_ms = null, .binding = first_binding },
            .execution = undefined,
            .delivery = .{ .closed = .{ .closing = .{ .custody = &custody, .token = first_token }, .reclaim_at = now } },
        } },
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = second_token, .labels = undefined, .background_after_ms = null, .binding = second_binding },
            .execution = undefined,
            .delivery = .{ .closed = .{ .closing = .{ .custody = &custody, .token = second_token }, .reclaim_at = now } },
        } },
    });
    try checkSlotCustodyAgreement(&slots, &custody, null);

    slots[0].slot.bash.attempt.token = second_token;
    slots[1].slot.bash.attempt.token = first_token;
    try std.testing.expectError(error.ForeignLaunchAuthority, checkSlotCustodyAgreement(&slots, &custody, null));
    slots[0].slot.bash.attempt.token = first_token;
    slots[1].slot.bash.attempt.token = second_token;
    try checkSlotCustodyAgreement(&slots, &custody, null);
    try custody.cleanupComplete(first_token);
    try custody.cleanupComplete(second_token);
}

test "preparing slots belong to their live preparations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, database, root);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{});
    defer directory.close(std.testing.io);
    const workspace = workspace_buffer[0..try directory.realPath(std.testing.io, &workspace_buffer)];
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set("prep-belong-config");
    command.configuration.workspace.state = .value;
    try command.configuration.workspace.value.set(workspace);
    command.configuration.provider.state = .value;
    try command.configuration.provider.value.set("codex");
    command.configuration.model.state = .value;
    try command.configuration.model.value.set("model-a");
    command.configuration.tools = try .of(&.{ "bash", "web_search" });
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    command.configuration.compaction_trigger.state = .value;
    try command.configuration.compaction_trigger.value.set("115200");
    command.configuration.reasoning_effort.state = .explicit_null;
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    const file = try tmp.dir.createFile(std.testing.io, "prep-belong-message", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "hello");
    try file.sync(std.testing.io);
    var message: wire_request.MessageCommand = .{};
    try message.key.set("prep-belong-key");
    message.session = configured.accepted.session;
    message.text = .{
        .state = .value,
        .file = file,
        .length = 5,
        .digest = protocol.contentDigest("hello"),
    };
    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
    var admitted = (try storage.admitNextModelAttempt(.{})).?;
    const binding_a = try admitted.permit.consume();

    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var preparation: model_adapter.Preparation = undefined;
    preparation.page.open(binding_a);
    try preparation.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained);
    var preparation_active = true;
    defer if (preparation_active) preparation.cancel();

    var records: [1]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const token = custody.reserve().?;
    var permit_b = store_module.DispatchPermit{ .binding = .{
        .session = binding_a.session,
        .turn_id = binding_a.turn_id + 100,
        .operation_id = binding_a.operation_id + 100,
        .attempt_ordinal = binding_a.attempt_ordinal,
    } };
    const binding_b = try custody.attach(token, &permit_b);
    var mismatched = testEntries(1, .{
        .{ .model_preparing = .{ .token = token, .binding = binding_b } },
    });
    try checkSlotCustodyAgreement(&mismatched, &custody, null);
    try std.testing.expectError(error.PreparationBindingMismatch, checkSharedPreparation(&mismatched, &.{&preparation}, null));

    var matched = testEntries(1, .{
        .{ .model_preparing = .{ .token = token, .binding = binding_a } },
    });
    try custody.detach(token);
    try custody.cleanupComplete(token);
    const retoken = custody.reserve().?;
    var permit_a = store_module.DispatchPermit{ .binding = binding_a };
    const attached_a = try custody.attach(retoken, &permit_a);
    matched[0].slot = .{ .model_preparing = .{ .token = retoken, .binding = attached_a } };
    try checkSlotCustodyAgreement(&matched, &custody, null);
    try checkSharedPreparation(&matched, &.{&preparation}, null);

    var empty = testEntries(1, .{.free});
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&empty, &.{&preparation}, null));
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&matched, &.{}, null));
    try checkSharedPreparation(&empty, &.{}, null);
    var model_lanes = testEntries(3, .{
        .{ .model_preparing = .{ .token = retoken, .binding = attached_a, .queued = true } },
        .{ .model_preparing = .{ .token = retoken, .binding = attached_a } },
        .{ .model_preparing = .{ .token = retoken, .binding = attached_a, .queued = true } },
    });
    try checkSharedPreparation(&model_lanes, &.{&preparation}, null);
    model_lanes[0].slot.model_preparing.queued = false;
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&model_lanes, &.{&preparation}, null));
    for (&model_lanes) |*lane| lane.slot.model_preparing.queued = true;
    try checkSharedPreparation(&model_lanes, &.{}, null);
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&model_lanes, &.{&preparation}, null));

    var bash_preparation = bash.Preparation{
        .scratch = .{ .io = std.testing.io, .path = root, .budget = undefined },
        .allocator = std.testing.allocator,
        .session = .{},
        .store_selector = root,
        .workspace = .{},
        .bash_path = server_host.default_bash_path,
        .timeout_ms = 1,
        .action_id = 7,
        .faults = .{},
        .source = undefined,
    };
    var bash_matched = testEntries(1, .{
        .{ .bash_preparing = .{ .attempt = .{ .parts = undefined, .token = retoken, .labels = undefined, .background_after_ms = null, .binding = .{
            .session = "abcdef".*,
            .turn_id = 1,
            .parent_operation_id = 1,
            .action_id = 7,
        } }, .stage = .preparing } },
    });
    try checkSharedPreparation(&bash_matched, &.{}, &bash_preparation);
    bash_matched[0].slot.bash_preparing.attempt.binding.action_id = 8;
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&bash_matched, &.{}, &bash_preparation));
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&bash_matched, &.{}, null));
    var lanes = testEntries(3, .{
        .{ .bash_preparing = bash_matched[0].slot.bash_preparing },
        .{ .bash_preparing = bash_matched[0].slot.bash_preparing },
        .{ .bash_preparing = bash_matched[0].slot.bash_preparing },
    });
    for (&lanes) |*lane| lane.slot.bash_preparing.attempt.binding.action_id = 7;
    lanes[1].slot.bash_preparing.stage = .queued;
    lanes[2].slot.bash_preparing.stage = .parked;
    try checkSharedPreparation(&lanes, &.{}, &bash_preparation);
    lanes[1].slot.bash_preparing.stage = .preparing;
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&lanes, &.{}, &bash_preparation));
    lanes[1].slot.bash_preparing.stage = .queued;
    lanes[0].slot.bash_preparing.stage = .parked;
    try checkSharedPreparation(&lanes, &.{}, null);

    try custody.detach(retoken);
    try custody.cleanupComplete(retoken);
    preparation.cancel();
    preparation_active = false;
}

test "model preparation ownership is checked per Store lane" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const binding_zero: store_module.AttemptBinding = .{ .session = "000001".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 };
    const binding_one: store_module.AttemptBinding = .{ .session = "aaaaaa".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 };

    var used: std.atomic.Value(u64) = .init(0);
    var retained_zero: ?named_scratch.Owner = null;
    var retained_one: ?named_scratch.Owner = null;
    var preparation_zero: model_adapter.Preparation = undefined;
    preparation_zero.page.open(binding_zero);
    try preparation_zero.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained_zero);
    var zero_active = true;
    defer if (zero_active) preparation_zero.cancel();
    var preparation_one: model_adapter.Preparation = undefined;
    preparation_one.page.open(binding_one);
    try preparation_one.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained_one);
    var one_active = true;
    defer if (one_active) preparation_one.cancel();

    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const token_zero = custody.reserve().?;
    const token_one = custody.reserve().?;
    var permit_zero = store_module.DispatchPermit{ .binding = binding_zero };
    var permit_one = store_module.DispatchPermit{ .binding = binding_one };
    const attached_zero = try custody.attach(token_zero, &permit_zero);
    const attached_one = try custody.attach(token_one, &permit_one);
    var custody_slots = testEntries(2, .{
        .{ .model_preparing = .{ .token = token_zero, .binding = attached_zero } },
        .{ .model_preparing = .{ .token = token_one, .binding = attached_one } },
    });
    try checkSharedPreparation(&custody_slots, &.{ &preparation_zero, &preparation_one }, null);
    try std.testing.expectError(error.PreparationBindingMismatch, checkSharedPreparation(&custody_slots, &.{ &preparation_one, &preparation_zero }, null));
    custody_slots[1].slot = .{ .model_preparing = .{ .token = token_one, .binding = attached_zero } };
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&custody_slots, &.{ &preparation_zero, &preparation_one }, null));
    custody_slots[1].slot = .{ .model_preparing = .{ .token = token_one, .binding = attached_one } };
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&custody_slots, &.{&preparation_zero}, null));

    try custody.detach(token_zero);
    try custody.detach(token_one);
    try custody.cleanupComplete(token_zero);
    try custody.cleanupComplete(token_one);
    preparation_zero.cancel();
    zero_active = false;
    preparation_one.cancel();
    one_active = false;
}

test "aggregate custody reconciles MCP and slots and rejects tokens shared across populations" {
    var records: [3]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const model_token = custody.reserve().?;
    var model_permit: store_module.DispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } };
    const model_binding = try custody.attach(model_token, &model_permit);
    const slots = testEntries(1, .{.{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } }});
    const action_token = custody.reserve().?;
    var action_permit: store_module.ActionDispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 3, .parent_operation_id = 4, .action_id = 5 } };
    const action_binding = try custody.attach(action_token, &action_permit);
    var active: server_mcp.Active = .{ .attempt = .{ .parts = undefined, .token = action_token, .labels = undefined, .background_after_ms = null, .binding = action_binding } };
    var mcp: server_mcp.Calls = .{};
    defer mcp.entries.deinit(std.testing.allocator);
    try mcp.entries.append(std.testing.allocator, &active);
    try checkSlotCustodyAgreement(&slots, &custody, &mcp);
    try custody.consumeLaunchAuthority(action_token, .{ .action = action_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expectError(error.DispatchPermitConsumed, custody.consumeLaunchAuthority(action_token, .{ .action = action_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
    try std.testing.expect(custody.claimTerminalDelivery(action_token));
    try std.testing.expect(!custody.claimTerminalDelivery(action_token));
    active.attempt.token = model_token;
    try std.testing.expectError(error.DuplicateExecutionToken, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    active.attempt.token = action_token;
    try mcp.entries.append(std.testing.allocator, &active);
    try std.testing.expectError(error.DuplicateExecutionToken, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    _ = mcp.entries.pop();
    active.attempt.binding.action_id += 1;
    try std.testing.expectError(error.ForeignLaunchAuthority, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    active.attempt.binding = action_binding;
    _ = mcp.entries.pop();
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    try mcp.entries.append(std.testing.allocator, &active);
    try checkSlotCustodyAgreement(&slots, &custody, &mcp);
    _ = mcp.entries.pop();
    try custody.detach(action_token);
    try custody.cleanupComplete(action_token);
    try checkSlotCustodyAgreement(&slots, &custody, &mcp);
    try custody.detach(model_token);
    try custody.cleanupComplete(model_token);
    try checkSlotCustodyAgreement(&.{}, &custody, &mcp);
}

test "an execution slot is sized for a model Attempt, not for Bash" {
    const model = @max(@sizeOf(ProviderSlot), @sizeOf(ModelAuthenticatingSlot), @sizeOf(ModelRefreshingSlot));
    try std.testing.expect(@sizeOf(ExecutionSlot) <= model + @alignOf(ExecutionSlot));
}
