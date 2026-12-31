const std = @import("std");
const core = @import("Store.zig");
const commands = @import("domain/command.zig");
const agents = @import("domain/agents_md.zig");
const report = @import("domain/session_report_read.zig");
const parts = @import("domain/content_parts.zig");
const replies = @import("../command_reply.zig");
const action_read = @import("../action_read.zig");
const catalog = @import("../model_catalog.zig");
const diagnostic = @import("../diagnostic_read.zig");
const imports = @import("domain/history_import.zig");
const tools = @import("domain/tool_set.zig");
const settlement = @import("domain/model_settlement.zig");
const Self = @This();
const stderr = @import("../stderr.zig");
const values = @import("domain/action_value.zig");
const calls = @import("domain/app_call_steps.zig");
const app = @import("domain/app_call.zig");
const action = @import("domain/action.zig");

pub const Wake = core.LaneLoan.Wake;
pub const Operation = enum { configure, message, session_stop, session_archive, model_interruption, permission_decision, session_pin, session_retry, action_background, action_stop };
const Job = union(enum) {
    import_begin: *core.Mutation(@import("domain/history_import.zig").Begin),
    import_seal: *core.Mutation(@import("domain/history_import.zig").Seal),
    import_tools: *core.Mutation(@import("domain/tool_set.zig").SaveHostToolSet),
    import_open: *core.Mutation(@import("domain/import_open.zig").OpenImported),
    import_settle: *core.Mutation(@import("domain/model_settlement.zig").SettleSuccess),
    import_resolve: *core.Mutation(@import("domain/import_result.zig").ResolveImported),

    action_publish: *core.Mutation(values.Publish),
    app_claim: *core.Mutation(calls.ClaimNext),
    app_cutoff: *core.LaneCutoff,
    app_settle: *core.Mutation(action.SettleAttempt),
    start,
    read: *core.LaneRead,
    preflight: *core.Store.PreflightRead,
    report: *report.CurrentPage,
    configure: *core.Mutation(commands.Configure),
    message: *core.Mutation(commands.SubmitMessage),
    session_stop: *core.Mutation(commands.StopSession),
    session_archive: *core.Mutation(commands.ArchiveSession),
    model_interruption: *core.Mutation(commands.InterruptModel),
    session_pin: *core.Mutation(commands.SaveSessionControl(.session_pin)),
    session_retry: *core.Mutation(commands.SaveSessionControl(.session_retry)),
    action_background: *core.Mutation(@import("domain/action_control.zig").Control),
    action_stop: *core.Mutation(@import("domain/action_stop.zig").Stop),
    permission_decision: *core.Mutation(commands.DecidePermission),
};

store: *core.Store,
wake: Wake,
memory: std.heap.ArenaAllocator,
job: Job = .start,
fixture: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) false else {},
waiting: ?*core.LaneLoan = null,

pub fn arena(self: *Self) std.mem.Allocator {
    return self.memory.allocator();
}

pub fn deinit(self: *Self) void {
    std.debug.assert(self.state() != .waiting);
    switch (self.job) {
        .report => |page| page.deinit(),
        .read => |read| read.deinit(),
        else => {},
    }
    self.memory.deinit();
}

pub fn state(self: *const Self) enum { idle, waiting, returned } {
    const loan = self.waiting orelse return .idle;
    return if (loan.returned()) .returned else .waiting;
}

fn post(self: *Self, job: Job, key: []const u8, session: []const u8) !void {
    std.debug.assert(self.state() == .idle);
    const loan = switch (job) {
        .start => unreachable,
        inline else => |value| &value.loan,
    };
    const lane = if (job == .import_tools) self.store.bind() else if (session.len == 0 and key.len != 0) self.store.bindRoot(key) else self.store.bindToRef(session);
    self.job = job;
    loan.wake = self.wake;
    if (!try lane.enqueue(loan, session, if (@import("builtin").is_test and self.fixture) .fixture else .{ .client = .host })) return error.MultiLaneDispatchUnavailable;
    self.waiting = loan;
}

fn Reply(comptime kind: std.meta.Tag(Job)) type {
    return @FieldType(@typeInfo(@FieldType(Job, @tagName(kind))).pointer.child, "reply");
}

pub const Result = union(enum) {
    start,
    redirected,
    action_page: *const action_read.Read,
    saved_content,
    import_home: imports.SealFacts.Result,
    import_route,
    import_begin: Reply(.import_begin),
    import_seal: Reply(.import_seal),
    import_tools: u64,
    import_open: Reply(.import_open),
    import_settle: Reply(.import_settle),
    import_resolve: Reply(.import_resolve),

    action_publish: values.Result,
    app_claim: calls.ClaimResult,
    app_cutoff: bool,
    held_call: ?calls.Claimed,
    app_settle: action.ActionSettlement,
    exists: bool,
    child: ?[]const u8,
    preflight: ?[]const u8,
    agents,
    skills: *const core.Store.SkillsState,
    latest: []const agents.Latest,
    report: ?error{ContentNotFound}!core.AttemptBinding,
    catalog: []const catalog.Entry,
    diagnostics: *const diagnostic.Page,
    configure: replies.ConfigureReply,
    message: replies.MessageReply,
    session_stop: Reply(.session_stop),
    session_archive: Reply(.session_archive),
    model_interruption: Reply(.model_interruption),
    session_pin: Reply(.session_pin),
    session_retry: Reply(.session_retry),
    action_background: Reply(.action_background),
    action_stop: @FieldType(Reply(.action_stop), "command"),
    permission_decision: Reply(.permission_decision),
};

pub fn collect(self: *Self) !Result {
    const loan = self.waiting orelse return .start;
    std.debug.assert(loan.returned());
    self.waiting = null;
    loan.result catch |err| {
        if (err != error.PermissionRedirect) return self.failed(err);
        const old = self.job.permission_decision;
        const next = try self.arena().create(@TypeOf(old.*));
        next.* = .{ .input = old.input, .faults = old.faults };
        try self.post(.{ .permission_decision = next }, "", next.input.ownerRef());
        return .redirected;
    };
    return switch (self.job) {
        .start => unreachable,
        .app_claim => |job| switch (job.reply) {
            .done => |answer| .{ .app_claim = answer },
            .routed => |session| claimed: {
                var next = job.input;
                next.ordering = .{ .session = session };
                break :claimed try self.submitAction(.app_claim, next, &session, job.faults);
            },
        },
        .app_cutoff => |job| if (job.reply) |reply| switch (reply) {
            .done => |changed| .{ .app_cutoff = changed },
            .routed => |session| try self.submitAction(.app_cutoff, job.input, &session, job.faults),
        } else try self.submitAction(.app_cutoff, job.input, "", job.faults),
        .preflight => |read| .{ .preflight = if (read.answer() == .fresh) read.row.workspace.slice() else null },
        .report => |page| .{ .report = if (page.failed) |*selection| selection.binding() else null },
        .read => |read| switch (read.query) {
            .action_page => |page| .{ .action_page = page.out },
            .saved_content => |saved| if (saved.failure) |err| err else .saved_content,
            .catalog => |j| .{ .catalog = j.result() },
            .diagnostics => |j| .{ .diagnostics = j.out },
            .held_call => |*lookup| .{ .held_call = try lookup.result() },
            .publication => |*lookup| switch (try lookup.forHome()) {
                .answered => |answer| .{ .action_publish = answer },
                .publish => |input| try self.submitAction(.action_publish, input, &input.session, .{}),
            },
            .exists => |j| .{ .exists = j.saved != null },
            .agents => .agents,
            .skills => |j| .{ .skills = j.out },
            .latest => |*j| .{ .latest = try j.list.result() },
            .hint => |j| .{ .child = if (j.row.replay) null else j.row.workspace.slice() },
            .import_home => |j| .{ .import_home = j.found },
            .inspect => .import_route,
            .permission, .list, .observe, .catalog_source, .fact, .choice, .birth, .activity, .parts, .corpus, .activity_page, .raw, .records, .prefixes, .tool_head => unreachable,
        },
        .action_stop => |job| .{ .action_stop = job.reply.command },
        .import_tools => |job| try self.finishCatalog(job),
        inline .configure, .message => |job, tag| @unionInit(Result, @tagName(tag), job.input.reply.*),
        inline else => |job, tag| @unionInit(Result, @tagName(tag), job.reply),
    };
}

fn failed(self: *Self, err: anyerror) !Result {
    if (err == error.MultiLaneDispatchUnavailable) return err;
    switch (self.job) {
        .configure => {
            if (err == error.SessionDamaged) return .{ .configure = .session_damaged };
            stderr.print("rui: Store configure transition failed: {s}\n", .{@errorName(err)});
            return if (err == error.OutOfMemory) err else .{ .configure = .infrastructure_failure };
        },
        .message => return .{ .message = if (err == error.SessionDamaged) .session_damaged else .infrastructure_failure },
        else => return err,
    }
}

fn submitAction(self: *Self, comptime tag: std.meta.Tag(Job), input: anytype, session: []const u8, faults: core.Faults) !Result {
    const T = @typeInfo(@FieldType(Job, @tagName(tag))).pointer.child;
    const next: T = .{ .input = input, .faults = faults };
    const job = if (self.job == tag) @field(self.job, @tagName(tag)) else try self.arena().create(T);
    job.* = next;
    try self.post(@unionInit(Job, @tagName(tag), job), "", session);
    return .redirected;
}

pub const Action = union(enum) {
    publish: struct { handle: []const u8, key: []const u8, bytes: []const u8 },
    claim: struct { input: calls.ClaimNext.Input, faults: core.Faults },
    cut_off: app.OpenLine,
    held: *const [app.handle_bytes]u8,
    settle: core.Store.ActionSettleItem,
};

pub fn submit(self: *Self, task: Action) !void {
    switch (task) {
        .publish => |p| try self.publish(p.handle, p.key, p.bytes),
        .claim => |c| try self.claim(c.input, c.faults),
        .cut_off => |open| try self.cutOff(open),
        .held => |handle| try self.heldCall(handle),
        .settle => |item| try self.settleCall(item),
    }
}

fn publish(self: *Self, handle: []const u8, key: []const u8, bytes: []const u8) !void {
    try self.readJob("", "", .{ .publication = .{ .input = .{ .known = null, .handle = handle, .key = key, .bytes = bytes } } });
}

fn claim(self: *Self, input: calls.ClaimNext.Input, faults: core.Faults) !void {
    if (input.served.len == 0 or input.served.len > calls.max_served) return error.InvalidAppCallClaim;
    var queued = input;
    queued.ordering = .discovery;
    _ = try self.submitAction(.app_claim, queued, "", faults);
}

fn cutOff(self: *Self, open: app.OpenLine) !void {
    _ = try self.submitAction(.app_cutoff, core.LaneCutoff.Input{ .open = open }, "", .{});
}

fn heldCall(self: *Self, handle: *const [app.handle_bytes]u8) !void {
    try self.readJob("", "", .{ .held_call = .{ .handle = handle } });
}

fn settleCall(self: *Self, item: core.Store.ActionSettleItem) !void {
    const alloc = self.arena();
    const input = try self.store.prepareActionSettlement(item, try alloc.create(parts.Saving), try alloc.create(parts.Saving), try alloc.create(agents.Saving));
    _ = try self.submitAction(.app_settle, input, &item.binding.session, item.faults);
}

const ReportCapture = @import("domain/report.zig").SessionReportCapture;
const Target = struct { key: []const u8, session: []const u8 };
pub const SavedSource = core.LaneRead.SavedContent.Source;
pub const Read = union(enum) {
    action_page: *const action_read.Request,
    saved_content: struct { source: SavedSource, capture: *ReportCapture },
    import_home: u64,
    import_route: struct { session: []const u8, out: *@import("domain/reads.zig").SessionObservation },
    exists: Target,
    child: Target,
    preflight: Target,
    agents: struct { session: []const u8, query: *core.Store.AgentsMdQuery },
    skills: []const u8,
    latest: []const u8,
    report: struct {
        session: []const u8,
        failed: ?struct { operation: u64, attempt: u64 } = null,
        full: ?*@import("domain/report.zig").ReportReply = null,
    },
    catalog: catalog.Selection,
    diagnostics: *const diagnostic.Request,
};

pub fn submitRead(self: *Self, input: Read) !void {
    switch (input) {
        .action_page => |request| {
            const out = try self.arena().create(action_read.Read);
            try self.readJob("", request.session.slice(), .{ .action_page = try .init(self.arena(), request, out) });
        },
        .saved_content => |q| {
            const read = try self.arena().create(core.LaneRead.SavedContent);
            read.* = .{ .source = q.source, .capture = q.capture, .buffer = try self.arena().alloc(u8, @import("domain/content.zig").ContentReader.content_window_bytes) };
            const key, const session = switch (q.source) {
                .result => |key| .{ key, "" },
                .action => |target| .{ "", target.session },
            };
            try self.readJob(key, session, .{ .saved_content = read });
        },
        .import_home => |id| try self.importHome(id),
        .import_route => |q| try self.importRoute(q.session, q.out),
        .child => |q| {
            const workspace = try self.arena().create(@import("../bounded.zig").Bounded(@import("../workspace_path.zig").max_bytes));
            workspace.* = .{};
            try self.readJob(q.key, q.session, .{ .hint = .{ .key = q.key, .parent = q.session, .row = .{ .replay = false, .workspace = workspace } } });
        },
        .exists => |q| try self.readJob(q.key, q.session, .{ .exists = .{ .key = q.key } }),
        .preflight => |q| try self.preflight(q.key, q.session),
        .agents => |q| try self.readJob("", q.session, .{ .agents = .{ .session = q.session, .query = q.query } }),
        .skills => |session| try self.readSkills(session),
        .report => |q| try self.submitReport(q),
        .latest => |session| try self.readJob("", session, .{ .latest = .{ .session = session, .list = .{ .arena = self.arena() } } }),
        .catalog => |need| {
            const read = try self.arena().create(@import("domain/model_facts.zig").Reading);
            read.* = .init(self.arena(), need);
            try self.readJob(core.catalog_key, "", .{ .catalog = read });
        },
        .diagnostics => |request| {
            const read = try self.arena().create(@import("domain/diagnostic_read.zig").Reading);
            read.* = .{ .request = request, .out = try self.arena().create(diagnostic.Page) };
            try self.readJob("", request.session.slice(), .{ .diagnostics = read });
        },
    }
}

fn readJob(self: *Self, key: []const u8, session: []const u8, query: @FieldType(core.LaneRead, "query")) !void {
    const read = try self.arena().create(core.LaneRead);
    read.* = .{ .query = query };
    try self.post(.{ .read = read }, key, session);
}

fn preflight(self: *Self, key: []const u8, session: []const u8) !void {
    const read = try self.arena().create(core.Store.PreflightRead);
    const workspace = try self.arena().create(@typeInfo(@FieldType(agents.workspace.Row, "workspace")).pointer.child);
    read.* = .{ .key = key, .session = session, .row = .{ .workspace = workspace } };
    try self.post(.{ .preflight = read }, key, session);
}

fn readSkills(self: *Self, session: []const u8) !void {
    const out = try self.arena().create(core.Store.SkillsState);
    out.* = .{};
    try self.readJob("", session, .{ .skills = .{ .reading = .{ .session = session, .allocator = self.arena() }, .out = out } });
}

fn submitReport(self: *Self, q: @FieldType(Read, "report")) !void {
    const session = q.session;
    const page = try self.arena().create(report.CurrentPage);
    std.debug.assert((q.failed != null) != (q.full != null));
    page.* = .{ .session = session, .full = q.full };
    if (q.failed) |selection| page.failed = .{ .session = session, .operation = selection.operation, .attempt = selection.attempt };
    try self.post(.{ .report = page }, "", session);
}

pub fn inspect(self: *Self, session: []const u8, visitor: anytype) !void {
    const page = try self.arena().create(report.CurrentPage);
    page.init(session, visitor);
    try self.post(.{ .report = page }, "", session);
}

fn legacyCreation(alloc: std.mem.Allocator, configuration: *const @import("../content_custody.zig").Configuration) !*const commands.LegacyCreation {
    const legacy = try alloc.create(commands.LegacyCreation);
    legacy.* = if (configuration.parent.state == .value)
        .{ .origin = .{ .parent = configuration.parent.value.slice() } }
    else if (configuration.workspace.state == .value)
        .{ .origin = .{ .supplied = configuration.workspace.value.slice() } }
    else
        .{ .missing = .{ .bits = 1 << @backingInt(@import("../required_settings.zig").Setting.workspace) } };
    return legacy;
}

pub fn write(self: *Self, comptime kind: Operation, command: anytype, input: anytype, faults: core.Faults) !void {
    const alloc = self.arena();
    const T = @typeInfo(@FieldType(Job, @tagName(kind))).pointer.child;
    const job = try alloc.create(T);
    if (faults.control_trace) |trace| trace.mark(.lock_requested);
    job.* = .{ .faults = faults, .input = switch (kind) {
        .session_stop => .ofStop(command, try alloc.create(commands.CancellationBatch)),
        .session_archive => .{ .command = command, .scratch = try alloc.create(commands.CancellationBatch) },
        .action_background => .{ .source = .{ .command = command }, .scratch = try alloc.create(@typeInfo(@FieldType(@FieldType(T, "input"), "scratch")).pointer.child) },
        .action_stop => .{ .source = .{ .command = command } },
        .session_pin, .session_retry, .model_interruption => .{ .command = command },
        .permission_decision => .{ .command = command, .target = null, .denial_reason = null },
        .configure => .{
            .io = self.store.io,
            .served = self.store.servedSet(),
            .tools = self.store.hostTools(),
            .command = command,
            .import_step = if (@hasField(@TypeOf(input), "import_step")) input.import_step else null,
            .preset = input.preset,
            .legacy_creation = if (command.session.len == 0) try legacyCreation(alloc, &command.configuration) else null,
            .initial_skills = input.initial,
            .reload_capture = input.reload,
            .allocator = alloc,
            .committed = input.committed,
            .reply = try alloc.create(replies.ConfigureReply),
            .receipt = input.receipt,
        },
        .message => .{
            .io = self.store.io,
            .served = self.store.servedSet(),
            .tools = self.store.hostTools(),
            .command = command,
            .import_step = if (@hasField(@TypeOf(input), "import_step")) input.import_step else null,
            .committed = input.committed,
            .initial_skills = input.initial,
            .captured = input.captured,
            .legacy_creation = if (command.configuration) |*configuration| try legacyCreation(alloc, configuration) else null,
            .reply = try alloc.create(replies.MessageReply),
            .receipt = input.receipt,
            .parts_saving = if (input.parts) |loan| saving: {
                const progress = try alloc.create(parts.Saving);
                progress.* = try .init(.{ .captured = loan });
                break :saving progress;
            } else null,
        },
    } };
    const submitted = @unionInit(Job, @tagName(kind), job);
    if (kind == .configure or kind == .message) {
        const Form = if (kind == .configure) commands.Configure else commands.SubmitMessage;
        if (@import("mail_pump.zig").clientBirth(self.store, Form, job.input, faults)) |pending| {
            const birth = try alloc.create(@TypeOf(pending));
            birth.* = pending;
            birth.loan.wake = self.wake;
            self.job = submitted;
            if (!try birth.enqueue(self.store)) return error.MultiLaneDispatchUnavailable;
            self.waiting = &birth.loan;
            return;
        }
    }
    try self.post(submitted, command.key.slice(), command.session.slice());
}

fn importHome(self: *Self, id: u64) !void {
    try self.readJob("", "", .{ .import_home = .{ .input = id } });
}

fn importRoute(self: *Self, session: []const u8, out: *@import("domain/reads.zig").SessionObservation) !void {
    const inspection = try self.arena().create(@import("domain/reads.zig").Inspection);
    inspection.* = .{ .session = session, .out = out };
    try self.readJob("", session, .{ .inspect = inspection });
}

fn beginCatalog(self: *Self, offered: *const @import("../tool_record.zig").HostToolSet) !tools.SaveHostToolSet.Input {
    try @import("opening.zig").validateImportedToolSet(offered);
    const digest = try self.arena().create([32]u8);
    digest.* = tools.toolSetDigest(offered);
    return .{ .offered = offered, .digest = digest, .point = false };
}

fn finishCatalog(self: *Self, job: *core.Mutation(tools.SaveHostToolSet)) !Result {
    var next = job.input;
    switch (job.reply) {
        .saved => |id| return .{ .import_tools = id },
        .more => |start| next.start = start,
    }
    job.* = .{ .input = next, .faults = .{} };
    try self.post(.{ .import_tools = job }, "", "");
    return .redirected;
}

pub fn importWrite(self: *Self, comptime kind: std.meta.Tag(Job), session: []const u8, input: anytype, faults: core.Faults) !void {
    const alloc = self.arena();
    const T = @typeInfo(@FieldType(Job, @tagName(kind))).pointer.child;
    const job = if (self.job == kind) @field(self.job, @tagName(kind)) else try alloc.create(T);
    job.* = .{ .faults = faults, .input = switch (kind) {
        .import_begin => .{ .session = session, .source = input.source, .transcript_version = input.transcript_version },
        .import_seal => .{ .import_id = input.import_id, .items = input.items, .facts = input.facts, .refresh = true },
        .import_tools => try self.beginCatalog(input),
        .import_open => .{ .session = session, .served = self.store.servedSet(), .lists = try alloc.create(@import("domain/model_admission.zig").ImportLists), .step = input.step, .tool_set_id = input.tool_set_id, .head = if (input.first_kept) |first| .{ .first_kept = first } else null },
        .import_settle => .{ .io = self.store.io, .binding = input.binding, .output = input.output, .faults = faults, .scratch = try alloc.create(settlement.SettlementScratch), .imported = input.imported },
        .import_resolve => blk: {
            const saving = if (self.job == kind) job.input.saving else try alloc.create(parts.Saving);
            switch (input.recorded) {
                .succeeded, .failed => |value| try value.save(saving),
                .lost => {},
            }
            break :blk .{ .session = session, .step = input.step, .call_id = input.call_id, .outcome = input.recorded, .saving = saving, .io = self.store.io };
        },
        else => unreachable,
    } };
    try self.post(@unionInit(Job, @tagName(kind), job), "", session);
}
