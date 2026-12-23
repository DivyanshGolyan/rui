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
const Self = @This();

pub const Wake = core.LaneLoan.Wake;
pub const Operation = enum { configure, message, session_stop, session_archive, model_interruption, permission_decision };
const Job = union(enum) {
    start,
    read: *core.LaneRead,
    preflight: *core.Store.PreflightRead,
    report: *report.CurrentPage,
    configure: *core.Mutation(commands.Configure),
    message: *core.Mutation(commands.SubmitMessage),
    session_stop: *core.Mutation(commands.StopSession),
    session_archive: *core.Mutation(commands.ArchiveSession),
    model_interruption: *core.Mutation(commands.InterruptModel),
    permission_decision: *core.Mutation(commands.DecidePermission),
};

store: *core.Store,
wake: Wake,
memory: std.heap.ArenaAllocator,
job: Job = .start,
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
    const lane = if (session.len == 0) self.store.bindRoot(key) else self.store.bindToRef(session);
    self.job = job;
    loan.wake = self.wake;
    if (!try lane.enqueue(loan, session, .{ .client = .host })) return error.MultiLaneDispatchUnavailable;
    self.waiting = loan;
}

fn Reply(comptime kind: Operation) type {
    return @FieldType(@typeInfo(@FieldType(Job, @tagName(kind))).pointer.child, "reply");
}

pub const Result = union(enum) {
    start,
    redirected,
    action_page: *const action_read.Read,
    saved_content,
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
    permission_decision: Reply(.permission_decision),
};

pub fn collect(self: *Self) !Result {
    const loan = self.waiting orelse return .start;
    std.debug.assert(loan.returned());
    self.waiting = null;
    loan.result catch |err| {
        if (err != error.PermissionRedirect) return err;
        const old = self.job.permission_decision;
        const next = try self.arena().create(@TypeOf(old.*));
        next.* = .{ .input = old.input, .faults = old.faults };
        try self.post(.{ .permission_decision = next }, "", next.input.ownerRef());
        return .redirected;
    };
    return switch (self.job) {
        .start => unreachable,
        .preflight => |read| .{ .preflight = if (read.answer() == .fresh) read.row.workspace.slice() else null },
        .report => |page| .{ .report = if (page.failed) |*selection| selection.binding() else null },
        .read => |read| switch (read.query) {
            .action_page => |page| .{ .action_page = page.out },
            .saved_content => |saved| if (saved.failure) |err| err else .saved_content,
            .catalog => |j| .{ .catalog = j.result() },
            .diagnostics => |j| .{ .diagnostics = j.out },
            .exists => |j| .{ .exists = j.saved != null },
            .agents => .agents,
            .skills => |j| .{ .skills = j.out },
            .latest => |*j| .{ .latest = try j.list.result() },
            .hint => |j| .{ .child = if (j.row.replay) null else j.row.workspace.slice() },
            .inspect, .permission, .list, .observe, .fact, .catalog_source, .activity, .parts, .corpus, .activity_page, .raw, .records, .prefixes, .tool_head, .choice, .birth => unreachable,
        },
        inline .configure, .message => |job, tag| @unionInit(Result, @tagName(tag), job.input.reply.*),
        inline else => |job, tag| @unionInit(Result, @tagName(tag), job.reply),
    };
}

const ReportCapture = @import("domain/report.zig").SessionReportCapture;
const Target = struct { key: []const u8, session: []const u8 };
pub const SavedSource = core.LaneRead.SavedContent.Source;
pub const Read = union(enum) {
    action_page: *const action_read.Request,
    saved_content: struct { source: SavedSource, capture: *ReportCapture },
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

pub fn write(self: *Self, comptime kind: Operation, command: anytype, input: anytype, faults: core.Faults) !void {
    const alloc = self.arena();
    const T = @typeInfo(@FieldType(Job, @tagName(kind))).pointer.child;
    const job = try alloc.create(T);
    if (faults.control_trace) |trace| trace.mark(.lock_requested);
    job.* = .{ .faults = faults, .input = switch (kind) {
        .session_stop => .ofStop(command, try alloc.create(commands.CancellationBatch)),
        .session_archive => .{ .command = command, .scratch = try alloc.create(commands.CancellationBatch) },
        .model_interruption => .{ .command = command },
        .permission_decision => .{ .command = command, .target = null, .denial_reason = null },
        .configure => .{
            .io = self.store.io,
            .served = self.store.servedSet(),
            .tools = self.store.hostTools(),
            .command = command,
            .preset = input.preset,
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
            .committed = input.committed,
            .initial_skills = input.initial,
            .captured = input.captured,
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
