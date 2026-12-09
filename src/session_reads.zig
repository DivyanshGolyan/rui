const std = @import("std");
const tool_fold = @import("tool_fold.zig");
const fake_host = @import("testing/fake_host.zig");
const client = @import("client.zig");
const protocol_reply = @import("protocol_reply.zig");
const protocol = @import("protocol.zig");
const activity_facts = @import("activity_facts.zig");
const content_value = @import("content_value.zig");
const input_media = @import("input_media.zig");
const draft_image_store = @import("draft_image_store.zig");
const value_reads = @import("value_reads.zig");
const activity_reply = @import("activity_reply.zig");
const Input = @import("SessionInput.zig");
const Submission = @import("SessionSubmission.zig");
const Task = @import("ClientTask.zig");
const View = @import("session_view.zig");
const byte_size = @import("byte_size.zig");
const DraftEditor = @import("DraftEditor.zig");
const departure = @import("session_departure.zig");
const TerminalText = @import("TerminalText.zig");
const row_text = @import("testing/row_text.zig");
const Viewport = @import("ConversationViewport.zig");
const session_line = @import("session_line.zig");
const slash_commands = @import("slash_commands.zig");
const queued_line = @import("queued_line.zig");
const Bounded = @import("bounded.zig").Bounded;
const AnswerRenderer = @import("AnswerRenderer.zig");
const status_page = @import("status_page.zig");
const background_list = @import("background_list.zig");
const first_line = @import("first_line.zig");
const ChatInfo = @import("chat_info.zig");
const activity_read = @import("activity_read.zig");
const ReadPhase = departure.ReadPhase;
const feed_reads = @import("feed_reads.zig");
const feed_window = @import("feed_window.zig");
const Key = feed_window.Key;
const FeedPolicy = feed_reads.Policy(Key);

const values = @import("session_read_values.zig");
pub const RenderedRow = values.RenderedRow;
pub const max_row_images = values.max_row_images;
pub const RowImage = values.RowImage;
pub const RowImages = values.RowImages;
pub const ConfigureAttempt = values.ConfigureAttempt;
pub const Configure = values.Configure;
pub const Command = values.Command;
pub const Requests = values.Requests;
pub const SavedRequests = values.SavedRequests;
pub const Status = values.Status;
pub const Copied = values.Copied;
pub const Files = values.Files;
pub const Target = values.Target;

pub fn takeStatus(taken: *status_page.Session, current: *const protocol_reply.Current) !void {
    const settings = &current.settings;
    taken.archive_state = current.archive_state;
    taken.revision = settings.revision.value;
    try taken.session.set(settings.reference.slice());
    taken.label.len = 0;
    if (settings.label) |label| try taken.label.set(label.slice());
    try taken.workspace.set(settings.workspace.slice());
    taken.provider = @import("connection.zig").Name.parse(settings.connection.value.slice()) orelse return error.InvalidSession;
    try taken.model.set(settings.model.slice());
    taken.effort = if (settings.reasoning_effort) |effort| effort.value else null;
    taken.effort_override = settings.reasoning_effort_override != null;
    taken.permission = switch (settings.permission_mode.value) {
        .ask => .ask,
        .bypass => .bypass,
    };
    taken.tools = settings.tools.names;
    taken.loaded_tools = settings.loaded_tools.names;
    taken.instructions = switch (settings.instructions.value) {
        .value => |value| value.identity().length != 0,
        .unavailable => true,
    };
    taken.compaction_trigger = if (settings.compaction_trigger) |tokens| tokens.value else null;
    taken.compaction_override = settings.compaction_trigger_override != null;
    taken.context_estimate = if (settings.context_estimate.value orelse null) |estimate| estimate.value else null;
    taken.output_reservation = settings.output_reservation.value;
    taken.reservation_override = settings.output_reservation_override != null;
    const work = &taken.work;
    work.actions = 0;
    work.state = std.meta.activeTag(current.work.state.value);
    work.approvals = current.actionable_count;
    work.current_message = null;
    if (current.selected_message) |selected| {
        work.current_message = .{ .len = 0 };
        try work.current_message.?.set(selected.slice());
    }
    work.indeterminate = current.first_indeterminate;
    work.indeterminate_count = current.indeterminate_count;
    work.recent_count = current.recent_count;
    for (current.recent[0..current.recent_count], work.recent[0..current.recent_count]) |*from, *to| {
        try to.message.set(from.message.slice());
        try to.outcome.set(from.outcome.slice());
    }
}

pub const Inspection = @import("slash_route.zig").Inspection;

pub const Copy = slash_commands.Copy;

pub const copy_name_bytes = "rui--answer.md".len + protocol.session_id_bytes;

pub fn copyName(buffer: *[copy_name_bytes]u8, session: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "rui-{s}-answer.md", .{session}) catch unreachable;
}

pub const Moment = session_line.Moment;
pub const Line = session_line.Line;

/// Whether the line was read at another revision or end than this page's.
fn lineStale(read: ?Moment, page: *const protocol.ActivityFacts) bool {
    const moment = read orelse return true;
    return moment.revision != page.work.revision or moment.end != page.end;
}

/// The line a current read reports.
fn takeLine(line: *?Line, current: *const protocol_reply.Current, moment: Moment) void {
    const settings = &current.settings;
    const first = (current.first_message.value orelse null) orelse null;
    const trigger = settings.compaction_trigger;
    const estimate = (settings.context_estimate.value orelse null) orelse null;
    line.* = .{
        .read = moment,
        .label = if (settings.label) |label| plain(protocol.max_label_bytes, label.slice()) else null,
        .first = if (first) |message| .{ .position = message.value.position, .content = message.value.content } else null,
        .folder = if (first == null) plain(protocol.max_workspace_bytes, settings.workspace.slice()) else null,
        .model = plain(protocol.max_model_bytes, settings.model.slice()),
        .provider = @import("connection.zig").Name.parse(settings.connection.value.slice()),
        .effort = if (settings.reasoning_effort) |effort| effort.value else null,
        .context = session_line.Context.of(if (estimate) |tokens| tokens.value else null, if (trigger) |limit| limit.value else null),
        .archive_state = current.archive_state,
        .background = current.background_count,
    };
}

fn readHint(reads: client.SessionReads, job: *const Job, first: Line.First) !session_line.Hint.Found {
    const value = switch (first.content) {
        .value => |value| value,
        .unavailable => return .absent,
    };
    const line = try readFirstLine(reads, job, first.position, value, .absent) orelse return .absent;
    return if (line.len == 0) .absent else .{ .line = line };
}

fn readFirstLine(reads: client.SessionReads, job: *const Job, position: u64, value: content_value.Value, refused: enum { absent, fails }) !?queued_line.Line {
    var buffer: [session_line.max_line_bytes + 1]u8 = undefined;
    const reply = value_reads.firstLineWith(reads, position, value, job.env.files.parts, &buffer) catch |err| switch (err) {
        error.InvalidResponse => return if (refused == .absent) null else err,
        else => return err,
    };
    return switch (reply) {
        .line => |bytes| plain(session_line.max_line_bytes, session_line.firstLine(bytes)),
        .failure => |failure| if (refused == .absent and failure.err() != error.CanonicalStoreFailure) null else reads.failRead(failure),
    };
}

const plain = session_line.plain;

const job_types = @import("session_read_job.zig");
pub const Env = job_types.Env;
pub const Request = job_types.Request;
pub const Job = job_types.Job;

pub fn recall(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const requests = task.requests();
    const step = job.request.recall.?;
    std.debug.assert(step.older or step.from != null);
    var cursor: protocol_reply.ActivityCursor = .{
        .end = if (step.from) |from| from.end else null,
        .position = if (step.from) |from| from.position else 0,
        .ordinal = null,
        .direction = if (step.older) .backward else .forward,
        .kinds = .initOne(.admission),
        .limit = 1,
    };
    while (true) {
        const page = switch (try requests.activityPage(job.env.store, job.env.session, cursor)) {
            .page => |page| page,
            .failure => |failure| return requests.failRead(failure),
        };
        if (page.facts.count == 0) return;
        const row = page.facts.items[0];
        const at: Input.Recalled = .{ .position = row.position, .end = page.facts.end };
        const text: ?content_value.Reference = switch (row.value.admission.content) {
            .value => |value| if (value == .text) value.text else null,
            .unavailable => null,
        };
        if (text) |reference| if (reference.length <= Input.capacity) if (try stageRecalled(requests, job, task.io, at, reference)) |found| {
            job.result.recalled = found;
            return;
        };
        job.result.recall_passed = true;
        cursor.end = page.facts.end;
        cursor.position = row.position;
    }
}

fn stageRecalled(requests: client.Requests, job: *const Job, io: std.Io, at: Input.Recalled, content: content_value.Reference) !?Input.Found {
    try job.env.files.scratch.setLength(io, 0);
    var staging: RecallStaging = .{ .io = io, .file = job.env.files.scratch, .check = DraftEditor.textCheck() };
    const reference: protocol_reply.CommandObservation.ContentReference = .{ .bytes = content.length, .digest = content.digest };
    if (try requests.readActivityContent(job.env.store, job.env.session, at.position, 0, reference, &staging)) |failure| return requests.failRead(failure);
    if (staging.offset != content.length) return error.ContentLengthMismatch;
    const slash = staging.first == '/';
    if (staging.check.finish() != null or staging.offset + @intFromBool(slash) > Input.capacity) return null;
    return .{ .at = at, .length = @intCast(staging.offset), .slash = slash };
}

const RecallStaging = struct {
    io: std.Io,
    file: std.Io.File,
    check: DraftEditor.TextCheck,
    offset: u64 = 0,
    first: ?u8 = null,

    pub fn feed(self: *@This(), bytes: []const u8) !void {
        try self.file.writePositionalAll(self.io, bytes, self.offset);
        self.offset += bytes.len;
        if (self.first == null and bytes.len != 0) self.first = bytes[0];
        self.check.feed(bytes);
    }
};

pub const runInfoConfigure = runCommand;

pub fn runCommand(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    var read = task.readContext();
    read.cancellation = job.env.interrupted;
    const run: CommandRun = .{ .command = job.env.command, .init = job.env.init, .requests = read, .store = job.env.store, .session = job.env.session, .line = job.request.command_text[0..job.request.command_text_length], .configure = job.env.configure, .edit = job.request.infoEdit(), .slash = job.request.info_slash, .completion = &job.result.configure };
    const ended = run.into(job.env.files.inspection);
    job.result.rendering = ended.rendering;
    job.result.command_stderr_restored = ended.stderr_restored;
    return ended.outcome;
}

pub const CommandRun = struct {
    command: Command,
    init: std.process.Init,
    requests: client.ReadContext,
    store: []const u8,
    session: []const u8,
    line: []u8,
    configure: ?Configure = null,
    edit: ?ChatInfo.Edit = null,
    slash: bool = false,
    completion: ?*@import("configure_outcome.zig").Completion = null,

    fn execute(self: CommandRun) !void {
        if (self.edit != null or self.slash) {
            const configure = self.configure orelse return error.ConfigureUnavailable;
            const attempt: ConfigureAttempt = if (self.edit) |edit| .{ .edit = edit } else .{ .slash = self.line };
            self.completion.?.* = try configure(self.init, self.requests, self.store, self.session, attempt);
        } else try self.command(self.init, self.requests, self.store, self.session, self.line);
    }

    pub const Ended = struct {
        rendering: bool = false,
        stderr_restored: bool = false,
        outcome: anyerror!void = {},
    };

    pub fn into(self: CommandRun, page: std.Io.File) Ended {
        const io = self.requests.io;
        page.setLength(io, 0) catch |err| return .{ .outcome = err };
        io.vtable.fileSeekTo(io.userdata, page, 0) catch |err| return .{ .outcome = err };
        const saved = [2]c_int{ std.c.fcntl(1, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 0)), std.c.fcntl(2, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 0)) };
        defer for (saved) |fd| if (fd >= 0) {
            _ = std.c.close(fd);
        };
        if (saved[0] < 0 or saved[1] < 0) return .{ .outcome = error.TerminalCleanupFailed };
        const result = if (std.c.dup2(page.handle, 1) < 0 or std.c.dup2(page.handle, 2) < 0) error.TerminalCleanupFailed else self.execute();
        const stdout_restored = std.c.dup2(saved[0], 1) >= 0;
        const stderr_restored = std.c.dup2(saved[1], 2) >= 0;
        if (!stdout_restored or !stderr_restored) {
            self.requests.origin.* = .local;
            return .{ .rendering = true, .stderr_restored = stderr_restored, .outcome = error.TerminalCleanupFailed };
        }
        return .{ .rendering = true, .stderr_restored = true, .outcome = result };
    }
};

pub fn permission(raw: *anyopaque, task: *Task) !void {
    return scanWorker(raw, task, true);
}

fn pageCursor(job: *const Job, plan: FeedPolicy.Page) protocol_reply.ActivityCursor {
    var cursor: protocol_reply.ActivityCursor = .{
        .direction = if (plan.direction == .backward) .backward else .forward,
        .limit = plan.limit,
        .kinds = if (plan.kinds == .all) .full else activity_read.conversation,
        .end = if (plan.kinds == .all and plan.continuing) job.request.cursor.end else null,
    };
    if (plan.from) |from| {
        cursor.position = from.position;
        cursor.ordinal = if (from.ordinal == std.math.maxInt(u64)) (if (plan.direction == .backward) @as(u64, std.math.maxInt(i64)) else null) else from.ordinal;
        if (plan.replace_from != null and !plan.continuing) {
            std.debug.assert(from.ordinal != std.math.maxInt(u64));
            if (from.ordinal != 0) {
                cursor.ordinal = from.ordinal - 1;
            } else {
                cursor.position = from.position -| 1;
                cursor.ordinal = null;
            }
        }
    }
    return cursor;
}

// The title is optional; transport loss, canonical Store failure and cancellation still
// reach the reader owner. Other failures settle as an absent hint.
pub fn readTitleHint(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    job.result.hint = .absent;
    const requests = task.requests();
    const paths = requests.resolveActivityRoute(job.env.store, job.env.session, .{}) catch |err| switch (@as(anyerror, err)) {
        error.CanonicalStoreFailure, error.Cancelled => return err,
        else => return,
    };
    const reads = client.SessionReads.bound(requests, &paths, job.env.session);
    job.result.hint = readHint(reads, job, job.request.hint_first.?) catch |err| switch (err) {
        error.CanonicalStoreFailure, error.Cancelled => return err,
        else => if (task.result.failure_origin == .host_transport) return err else return,
    };
}

/// Resolve the target through public Activity before replacing any visible rows. A target the feed shows as a row
/// lands there; a call lands on the tool row of its result; anything else opens its exact content on its own page.
pub fn reveal(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const requests = task.requests();
    const key = job.request.reveal.?;
    const paths = try requests.resolveActivityRoute(job.env.store, job.env.session, .{ .position = key.position, .ordinal = key.ordinal, .direction = .backward, .limit = 1 });
    const reads = client.SessionReads.bound(requests, &paths, job.env.session);
    const landing = try landAt(job, task, reads, key);
    if (landing == .landed) return;
    if (landing == .call) if (try resultOf(reads, key)) |result| if (try landAt(job, task, reads, result) == .landed) return;
    // Calls, queued admissions and non-rendered rows have their own exact public content.
    try job.env.files.scratch.setLength(task.io, 0);
    var staging: ContentStaging = .{ .io = task.io, .file = job.env.files.scratch };
    if (try reads.readActivityContent(key.position, key.ordinal, null, &staging)) |failure| return reads.failRead(failure);
    try writeMessagePage(task.io, job.env.files.scratch, staging.offset, staging.newlines + @intFromBool(staging.last != '\n'), staging.last, key, job.env.store, job.env.session, job.env.files.inspection);
    job.result.reveal_detail = true;
}

const Landing = enum { landed, call, page };

/// The one-item page that holds the Activity right after `previous`, the page read back from it.
fn exactCursor(previous: *const protocol.ActivityFacts) protocol_reply.ActivityCursor {
    if (previous.count == 0) return .{ .position = 0, .limit = 1 };
    return .{ .position = previous.items[0].position, .ordinal = previous.items[0].ordinal, .limit = 1 };
}

/// Where a feed page that shows the revealed row starts: the earliest row of `previous`, or the Session's start.
fn pageStart(previous: *const protocol.ActivityFacts) ?Key {
    if (!previous.more) return null;
    const first = previous.items[previous.count - 1];
    return .{ .position = first.position, .ordinal = first.ordinal };
}

/// Where the revealed Activity `key`, the one item of `exact`, lands: a conversational row in the feed (`landed`,
/// once read), a call on its result's row, anything else (a queued admission included) on its own page.
fn landingOf(exact: *const protocol.ActivityFacts, key: Key) error{ActivityTargetMissing}!Landing {
    if (exact.count != 1 or exact.items[0].position != key.position or exact.items[0].ordinal != key.ordinal) return error.ActivityTargetMissing;
    const value = exact.items[0].value;
    if (value == .call) return .call;
    if (value == .admission and value.admission.state == .queued) return .page;
    return if (activity_read.roleOf(std.meta.activeTag(value)) == .conversation) .landed else .page;
}

/// Reads the feed page that holds `key` when the feed shows it as a row.
fn landAt(job: *Job, task: *Task, reads: client.SessionReads, key: Key) !Landing {
    const previous = switch (try reads.activityPage(.{ .position = key.position, .ordinal = key.ordinal, .direction = .backward, .limit = 8 })) {
        .page => |page| page,
        .failure => |failure| return reads.failRead(failure),
    };
    const exact = switch (try reads.activityPage(exactCursor(&previous.facts))) {
        .page => |page| page,
        .failure => |failure| return reads.failRead(failure),
    };
    const landing = try landingOf(&exact.facts, key);
    if (landing != .landed) return landing;
    const start = pageStart(&previous.facts);
    const plan: FeedPolicy.Page = .{ .direction = .forward, .kinds = .visible, .started_from = start, .from = start };
    job.request.feed_page = plan;
    try scanAt(job, task, reads, plan);
    for (job.result.shownRows()) |row| if (row.key.order(key) == .eq) {
        job.result.landed = key;
        return .landed;
    };
    return .page;
}

/// The tool result that answers call `call`, when it follows within one page.
fn resultOf(reads: client.SessionReads, call: Key) !?Key {
    const after = switch (try reads.activityPage(.{ .position = call.position, .ordinal = call.ordinal, .kinds = .initMany(&.{.tool_result}) })) {
        .page => |page| page,
        .failure => |failure| return reads.failRead(failure),
    };
    for (after.facts.items[0..after.facts.count]) |item| {
        if (item.value == .tool_result and item.value.tool_result.call == call.position) return .{ .position = item.position, .ordinal = item.ordinal };
    }
    return null;
}

const ContentStaging = struct {
    io: std.Io,
    file: std.Io.File,
    offset: u64 = 0,
    newlines: u64 = 0,
    last: u8 = '\n',
    pub fn feed(self: *@This(), bytes: []const u8) !void {
        try self.file.writePositionalAll(self.io, bytes, self.offset);
        self.offset += bytes.len;
        self.newlines += std.mem.count(u8, bytes, "\n");
        if (bytes.len != 0) self.last = bytes[bytes.len - 1];
    }
};

pub fn scan(raw: *anyopaque, task: *Task) !void {
    return scanWorker(raw, task, false);
}

fn scanWorker(raw: *anyopaque, task: *Task, prepare_permission: bool) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const requests = task.requests();
    const plan = job.request.feed_page orelse FeedPolicy.Page{
        .direction = if (job.request.opening) .backward else .forward,
        .kinds = .all,
        .started_from = if (job.request.cursor.position == 0) null else .{ .position = job.request.cursor.position, .ordinal = job.request.cursor.ordinal orelse std.math.maxInt(u64) },
        .from = if (job.request.opening or job.request.cursor.position == 0) null else .{ .position = job.request.cursor.position, .ordinal = job.request.cursor.ordinal orelse std.math.maxInt(u64) },
        .continuing = !job.request.opening and job.request.cursor.end != null,
        .novelty_after = if (job.request.opening or job.request.cursor.position == 0) null else .{ .position = job.request.cursor.position, .ordinal = job.request.cursor.ordinal orelse std.math.maxInt(u64) },
    };
    const paths = try requests.resolveActivityRoute(job.env.store, job.env.session, pageCursor(job, plan));
    const reads = client.SessionReads.bound(requests, &paths, job.env.session);
    if (job.request.accepted) |probe| job.result.accepted = try readAccepted(requests, &paths, job.env.session, probe);
    try scanAt(job, task, reads, plan);
    if (prepare_permission) if (job.result.work.work.first_action) |action| {
        try job.env.files.action.setLength(task.io, 0);
        var output: DisplayCapture = .{ .task = task, .file = job.env.files.action };
        if (!try View.permissionWith(reads, action, job.env.files.scratch, &output, job.request.colour, job.request.unicode_script, job.result.work.workspace.slice())) return;
        job.result.action = action;
    };
}

/// The running tools in `current`'s report, as the composer's list draws them.
fn readTools(io: std.Io, current: *const protocol_reply.Current, scratch: std.Io.File) !background_list.Rows {
    const Sink = struct {
        rows: background_list.Rows = .{},
        pub fn visit(sink: *@This(), item: protocol_reply.Current.Attention) !void {
            const row = switch (item) {
                .background => |row| row,
                else => return,
            };
            const presentation = row.presentation.value.line;
            // A running tool whose name a database team deleted (#2371) has no words to list.
            const words = if (presentation) |*line| line.words.slice() else row.tool.name() orelse return;
            sink.rows.add(.{
                .action = row.action.value,
                .words = first_line.cut(protocol.max_tool_description_bytes, words),
                .line = if (row.latest_value) |latest| latest.line.value else .{},
                .since = row.background_at.value,
            });
        }
    };
    var sink: Sink = .{};
    try current.traverse(io, scratch, &sink);
    return sink.rows;
}

fn readAccepted(requests: client.Requests, paths: *const @import("platform.zig").Paths, session: []const u8, probe: Submission.Probe) !Submission.Verdict {
    if (!paths.store_identity.eql(probe.store.slice())) return .elsewhere;
    const address = protocol_reply.MessageAddress.init(probe.store.slice(), session, &probe.key) catch return .unverified;
    const reply = requests.observeMessageAt(paths, &address) catch |err| switch (@as(anyerror, err)) {
        error.RequestNotAdmitted, error.RequestBindingMismatch => return .unverified,
        else => return err,
    };
    return switch (reply) {
        .observation => |observed| Submission.verdict(observed.facts),
        .failure => |failure| requests.failRead(failure),
        .not_modified => .unverified,
    };
}

fn scanAt(job: *Job, task: *Task, reads: client.SessionReads, plan: FeedPolicy.Page) !void {
    const page = switch (try reads.activityPage(pageCursor(job, plan))) {
        .page => |page| page,
        .failure => |failure| return reads.failRead(failure),
    };
    if (plan.kinds == .all) try readPageFacts(job, task, reads, &page.facts);
    try job.env.files.inspection.setLength(task.io, 0);
    const toggled = toggledTool(job.request.target);
    const holds_queue = page.facts.work.work.state.holdsQueue();
    var offset: u64 = 0;
    var stopped: ?Key = null;
    for (0..page.facts.count) |index| {
        const item = page.facts.items[if (page.facts.direction == .backward) page.facts.count - index - 1 else index];
        const key: Key = .{ .position = item.position, .ordinal = item.ordinal };
        if (job.result.low == null) job.result.low = key;
        job.result.high = key;
        var row = try scanItem(job, task, reads, holds_queue, &item, offset, toggled) orelse continue;
        if (startsAtLast(plan, row)) {
            const room = job.env.pieces.?;
            row = try room.cache.copy(task.io, room.file, row.pieces - 1, job.env.files.inspection, row.offset);
        }
        offset = row.offset + row.length;
        if (placeRow(&job.result, plan, key, row, &stopped)) break;
    }
    job.result.output_length = offset;
    closePage(&job.result, plan, &page, stopped);
}

/// A page read upward starts a long item at its last piece, so the rows above it wait for its earlier pieces.
fn startsAtLast(plan: FeedPolicy.Page, row: RenderedRow) bool {
    return row.pieces > 1 and plan.direction == .backward;
}

/// Adds `row` (item `key`) to the page; true when the page ends with it. A long item stops the page at it: read down,
/// the page ends with its first piece; read up, the rows before it drop and its last piece starts the page.
fn placeRow(result: *@FieldType(Job, "result"), plan: FeedPolicy.Page, key: Key, row: RenderedRow, stopped: *?Key) bool {
    const pieced = row.pieces > 1;
    if (pieced and plan.direction == .backward) {
        result.row_count = 0;
        result.new_rows = 0;
        result.low = row.key;
    }
    result.rows[result.row_count] = row;
    result.row_count += 1;
    if (row.length != 0 and FeedPolicy.isNew(plan, key)) result.new_rows += 1;
    if (pieced) stopped.* = key;
    return pieced and plan.direction == .forward;
}

/// Reads the next piece of a long item, above or below the piece at the feed's edge, from the pieces cache.
/// The cache holds the item's last render; when it holds another item, the item is rendered again first.
pub fn nextPiece(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const plan = job.request.feed_page.?;
    const edge = plan.from.?;
    const room = job.env.pieces.?;
    const drawn = drawnOf(job, edge.item(), foldOf(job.request, null, edge.item()));
    if (room.cache.of(drawn) == null) try renderExact(job, task, edge.item());
    const wanted = room.cache.neighbour(drawn, edge.piece, plan.direction == .forward) orelse return scanPast(job, task);
    const row = try room.cache.copy(task.io, room.file, wanted, job.env.files.inspection, 0);
    job.result.rows[0] = row;
    job.result.row_count = 1;
    job.result.low = row.key;
    job.result.high = row.key;
    job.result.output_length = row.length;
}

/// The item at the feed's edge no longer reads in these pieces: the rows past it come from the Host.
fn scanPast(job: *Job, task: *Task) !void {
    job.request.feed_page.?.piece = false;
    job.request.feed_page.?.from = job.request.feed_page.?.from.?.item();
    return scan(job, task);
}

/// Renders the item at `key` again, as a one-row page that starts just before it: a long text refills the cache.
fn renderExact(job: *Job, task: *Task, key: Key) !void {
    const before: Key = if (key.ordinal == 0) .{ .position = key.position - 1, .ordinal = std.math.maxInt(u64) } else .{ .position = key.position, .ordinal = key.ordinal - 1 };
    const asked = job.request.feed_page;
    defer job.request.feed_page = asked;
    job.request.feed_page = .{ .direction = .forward, .kinds = .visible, .limit = 1, .started_from = before, .from = before };
    try scan(job, task);
    job.result = .{};
}

/// Where the scanned page leaves the feed: whether it reached either end, and where the next read starts.
/// A page that `stopped` at a long item ends there: the item's other pieces come before the rows past it.
fn closePage(result: *@FieldType(Job, "result"), plan: FeedPolicy.Page, page: *const protocol_reply.ActivityPage, stopped: ?Key) void {
    result.at_start = plan.direction == .backward and !page.facts.more and stopped == null;
    result.at_end = (plan.direction == .backward or !page.facts.more) and !(plan.direction == .forward and stopped != null);
    if (result.at_end) result.high = if (page.facts.end == 0) null else .{ .position = page.facts.end, .ordinal = std.math.maxInt(u64) };
    if (plan.kinds == .all) {
        result.cursor = if (plan.direction == .backward)
            .{ .position = page.facts.end }
        else if (stopped) |key|
            .{ .end = page.facts.end, .position = key.position, .ordinal = key.ordinal, .direction = page.facts.direction, .kinds = page.kinds, .limit = page.limit }
        else
            page.continuation() orelse .{ .position = page.facts.end };
    }
}

/// The one tool row a toggle read opens or closes, if the read is one.
fn toggledTool(target: ?Target) ?@FieldType(Target, "tool") {
    const one = target orelse return null;
    return if (one == .tool) one.tool else null;
}

/// Takes a whole-chat page's work, line, tools, status and queue facts into the result.
fn readPageFacts(job: *Job, task: *Task, reads: client.SessionReads, facts: *const activity_facts.Page) !void {
    job.result.work = facts.work;
    const line_stale = lineStale(job.request.line_read, facts);
    if (job.request.open_status or job.request.watch_status or line_stale or job.request.read_tools) try readCurrentFacts(job, task, reads, facts, line_stale);
    const aggregates = facts.aggregates orelse return error.InvalidActivityPage;
    job.result.calls = aggregates.call_activity;
    job.result.queued = aggregates.queued;
    job.result.queue_cutoff = aggregates.as_of;
    const queued = aggregates.queued;
    if (queued.count != 0 and queued.newest_admission != job.request.queued_line) {
        job.result.queued_line = .{ .admission = queued.newest_admission, .line = switch (queued.newest_content orelse return error.InvalidActivityPage) {
            .value => |value| (try readFirstLine(reads, job, queued.newest_position, value, .fails)).?,
            .unavailable => plain(session_line.max_line_bytes, View.unavailable_words),
        } };
    }
}

fn readCurrentFacts(job: *Job, task: *Task, reads: client.SessionReads, facts: *const activity_facts.Page, line_stale: bool) !void {
    const current = try View.currentWith(reads, job.env.files.scratch);
    if (line_stale or job.request.open_status) takeLine(&job.result.line, &current, .{ .revision = facts.work.revision, .end = facts.end });
    // The rows follow every change to the chat, and every read while the list is open.
    if (line_stale or job.request.read_tools) job.result.tools = if (current.background_count == 0) .{} else try readTools(task.io, &current, job.env.files.scratch);
    const taken = job.env.status_taken orelse return;
    if (job.request.open_status or job.request.watch_status) {
        job.result.status = try job.env.status(task.io, &current, job.env.files.scratch, taken, if (job.request.open_status) null else job.env.status_shown, job.env.status_actions);
    } else {
        try takeStatus(taken, &current);
        job.result.status = true;
    }
}

/// Renders one Activity item into the inspection file at `offset`, or null when it shows nothing.
fn scanItem(job: *Job, task: *Task, reads: client.SessionReads, holds_queue: bool, item: *const activity_facts.Item, offset: u64, toggled: ?@FieldType(Target, "tool")) !?RenderedRow {
    if (!shownItem(item)) return null;
    const key: Key = .{ .position = item.position, .ordinal = item.ordinal };
    var row = rowOf(item.*, key, offset, job.env.session);
    const pending = row.provisional;
    if (toggled != null and toggled.?.key.order(key) != .eq) return null;
    const fold = foldOf(job.request, toggled, key);
    var capture: RowCapture = .{
        .task = task,
        .file = job.env.files.inspection,
        .start = offset,
        .row = &row,
        .watch_key = job.request.local_message_key,
        .cap_target = capTarget(item, fold),
        .pieces = pieceRoom(job, key, fold, pending),
    };
    const rendered = try View.renderWith(reads, job.env.files.parts, job.sessionProvider(), item.*, holds_queue, &capture, job.request.colour, job.env.home, .{ .viewport = job.request.width_method }, fold, job.request.tiles);
    row.provisional = pending;
    row.tight = rendered.tight;
    row.joins_group = rendered.joins_group;
    row.message_key = messageKeyOf(item);
    try capture.finish();
    row.length = capture.length;
    row.excluded_key = capture.excluded_key;
    row.message_key = shownKey(row.message_key, row.length, pending);
    if (row.length == 0 and !row.provisional) return null;
    if (job.request.tiles) collectItemImages(job, task, reads, item, fold != .closed, &row);
    return row;
}

fn collectItemImages(job: *Job, task: *Task, reads: client.SessionReads, item: *const activity_facts.Item, open: bool, row: *RenderedRow) void {
    switch (item.value) {
        .admission, .received, .user => |message| collectImages(job, task, reads, message.content, row),
        // An opened tool result draws its images as tiles above its output; a closed one shows none of them.
        .tool_result => |result| if (open) collectImages(job, task, reads, result.content, row),
        else => {},
    }
}

fn shownItem(item: *const activity_facts.Item) bool {
    return switch (item.value) {
        .admission, .received, .user => |message| View.visibleMessage(message),
        else => true,
    };
}

/// A row's facts that come from its item alone; rendering fills in its length and layout.
fn rowOf(item: activity_facts.Item, key: Key, offset: u64, session: []const u8) RenderedRow {
    return .{
        .key = key,
        .offset = offset,
        .length = 0,
        .tight = false,
        .provisional = item.value == .admission and item.value.admission.state == .queued,
        .at = item.at,
        .ended_turn = switch (item.value) {
            .turn_ended => |ended| if (std.mem.eql(u8, ended.session.slice(), session)) ended.turn else null,
            else => null,
        },
        .queue_terminal = switch (item.value) {
            .user => |message| message.origin == .person and message.state == .applied,
            .stop => true,
            else => false,
        },
    };
}

/// A row keeps its message's key while it shows text or waits for it; an empty settled row stands for no message.
fn shownKey(key: ?[36]u8, length: u64, pending: bool) ?[36]u8 {
    return if (length == 0 and !pending) null else key;
}

/// Where row `key` goes whole when it passes the row limit: a queued row never does.
fn pieceRoom(job: *const Job, key: Key, fold: View.Fold, pending: bool) ?RowCapture.Pieced {
    const room = job.env.pieces orelse return null;
    return if (pending) null else .{ .room = room, .drawn = drawnOf(job, key, fold) };
}

/// How this read draws row `key`: what a cached piece must match.
fn drawnOf(job: *const Job, key: Key, fold: View.Fold) Env.Drawn {
    return .{ .key = key, .fold = fold, .colour = job.request.colour, .width_method = job.request.width_method, .tiles = job.request.tiles };
}

/// How row `key` draws: the toggled row as the toggle left it, any other row as the request's open sets hold it.
fn foldOf(request: anytype, toggled: ?@FieldType(Target, "tool"), key: Key) View.Fold {
    if (toggled) |one| return if (one.open) .{ .open = one.parts } else .closed;
    return if (request.opened.has(key)) .{ .open = feed_window.Tools.partsIn(request.parts, key) } else .closed;
}

/// Where a row cut at the row limit ends in the mark that opens it whole: an answer, a sent message opened in place, or
/// an open tool row's opened part (its output first, else its input).
fn capTarget(item: *const activity_facts.Item, fold: View.Fold) ?View.Collapsed {
    var at: Key = .{ .position = item.position, .ordinal = item.ordinal };
    const content = switch (item.value) {
        .assistant => |answer| answer.content,
        .user, .received => |message| if (fold != .closed) message.content else return null,
        .tool_result => |result| switch (fold) {
            .open => |parts| if (parts.output) result.content else if (parts.input) input: {
                at = .{ .position = result.call, .ordinal = 0 };
                break :input result.input;
            } else return null,
            else => return null,
        },
        else => return null,
    };
    return switch (content) {
        .value => |value| .{ .position = at.position, .ordinal = at.ordinal, .row = false, .content = value },
        .unavailable => null,
    };
}

fn messageKeyOf(item: *const activity_facts.Item) ?[36]u8 {
    return switch (item.value) {
        .admission, .received, .user => |message| if (message.key.slice().len == 36) message.key.slice()[0..36].* else null,
        else => null,
    };
}

/// Fills `row.images` from a sent message's image parts, and puts the shown images' bytes in the draft store when the
/// store lacks them. Image reads are best effort: a failure logs and leaves the row's images, or that image, absent.
fn collectImages(job: *Job, task: *Task, reads: client.SessionReads, content: content_value.Available, row: *RenderedRow) void {
    const parts = switch (content) {
        .value => |value| switch (value) {
            .parts => |parts| parts,
            .text => return,
        },
        .unavailable => return,
    };
    var images: RowImages = .{};
    listImages(reads, parts, job.env.files.parts, &images) catch |err| {
        std.log.warn("listing a sent message's images: {}", .{err});
        return;
    };
    row.images = images;
    const store = job.env.images orelse return;
    for (images.slice()) |image| {
        if (store.has(task.io, image.reference.digest)) continue;
        storeImage(task.io, job.env.init.gpa, store, reads, image) catch |err| std.log.warn("storing a sent message's image: {}", .{err});
    }
}

fn listImages(reads: client.SessionReads, parts: content_value.Value.Parts, scratch: std.Io.File, images: *RowImages) !void {
    const list = switch (try value_reads.readList(reads, parts, scratch)) {
        .list => |list| list,
        .failure => return error.PartListUnavailable,
    };
    var iterator: protocol_reply.PartIterator = undefined;
    try list.iterator(&iterator);
    while (try iterator.next()) |part| {
        switch (part.kind) {
            .text => {},
            .image => |image| {
                images.total += 1;
                if (images.count == max_row_images) continue;
                images.shown[images.count] = .{ .owner = parts.owner, .ordinal = part.ordinal, .reference = part.reference, .media = image.media };
                images.count += 1;
            },
        }
    }
}

fn storeImage(io: std.Io, gpa: std.mem.Allocator, store: draft_image_store.Store, reads: client.SessionReads, image: RowImage) !void {
    var sink: ImageSink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);
    if ((try reads.readPublicPartContent(image.owner, image.part(), &sink)) != null) return error.ImageReadFailed;
    try store.put(io, image.reference.digest, sink.bytes.items);
}

const ImageSink = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn feed(self: *ImageSink, bytes: []const u8) !void {
        try self.bytes.appendSlice(self.gpa, bytes);
    }
};

pub fn tool(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const key = job.request.target.?.tool.key;
    var from: Key = .{ .position = key.position - 1, .ordinal = std.math.maxInt(u64) };
    while (true) {
        job.request.feed_page = .{ .direction = .forward, .kinds = .visible, .started_from = from, .from = from };
        try scan(raw, task);
        if (job.result.row_count == 1) return;
        const reached = job.result.high orelse return error.ToolRowMissing;
        if (job.result.at_end or reached.order(key) != .lt) return error.ToolRowMissing;
        from = reached;
    }
}

pub fn writeSubmission(view: ?Submission.View, failure: ?[]const u8, out: *std.Io.Writer) !void {
    const submission = view orelse return;
    try out.print("Original reserved request: {s}\n{s}\n", .{ submission.key, failure orelse if (submission.state == .rejected) "Submission rejected; /discard releases only this original, retaining the next draft." else "Publication/admission may be incomplete; Ctrl-R retries this exact original." });
    if (submission.last_error) |err| try out.print("Last submission error: {s}\n", .{@errorName(err)});
}

const DisplayCapture = struct {
    task: *Task,
    file: std.Io.File,
    offset: u64 = 0,

    pub fn feed(self: *@This(), bytes: []const u8) !void {
        try self.task.requests().check();
        try self.file.writePositionalAll(self.task.io, bytes, self.offset);
        self.offset += bytes.len;
    }
};

const RowCapture = struct {
    const more = TerminalText.body_off ++ TerminalText.link_close ++ View.Mark.reset ++ "\n" ++ View.Mark.summary ++ "┄ More — Ctrl-O for whole message" ++ View.Mark.reset ++ "\n";
    const notice_capacity = 128;
    const unkeyed_more = TerminalText.body_off ++ TerminalText.link_close ++ View.Mark.reset ++ "\n" ++ View.Mark.summary ++ "┄ More content omitted" ++ View.Mark.reset ++ "\n";
    task: *Task,
    file: std.Io.File,
    row: *RenderedRow,
    start: u64,
    length: u64 = 0,
    cut: bool = false,
    in_body: bool = false,
    cap_target: ?View.Collapsed = null,
    /// Where the row goes whole, cut into pieces, once it passes the row limit; null cuts it with a notice.
    pieces: ?Pieced = null,
    writer: ?Env.Pieces.Writer = null,
    /// Where each retained summary starts in the row, so a row cut into pieces keeps each mark's target.
    target_at: [16]u64 = undefined,
    watch_key: ?[36]u8 = null,
    excluded_key: ?[36]u8 = null,
    omitted_summaries: u64 = 0,
    boundary: u64 = 0,
    scalar_left: u3 = 0,
    control: enum { none, escape, csi, osc, osc_escape } = .none,

    pub fn feed(self: *@This(), raw: []const u8) !void {
        if (self.in_body) {
            try self.write(TerminalText.body_off);
            self.in_body = false;
        }
        try self.write(raw);
    }

    const Pieced = struct { room: Env.Pieced, drawn: Env.Drawn };

    fn write(self: *@This(), raw: []const u8) !void {
        try self.task.requests().check();
        if (self.writer) |*writer| return writer.feed(raw);
        if (raw.len == 0 or self.cut) return;
        const bytes = raw;
        const fit = bytes[0..@intCast(@min(bytes.len, feed_window.row_capacity - notice_capacity - self.length))];
        if (fit.len != 0) try self.file.writePositionalAll(self.task.io, fit, self.start + self.length);
        self.track(fit);
        self.length += fit.len;
        self.cut = fit.len != bytes.len;
        if (self.cut) _ = try self.overflow(bytes[fit.len..]);
    }

    /// Follows the escapes and characters of `fit`, written at the row's end, so `boundary` is the last place a cut
    /// leaves whole.
    fn track(self: *@This(), fit: []const u8) void {
        for (fit, 0..) |byte, index| {
            const end = self.length + index + 1;
            switch (self.control) {
                .none => {
                    if (byte == 0x1b) {
                        self.control = .escape;
                    } else if (byte < 0x80) {
                        self.scalar_left = 0;
                        self.boundary = end;
                    } else if (byte & 0xc0 == 0x80) {
                        self.scalar_left -|= 1;
                        if (self.scalar_left == 0) self.boundary = end;
                    } else {
                        self.scalar_left = (std.unicode.utf8ByteSequenceLength(byte) catch unreachable) - 1;
                    }
                },
                .escape => self.control = switch (byte) {
                    '[' => .csi,
                    ']' => .osc,
                    else => .none,
                },
                .csi => if (byte >= 0x40 and byte <= 0x7e) {
                    self.control = .none;
                },
                .osc => {
                    if (byte == 0x1b) self.control = .osc_escape else if (byte == 7) self.control = .none;
                },
                .osc_escape => {
                    self.control = if (byte == '\\') .none else .osc;
                },
            }
            if (self.control == .none and self.scalar_left == 0) self.boundary = end;
        }
    }

    /// The row ran out of room: it goes on whole in pieces, starting with `rest`, when it can. False when it cannot.
    fn overflow(self: *@This(), rest: []const u8) !bool {
        const pieced = self.pieces orelse return false;
        try self.beginPieces(pieced);
        try self.writer.?.feed(rest);
        return true;
    }

    /// Goes on writing the row whole into the pieces file, starting with what the row already holds.
    fn beginPieces(self: *@This(), pieced: Pieced) !void {
        self.writer = Env.Pieces.Writer.begin(self.task.io, pieced.room.file, pieced.room.cache, pieced.drawn);
        var buffer: [4096]u8 = undefined;
        var copied: u64 = 0;
        while (copied < self.length) {
            const wanted: usize = @intCast(@min(buffer.len, self.length - copied));
            if (try self.file.readPositionalAll(self.task.io, buffer[0..wanted], self.start + copied) != wanted) return error.TruncatedDisplayScratch;
            try self.writer.?.feed(buffer[0..wanted]);
            copied += wanted;
        }
        for (self.row.collapsed_targets[0..self.row.collapsed_count], self.target_at[0..self.row.collapsed_count]) |target, at| self.writer.?.markAt(at, target);
    }

    pub fn body(self: *@This(), bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (!self.in_body) {
            try self.write(TerminalText.body_on);
            self.in_body = true;
        }
        try self.write(bytes);
    }

    pub fn userMessage(self: *@This(), active: bool) !void {
        try self.feed(if (active) TerminalText.user_message_on else TerminalText.user_message_off);
    }

    pub fn excluding(_: *@This(), _: u64) void {}

    pub fn excludedMessage(self: *@This(), key: []const u8) void {
        const watched = self.watch_key orelse return;
        if (!std.mem.eql(u8, &watched, key)) return;
        self.excluded_key = watched;
    }

    fn retainSummary(self: *@This(), value: View.Collapsed, bytes: []const u8, limit: u64) !bool {
        try self.task.requests().check();
        if (self.row.collapsed_count == self.row.collapsed_targets.len or bytes.len > limit - self.length) return false;
        try self.file.writePositionalAll(self.task.io, bytes, self.start + self.length);
        self.target_at[self.row.collapsed_count] = self.length;
        self.length += bytes.len;
        self.boundary = self.length;
        self.row.collapsed_targets[self.row.collapsed_count] = value;
        self.row.collapsed_count += 1;
        return true;
    }

    /// A summary the row has no room or mark left for starts the row's pieces, which keep every mark; a row that
    /// cannot go to pieces drops it and says so.
    pub fn collapsedSummary(self: *@This(), value: View.Collapsed, bytes: []const u8) !void {
        try self.feed("");
        if (self.writer == null) {
            if (self.cut) return;
            if (try self.retainSummary(value, bytes, feed_window.row_capacity - notice_capacity)) return;
            if (!try self.overflow("")) {
                if (self.row.collapsed_count == self.row.collapsed_targets.len) self.omitted_summaries += 1 else self.cut = true;
                return;
            }
        }
        self.writer.?.mark(value);
        try self.writer.?.feed(bytes);
    }

    fn finish(self: *@This()) !void {
        try self.feed("");
        if (self.writer) |*writer| {
            try writer.finish(self.row.*);
            self.row.* = writer.pieces.rowOf(0, self.start);
            try self.file.setLength(self.task.io, self.start + self.row.length);
            self.length = self.row.length;
            return;
        }
        var aggregate: [notice_capacity]u8 = undefined;
        if (!self.cut and self.omitted_summaries == 0) return;
        if (self.cut) self.length = self.boundary;
        const notice = if (self.omitted_summaries != 0)
            try std.fmt.bufPrint(&aggregate, TerminalText.body_off ++ TerminalText.link_close ++ View.Mark.reset ++ "\n" ++ View.Mark.summary ++ "┄ {d} more summar{s}{s}" ++ View.Mark.reset ++ "\n", .{ self.omitted_summaries, if (self.omitted_summaries == 1) "y" else "ies", if (self.cut) "; more content omitted" else "" })
        else if (self.cap_target) |target| keyed: {
            if (try self.retainSummary(target, more, feed_window.row_capacity)) {
                try self.file.setLength(self.task.io, self.start + self.length);
                return;
            }
            break :keyed unkeyed_more;
        } else unkeyed_more;
        try self.file.writePositionalAll(self.task.io, notice, self.start + self.length);
        self.length += notice.len;
        try self.file.setLength(self.task.io, self.start + self.length);
    }
};

pub fn fullMessage(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const requests = task.requests();
    const target = job.request.target.?.message;
    try job.env.files.scratch.setLength(task.io, 0);
    var staging: ContentStaging = .{ .io = task.io, .file = job.env.files.scratch };
    const display = switch (try value_reads.Display.open(requests, job.env.store, job.env.session, target.at(), target.content, false, job.env.files.parts)) {
        .display => |opened| opened,
        .failure => |failure| return requests.failRead(failure),
    };
    if (try display.stream(requests, &staging)) |failure| return requests.failRead(failure);
    if (staging.offset != display.length) return error.ContentLengthMismatch;
    const lines = staging.newlines + @intFromBool(staging.last != '\n');
    try writeMessagePage(task.io, job.env.files.scratch, staging.offset, lines, staging.last, if (target.row) .{ .position = target.position, .ordinal = target.ordinal } else null, job.env.store, job.env.session, job.env.files.inspection);
}

fn writeMessagePage(io: std.Io, scratch: std.Io.File, length: u64, lines: u64, last: u8, target: ?Key, store: []const u8, session: []const u8, file: std.Io.File) !void {
    try file.setLength(io, 0);
    var page: MessagePage = .{ .io = io, .file = file };
    var size: [24]u8 = undefined;
    var heading: [96]u8 = undefined;
    try page.feed(View.Mark.summary);
    try page.feed(try std.fmt.bufPrint(&heading, "Message · {d} line{s} · {s}", .{ lines, if (lines == 1) "" else "s", byte_size.kilobytes(length, &size) }));
    try page.feed(View.Mark.reset ++ "\n");
    if (target) |key| {
        try writeExport(&page, store, session, key.position, key.ordinal);
        try page.feed("\n");
    }
    try page.feed("\n");
    page.limit = Viewport.capacity - 2 * page.offset - 128;
    page.heading_lines = page.lines;
    var escaped: View.Escaped(*MessagePage) = .{ .sink = &page, .text = .{ .mode = .multiline } };
    var window: [protocol.content_window_bytes]u8 = undefined;
    var offset: u64 = 0;
    while (offset < length and !page.full) {
        const wanted: usize = @intCast(@min(window.len, length - offset));
        if (try scratch.readPositionalAll(io, window[0..wanted], offset) != wanted) return error.TruncatedDisplayScratch;
        try escaped.feed(window[0..wanted]);
        offset += wanted;
    }
    if (!page.full) try escaped.finish();
    if (!page.full) return if (last != '\n') page.feed("\n");
    const whole = page.lines - page.heading_lines;
    const end = if (whole != 0) page.line_end else page.boundary;
    try file.setLength(io, end);
    page.offset = end;
    page.limit = std.math.maxInt(u64);
    page.full = false;
    var notice: [96]u8 = undefined;
    const hidden = lines - whole;
    try page.feed(try std.fmt.bufPrint(&notice, "\n! Display limit reached; {d} line{s} not shown in full\n", .{ hidden, if (hidden == 1) "" else "s" }));
    if (target) |key| {
        try writeExport(&page, store, session, key.position, key.ordinal);
        try page.feed("\n");
    }
}

test "session_reads a Message page past the display limit keeps what fits and says what it cut" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(io, "scratch", .{ .read = true });
    defer scratch.close(io);
    const file = try tmp.dir.createFile(io, "page", .{ .read = true });
    defer file.close(io);
    const target: Key = .{ .position = 7, .ordinal = 0 };
    const page = try std.testing.allocator.alloc(u8, Viewport.capacity + 4096);
    defer std.testing.allocator.free(page);
    const Case = struct { body: []const u8, lines: u64, kept: []const u8, notice: []const u8 };
    const wide = try std.testing.allocator.alloc(u8, Viewport.capacity + 5);
    defer std.testing.allocator.free(wide);
    @memset(wide[0 .. Viewport.capacity - 3], 'w');
    for (0..4) |index| @memcpy(wide[Viewport.capacity - 3 + 2 * index ..][0..2], "é");
    const controls = try std.testing.allocator.alloc(u8, 100 * 1000);
    defer std.testing.allocator.free(controls);
    @memset(controls, 0x01);
    for (0..1000) |index| controls[index * 100 + 99] = '\n';
    for ([_]Case{
        .{ .body = wide, .lines = 1, .kept = "wwww", .notice = "\n! Display limit reached; 1 line not shown in full\n" },
        .{ .body = controls, .lines = 1000, .kept = "\\x01\\x01", .notice = "lines not shown in full\n" },
    }) |case| {
        try scratch.setLength(io, 0);
        try scratch.writePositionalAll(io, case.body, 0);
        try writeMessagePage(io, scratch, case.body.len, case.lines, case.body[case.body.len - 1], target, "/s", "a", file);
        const text = page[0..try file.readPositionalAll(io, page, 0)];
        try std.testing.expect(text.len <= Viewport.capacity);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
        try std.testing.expect(std.mem.indexOf(u8, text, case.kept) != null);
        const notice = std.mem.indexOf(u8, text, case.notice).?;
        try std.testing.expect(std.mem.indexOfPos(u8, text, notice, "--position 7 --ordinal 0") != null);
    }
}

const MessagePage = struct {
    io: std.Io,
    file: std.Io.File,
    offset: u64 = 0,
    limit: u64 = std.math.maxInt(u64),
    line_end: u64 = 0,
    lines: u64 = 0,
    heading_lines: u64 = 0,
    boundary: u64 = 0,
    full: bool = false,

    pub fn feed(self: *@This(), bytes: []const u8) !void {
        if (self.full) return;
        const fit = bytes[0..@intCast(@min(bytes.len, self.limit -| self.offset))];
        try self.file.writePositionalAll(self.io, fit, self.offset);
        for (fit, 0..) |byte, index| {
            if (byte & 0xc0 != 0x80) self.boundary = self.offset + index;
            if (byte == '\n') {
                self.lines += 1;
                self.line_end = self.offset + index + 1;
            }
        }
        if (fit.len == bytes.len) self.boundary = self.offset + fit.len;
        self.offset += fit.len;
        self.full = fit.len != bytes.len;
    }
};

pub const clipboard_limit = 100_000 / 4 * 3;

pub fn copyAnswer(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    const requests = task.requests();
    const answer = (try lastAnswer(requests, job.env.store, job.env.session)) orelse return;
    const Sink = struct {
        io: std.Io,
        file: std.Io.File,
        offset: u64 = 0,
        code: ?AnswerRenderer.LastCode,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.file.writePositionalAll(self.io, bytes, self.offset);
            self.offset += bytes.len;
            if (self.code) |*code| code.feed(bytes);
        }
    };
    const copy = job.request.inspection_kind.copy;
    if (copy == .file) {
        var name: [copy_name_bytes]u8 = undefined;
        const path = copyName(&name, job.env.session);
        const directory = std.Io.Dir.cwd();
        var random: [8]u8 = undefined;
        try std.Io.randomSecure(task.io, &random);
        var temporary_name: [copy_name_bytes + 22]u8 = undefined;
        const temporary = std.fmt.bufPrint(&temporary_name, ".{s}.{s}.tmp", .{ path, std.fmt.bytesToHex(random, .lower) }) catch unreachable;
        const file = try directory.createFile(task.io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        var published = false;
        defer if (!published) directory.deleteFile(task.io, temporary) catch {};
        {
            defer file.close(task.io);
            var sink: Sink = .{ .io = task.io, .file = file, .code = null };
            if (try requests.readActivityContent(job.env.store, job.env.session, answer.position, answer.ordinal, answer.content, &sink)) |failure| return requests.failRead(failure);
            if (sink.offset != answer.content.bytes) return error.ContentLengthMismatch;
        }
        try directory.rename(temporary, directory, path, task.io);
        published = true;
        job.result.copied = .saved;
        return;
    }
    if (copy == .answer and answer.content.bytes > TerminalText.clipboard_limit) {
        job.result.copied = .too_large;
        return;
    }
    try job.env.files.scratch.setLength(task.io, 0);
    var sink: Sink = .{ .io = task.io, .file = job.env.files.scratch, .code = if (copy == .code) .{} else null };
    if (try requests.readActivityContent(job.env.store, job.env.session, answer.position, answer.ordinal, answer.content, &sink)) |failure| return requests.failRead(failure);
    if (sink.offset != answer.content.bytes) return error.ContentLengthMismatch;
    const range: AnswerRenderer.LastCode.Range = if (sink.code) |*code|
        code.finish() orelse {
            job.result.copied = .no_code;
            return;
        }
    else
        .{ .start = 0, .length = sink.offset };
    job.result.copied = if (range.length > TerminalText.clipboard_limit) .too_large else .{ .clipboard = range };
}

const LastAnswer = struct { position: u64, ordinal: u64, content: protocol_reply.CommandObservation.ContentReference };

fn lastAnswer(requests: client.Requests, store: []const u8, session: []const u8) !?LastAnswer {
    const page = switch (try requests.activityPage(store, session, .{
        .direction = .backward,
        .kinds = .initOne(.assistant),
        .limit = 1,
    })) {
        .page => |value| value,
        .failure => |failure| return requests.failRead(failure),
    };
    if (page.facts.count == 0) return null;
    const item = page.facts.items[0];
    const text = switch (item.value.assistant.content) {
        // A deleted answer has nothing to copy (#2371).
        .value => |value| value.identity(),
        .unavailable => return null,
    };
    return .{ .position = item.position, .ordinal = item.ordinal, .content = .{ .bytes = text.length, .digest = text.digest } };
}

const ConfigureObservation = enum { accepted, rejected, absent, invalid };

fn configureObservation(reply: protocol_reply.ObservationReply, original: @import("configure_outcome.zig").Original, store: []const u8, session: []const u8) ConfigureObservation {
    if (!original.store.eql(store)) return .invalid;
    return switch (reply) {
        .observation => |observation| blk: {
            const facts = observation.facts;
            if (!facts.key.eql(&original.key)) break :blk .invalid;
            if (facts.status == .absent) break :blk .absent;
            if (facts.kind != .configure or facts.target == null or !facts.target.?.eql(session)) break :blk .invalid;
            break :blk if (facts.status == .accepted) .accepted else .rejected;
        },
        .failure, .not_modified => .invalid,
    };
}

test "SUI-137 Configure observations settle only the exact saved key and Session" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const other: [36]u8 = "01234567-89ab-4cde-8012-0123456789ac".*;
    const store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-a");
    const original: @import("configure_outcome.zig").Original = .{ .key = key, .store = store };
    const other_original: @import("configure_outcome.zig").Original = .{ .key = other, .store = store };
    var facts: protocol_reply.CommandObservation = .{ .key = .{}, .status = .absent };
    try facts.key.set(&key);
    const reply = struct {
        fn make(value: protocol_reply.CommandObservation) protocol_reply.ObservationReply {
            return .{ .observation = .{ .facts = value, .since = null } };
        }
    }.make;
    try std.testing.expectEqual(ConfigureObservation.absent, configureObservation(reply(facts), original, "/store-a", "k7m2qx"));
    for ([_]@TypeOf(facts.status){ .accepted, .rejected }) |status| {
        facts.status = status;
        facts.kind = .configure;
        facts.target = .{};
        try facts.target.?.set("k7m2qx");
        try std.testing.expectEqual(if (status == .accepted) ConfigureObservation.accepted else .rejected, configureObservation(reply(facts), original, "/store-a", "k7m2qx"));
        try std.testing.expectEqual(ConfigureObservation.invalid, configureObservation(reply(facts), other_original, "/store-a", "k7m2qx"));
        try std.testing.expectEqual(ConfigureObservation.invalid, configureObservation(reply(facts), original, "/store-b", "k7m2qx"));
        try std.testing.expectEqual(ConfigureObservation.invalid, configureObservation(reply(facts), original, "/store-a", "a1b2c3"));
        facts.kind = .message;
        try std.testing.expectEqual(ConfigureObservation.invalid, configureObservation(reply(facts), original, "/store-a", "k7m2qx"));
    }
}

test "SUI-137 a retargeted Store cannot reconcile another Store's same key" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const Host = struct {
        pub fn answer(_: *@This(), fd: std.posix.fd_t) !void {
            var request_buffer: [8192]u8 = undefined;
            const request = try fake_host.readRequest(fd, &request_buffer) orelse return;
            try std.testing.expect(request.is("/v1/observe-command"));
            const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"" ++ key ++ "\",\"delta\":\"full\",\"since\":null,\"observation\":{\"status\":\"accepted\",\"kind\":\"configure\",\"target\":\"k7m2qx\",\"revision\":\"2\",\"created\":false}}";
            fake_host.respond(fd, "200 OK", "application/json", "", body);
        }
    };
    const Action = struct {
        fn listing(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, out: *std.Io.Writer, _: *SavedRequests) !void {
            try out.writeAll("Local handles\n");
        }
        pub fn run(_: *@This(), _: *Host, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            try dir.createDir(io, "other", .fromMode(0o700));
            try dir.symLink(io, "other", "alias", .{ .is_directory = true });
            var alias_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const alias = try std.fmt.bufPrint(&alias_buffer, "{s}/alias", .{root});
            const first = try client.resolveClientPaths(io, alias);
            try dir.deleteFile(io, "alias");
            try dir.symLink(io, ".", "alias", .{ .is_directory = true });
            const second = try client.resolveClientPaths(io, alias);
            try std.testing.expect(!first.store_identity.eql(second.store_identity.slice()));
            const page = try dir.createFile(io, "inspection", .{ .read = true });
            defer page.close(io);
            var job: Job = .{ .env = .{ .store = alias, .session = "k7m2qx", .requests = listing, .files = .{ .scratch = page, .action = page, .inspection = page, .details = page, .actions = .{ page, page }, .parts = page } } };
            job.request.configure_keys[0] = .{ .key = key, .store = first.store_identity };
            job.request.configure_keys[1] = .{ .key = key, .store = second.store_identity };
            job.request.configure_count = 2;
            var task: Task = .{ .io = io };
            try inspectPage(&job, &task);
            try std.testing.expectEqual(@as(usize, 1), job.result.configure_resolved_count);
            try std.testing.expectEqual(key, job.result.configure_resolved[0].original.key);
            try std.testing.expect(job.result.configure_resolved[0].original.store.eql(second.store_identity.slice()));
            var bytes: [1024]u8 = undefined;
            const count = try page.readPositionalAll(io, &bytes, 0);
            try std.testing.expect(std.mem.indexOf(u8, bytes[0..count], "keys remain unconfirmed") != null);
        }
    };
    var host: Host = .{};
    var action: Action = .{};
    try fake_host.withHost(&host, &action);
}

pub fn inspectPage(raw: *anyopaque, task: *Task) !void {
    const job: *Job = @ptrCast(@alignCast(raw));
    try job.env.files.inspection.setLength(task.io, 0);
    var buffer: [4096]u8 = undefined;
    var output = job.env.files.inspection.writer(task.io, &buffer);
    std.debug.assert(job.request.inspection_kind == .requests);
    const paths = if (job.request.configure_count != 0) try client.resolveClientPaths(task.io, job.env.store) else null;
    const store = if (paths) |*selected| selected.selector() else job.env.store;
    try job.env.requests(job.env.init, task.readContext(), store, job.env.session, &output.interface, &job.result.requests);
    var unable = false;
    for (job.request.configure_keys[0..job.request.configure_count]) |original| {
        const selected = &paths.?;
        if (!original.store.eql(selected.store_identity.slice())) {
            unable = true;
            continue;
        }
        var response_buffer: client.ObservationBuffer = .{};
        const response = task.requests().observeCommandAt(selected, &original.key, null, &response_buffer, null, null) catch |err| {
            if (@as(anyerror, err) == error.Cancelled or @as(anyerror, err) == error.Canceled or @as(anyerror, err) == error.CanonicalStoreFailure) return err;
            unable = true;
            continue;
        };
        if (response == .failure and response.failure.err() == error.CanonicalStoreFailure) return task.requests().failRead(response.failure);
        switch (configureObservation(response, original, selected.store_identity.slice(), job.env.session)) {
            .accepted, .rejected => |verdict| {
                job.result.configure_resolved[job.result.configure_resolved_count] = .{ .original = original, .accepted = verdict == .accepted, .choice = if (verdict == .accepted) response.observation.facts.choice else null };
                job.result.configure_resolved_count += 1;
            },
            .absent => {},
            .invalid => unable = true,
        }
    }
    if (unable) try output.interface.writeAll("Some original Stores differ or receipts could not be checked; their keys remain unconfirmed.\n");
    try writeSubmission(job.request.inspection_submission, null, &output.interface);
    try output.flush();
}

test "session_reads a Host command writes its page and inherits no saved terminal descriptor" {
    const Probe = struct {
        var before: [256]bool = undefined;
        var leaked: ?c_int = null;

        fn inheritable() [256]bool {
            var open: [256]bool = @splat(false);
            for (3..open.len) |fd| {
                const flags = std.c.fcntl(@intCast(fd), std.c.F.GETFD);
                open[fd] = flags >= 0 and flags & std.c.FD_CLOEXEC == 0;
            }
            return open;
        }

        fn command(_: std.process.Init, _: client.ReadContext, _: []const u8, _: []const u8, _: []u8) anyerror!void {
            for (inheritable(), before, 0..) |now, was, fd| if (now and !was) {
                leaked = @intCast(fd);
            };
            _ = std.c.write(1, "page\n", 5);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const page = try tmp.dir.createFile(io, "inspection", .{ .read = true });
    defer page.close(io);
    var interrupted: client.Cancellation = .{};
    var job: Job = .{ .env = .{ .files = .{ .scratch = undefined, .action = undefined, .inspection = page, .details = undefined, .actions = undefined, .parts = undefined }, .command = Probe.command, .interrupted = &interrupted } };
    var task: Task = .{ .io = io };
    Probe.before = Probe.inheritable();
    try runCommand(&job, &task);
    try std.testing.expectEqual(@as(?c_int, null), Probe.leaked);
    var bytes: [16]u8 = undefined;
    try std.testing.expectEqualStrings("page\n", bytes[0..try page.readPositionalAll(io, &bytes, 0)]);
}

test "session_reads the Session line takes archive and other facts from Current and reads again after a change" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "current", .{ .read = true });
    defer file.close(io);
    const reference = "{\"type\":\"text\",\"bytes\":\"7\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"}";
    const reference_format = "{{\"type\":\"text\",\"bytes\":\"7\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"}}";
    var line: ?Line = null;
    try std.testing.expect((Line{}).facts("") == null);
    try std.testing.expectEqualStrings("k7m2qx", (Line{}).title(null, "k7m2qx"));
    const moment: Moment = .{ .revision = 3, .end = 40 };
    var page: protocol.ActivityFacts = .{ .end = 40, .work = .{ .revision = 3 } };
    try std.testing.expect(lineStale(null, &page));
    for ([_]struct { label: []const u8, mode: []const u8, effort: []const u8, trigger: []const u8, estimate: []const u8, first: []const u8, name: []const u8, left: ?u8 }{
        .{ .label = "\"Fix \\u001b[31mtests\"", .mode = "ask", .effort = "\"low\"", .trigger = "\"1000\"", .estimate = "\"310\"", .first = "null", .name = "Fix \\x1b[31mtests", .left = 69 },
        .{ .label = "null", .mode = "bypass", .effort = "null", .trigger = "null", .estimate = "null", .first = "null", .name = "k7m2qx", .left = null },
        .{ .label = "null", .mode = "bypass", .effort = "\"high\"", .trigger = "\"1000\"", .estimate = "\"1000\"", .first = "{\"position\":\"1\",\"admission\":\"4\",\"admitted_at\":\"1\",\"sender\":null,\"content\":" ++ reference ++ "}", .name = "k7m2qx", .left = 0 },
        .{ .label = "null", .mode = "bypass", .effort = "\"high\"", .trigger = "\"1000\"", .estimate = "\"1000\"", .first = "{\"position\":\"1\",\"admission\":\"4\",\"admitted_at\":\"1\",\"sender\":null,\"content\":{\"type\":\"unavailable\"}}", .name = "k7m2qx", .left = 0 },
    }) |case| {
        for ([_]protocol.SessionArchiveState{ .active, .archiving, .archived }) |archive| {
            var bytes: [4096]u8 = undefined;
            const report = try std.fmt.bufPrint(&bytes, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_report\",\"delta\":\"full\",\"since\":null,\"profile\":\"current\",\"session\":{{\"reference\":\"k7m2qx\",\"parent\":null,\"workspace\":\"/w\",\"connection\":\"codex\",\"model\":\"gpt\\u0001x\",\"revision\":\"3\",\"tools\":[],\"loaded_tools\":[],\"app_tools\":[],\"permission_mode\":\"{s}\",\"instructions\":" ++ reference_format ++ ",\"output_schema\":null,\"reasoning_effort\":{s},\"reasoning_effort_override\":null,\"compaction_trigger\":{s},\"context_estimate\":{s},\"output_reservation\":\"0\",\"compaction_trigger_override\":null,\"output_reservation_override\":null,\"label\":{s},\"created_at\":\"1\"}},\"archive_state\":\"{s}\",\"pending_messages\":\"0\",\"work\":{{\"state\":{{\"kind\":\"idle\",\"since\":\"1\"}},\"turn\":null,\"operation\":null,\"first_action\":null,\"actions\":{{\"stop\":false,\"interrupt\":null,\"decide\":null}},\"latest_outcome\":null}},\"peers\":{{\"from_person_at\":null}},\"first_message\":{s},\"selected_message\":null,\"recent_messages\":[],\"actions\":{{\"count\":\"0\",\"unresolved\":[],\"resolved\":[]}},\"rejected_calls\":{{\"count\":\"0\",\"items\":[]}},\"actionable_permissions\":[],\"background_actions\":[],\"execution\":{{\"status\":\"partial\",\"dispatch_fenced\":false,\"custody_occupied\":\"0\",\"scratch_used_bytes\":\"0\",\"unavailable\":[\"structured_output\"]}}}}", .{ case.mode, case.effort, case.trigger, case.estimate, case.label, @tagName(archive), case.first });
            try file.setLength(io, 0);
            try file.writePositionalAll(io, report, 0);
            const reply = protocol_reply.CurrentReply.decode(io, file, "k7m2qx", .{ .report = .{ .bytes = report.len } }) catch |err| {
                std.debug.print("{s}\n", .{report});
                return err;
            };
            takeLine(&line, &reply.current, moment);
            try std.testing.expectEqual(archive, line.?.archive_state);
            try std.testing.expect(!lineStale(line.?.read, &page));
            const facts = line.?.facts("/home/u").?;
            try std.testing.expectEqualStrings(case.name, line.?.title(null, "k7m2qx"));
            try std.testing.expectEqualStrings("/home/u", facts.home);
            if (std.mem.eql(u8, case.first, "null")) {
                try std.testing.expectEqualStrings("/w", facts.folder.?);
            } else try std.testing.expect(facts.folder == null);
            try std.testing.expectEqualStrings("gpt\\x01x", facts.model);
            try std.testing.expectEqual(case.left, if (facts.context) |context| context.left() else null);
            try std.testing.expectEqual(!std.mem.eql(u8, case.effort, "null"), facts.effort != null);
            try std.testing.expectEqual(!std.mem.eql(u8, case.first, "null"), line.?.first != null);
        }
    }
    const hint = plain(session_line.max_line_bytes, session_line.firstLine("  Summarize\tCI\r\nand more"));
    try std.testing.expectEqualStrings("Summarize CI", line.?.title(hint.slice(), "k7m2qx"));
    for ([_]Moment{ .{ .revision = 4, .end = 40 }, .{ .revision = 3, .end = 41 } }) |next| {
        page.work.revision = next.revision;
        page.end = next.end;
        try std.testing.expect(lineStale(moment, &page));
    }
    page.end = 40;
    page.work.revision = 3;
    page.work.work = .{ .state = .{ .idle = .{ .since = 0 } }, .turn = 9, .operation = 12 };
    try std.testing.expect(!lineStale(moment, &page));
}

test "session_reads plain text keeps whole code points within its bound, escapes controls and cuts once" {
    try std.testing.expectEqualStrings("a b c", plain(16, "a\tb\nc").slice());
    try std.testing.expectEqualStrings("x\\x1b[31my", plain(16, "x\x1b[31my").slice());
    for ([_][]const u8{ "é", "a", "\x01", "中" }) |unit| for (0..12) |count| {
        var bytes: [64]u8 = undefined;
        for (0..count) |at| @memcpy(bytes[at * unit.len ..][0..unit.len], unit);
        const source = bytes[0 .. count * unit.len];
        var escaped: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&escaped);
        var text: TerminalText = .{ .mode = .multiline };
        try text.feed(&out, source);
        try text.finish(&out);
        const whole = out.buffered();
        const value = plain(12, source);
        const shown = value.slice();
        try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
        try std.testing.expect(shown.len <= 12);
        if (whole.len <= 12) {
            try std.testing.expectEqualStrings(whole, shown);
        } else {
            const kept = shown[0 .. shown.len - session_line.ellipsis.len];
            try std.testing.expect(std.mem.endsWith(u8, shown, session_line.ellipsis));
            try std.testing.expect(std.mem.startsWith(u8, whole, kept));
            const unit_len = whole.len / count;
            try std.testing.expect(kept.len % unit_len == 0 and kept.len + unit_len + session_line.ellipsis.len > 12);
        }
    };
}

fn firstProvisional(result: *const @FieldType(Job, "result")) ?Key {
    for (result.shownRows()) |row| if (row.provisional) return row.key;
    return null;
}

const FakeHost = struct {
    history: u64,
    history_users: bool = false,
    tail: []const Tail,
    end: u64,
    held: bool = false,
    work_state: ?protocol.WorkState = null,
    refuse_content: bool = false,
    canonical_content: bool = false,
    drop_content: bool = false,
    content_texts: ?[]const []const u8 = null,
    parts: ?*value_reads.PartsHost = null,
    pages: usize = 0,
    contents: usize = 0,
    others: usize = 0,
    observation: ?[]const u8 = null,
    observed: usize = 0,
    output: [4096]u8 = undefined,
    shown: []const u8 = "",

    const Tail = struct { value: protocol.ActivityItem.Value, excluded_at: ?u64 = null, applied_at: ?u64 = null };
    const text = "please wait\nfor the build";

    fn content() content_value.Reference {
        var hash = protocol.contentHasher();
        hash.update(text);
        return .{ .length = text.len, .digest = hash.finalResult() };
    }

    fn textValue() content_value.Value {
        return .{ .text = content() };
    }

    fn message(admission: u64) protocol.ActivityItem.Value {
        return .{ .admission = .{ .admission = admission, .key = .{}, .turn = null, .state = .queued, .content = .{ .value = textValue() }, .admitted_at = 1 } };
    }

    fn received(admission: u64, peer: protocol.NamedPeer) protocol.ActivityItem.Message {
        var value = message(admission).admission;
        value.origin = .{ .peer = peer };
        return value;
    }

    const Row = struct { position: u64, ordinal: u64 = 0 };

    fn step(row: Row, end: u64, direction: @FieldType(protocol.ActivityFacts, "direction")) ?Row {
        const following: Row = switch (direction) {
            .forward => .{ .position = row.position + 1 },
            .backward => if (row.position <= 1) return null else .{ .position = row.position - 1 },
        };
        return if (following.position <= end) following else null;
    }

    fn item(self: *const FakeHost, row: Row, end: u64) protocol.ActivityItem {
        const position = row.position;
        if (position <= self.history) {
            if (self.history_users) {
                var user = message(position).admission;
                user.state = .applied;
                user.turn = position;
                return .{ .position = position, .at = 1, .value = .{ .user = user } };
            }
            var code: Bounded(protocol.max_code_bytes) = .{};
            code.set("completed") catch unreachable;
            return .{ .position = position, .at = 1, .value = .{ .turn_ended = .{ .session = .{ .bytes = "k7m2qx".*, .len = 6 }, .turn = position, .operation = position, .ending = .done, .code = code, .content = .{ .value = .{ .text = content() } } } } };
        }
        const tail = self.tail[position - self.history - 1];
        var value = tail.value;
        if (tail.excluded_at) |at| if (end >= at) {
            value.admission.state = .excluded;
        };
        if (tail.applied_at) |at| if (end >= at) {
            value.admission.state = .applied;
            value.admission.turn = 1;
        };
        return .{ .position = position, .ordinal = if (value == .tool_result) 1 else row.ordinal, .at = 1, .value = value };
    }

    fn page(self: *const FakeHost, end: u64, position: u64, ordinal: ?u64, direction: @FieldType(protocol.ActivityFacts, "direction"), kinds: protocol.ActivityPage.Kinds, limit: u8) protocol.ActivityFacts {
        var facts: protocol.ActivityFacts = .{ .end = end, .direction = direction };
        var next: ?Row = if (ordinal) |at|
            // A backward page holds the row at `position` only when its ordinal is before the cursor's.
            (if (direction == .backward and at > 0 and position <= end and self.item(.{ .position = position }, end).ordinal < at) .{ .position = position } else step(.{ .position = position, .ordinal = at }, end, direction))
        else switch (direction) {
            .forward => step(.{ .position = position }, end, direction),
            .backward => if (position != 0) step(.{ .position = position }, end, direction) else if (end >= 1) .{ .position = end } else null,
        };
        while (next) |row| {
            const value = self.item(row, end);
            if (kinds.contains(std.meta.activeTag(value.value))) {
                if (facts.count == limit) break;
                facts.items[facts.count] = value;
                facts.count += 1;
            }
            next = step(row, end, direction);
        }
        facts.more = next != null;
        const boundary = activity_facts.Aggregates.position(end, direction == .forward, facts.more, if (facts.count == 0) null else facts.items[facts.count - 1].position);
        var aggregates: activity_facts.Aggregates = .{ .as_of = boundary };
        for (self.tail, @as(usize, @intCast(self.history)) + 1..) |_, at| {
            if (at > boundary) break;
            const value = self.item(.{ .position = at }, boundary).value;
            if (value != .admission or value.admission.state != .queued or value.admission.origin != .person) continue;
            if (aggregates.queued.count == 0) aggregates.queued.oldest_position = at;
            aggregates.queued.count += 1;
            aggregates.queued.newest_admission = value.admission.admission;
            aggregates.queued.newest_position = at;
            aggregates.queued.newest_content = value.admission.content;
        }
        if (kinds.eql(.full)) facts.aggregates = aggregates;
        facts.work = .{ .work = if (self.work_state) |state| .{ .state = state, .turn = 1, .operation = 1 } else if (self.held) .{ .state = .{ .working = .{ .since = 1 } }, .turn = 1, .operation = 1 } else .{ .state = .{ .idle = .{ .since = 1 } } }, .revision = 1 };
        facts.work.workspace.set("/") catch unreachable;
        return facts;
    }

    pub fn answer(self: *FakeHost, fd: std.posix.fd_t) !void {
        var buffer: [8192]u8 = undefined;
        const request = try fake_host.readRequest(fd, &buffer) orelse return;
        if (request.is("/v1/public-parts") or request.is("/v1/public-part-content")) {
            if (self.parts) |parts| return parts.serve(fd, request);
            self.others += 1;
            return;
        }
        if (request.is("/v1/observe-command")) {
            self.observed += 1;
            const body = self.observation orelse return;
            return fake_host.respond(fd, "200 OK", "application/json", "", body);
        }
        var storage: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const Cursor = struct { end: ?[]const u8 = null, position: []const u8, ordinal: ?[]const u8 = null, direction: []const u8 = "forward", kinds: []const protocol.ActivityItem.Kind = &.{}, limit: []const u8 = "16" };
        const cursor = try std.json.parseFromSliceLeaky(Cursor, fixed.allocator(), request.body, .{ .ignore_unknown_fields = true });
        const position = try std.fmt.parseInt(u64, cursor.position, 10);
        if (request.is("/v1/activity-page")) {
            self.pages += 1;
            const end = if (cursor.end) |value| try std.fmt.parseInt(u64, value, 10) else self.end;
            const ordinal = if (cursor.ordinal) |value| try std.fmt.parseInt(u64, value, 10) else null;
            var kinds: protocol.ActivityPage.Kinds = .{};
            for (cursor.kinds) |kind| kinds.insert(kind);
            const facts = self.page(end, position, ordinal, if (std.mem.eql(u8, cursor.direction, "backward")) .backward else .forward, kinds, try std.fmt.parseInt(u8, cursor.limit, 10));
            var out = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer out.deinit();
            try activity_reply.writePage(&out.writer, &facts);
            fake_host.respond(fd, "200 OK", "application/json", "", out.written());
        } else if (request.is("/v1/activity-content")) {
            self.contents += 1;
            if (self.drop_content) return;
            if (self.refuse_content) return fake_host.refuse(fd, .activity_unavailable, "ContentNotFound");
            if (self.canonical_content) return fake_host.respond(fd, "500 Internal Server Error", "application/json", "", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"canonical_store_failure\"}");
            fake_host.respondContent(fd, if (self.content_texts) |texts| texts[@intCast(position - 1)] else text);
        } else self.others += 1;
    }

    fn withHost(self: *FakeHost, action: anytype) !void {
        try fake_host.withHost(self, action);
    }

    fn read(self: *FakeHost, job: *Job) !void {
        try self.readWith(job, scan);
    }

    fn readWith(self: *FakeHost, job: *Job, run_read: Task.Run) !void {
        const Read = struct {
            job: *Job,
            run_read: Task.Run,
            pub fn run(action: *@This(), host: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
                const io = std.testing.io;
                const inspection = try dir.createFile(io, "inspection", .{ .read = true });
                defer inspection.close(io);
                // Part bytes get their own file so a part read does not overwrite the rendered row text.
                const parts = try dir.createFile(io, "parts", .{ .read = true });
                defer parts.close(io);
                action.job.env.store = root;
                if (action.job.env.session.len == 0) action.job.env.session = "k7m2qx";
                action.job.env.files = .{ .scratch = inspection, .action = inspection, .inspection = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = parts };
                var task: Task = .{ .io = io };
                try action.run_read(action.job, &task);
                host.shown = host.output[0..try inspection.readPositionalAll(io, &host.output, 0)];
            }
        };
        var action: Read = .{ .job = job, .run_read = run_read };
        try self.withHost(&action);
    }
};

test "SUI-164 one observation read settles an accepted Message on the Store that took it" {
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    const head = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"" ++ key ++ "\",\"delta\":\"full\",\"since\":null,\"observation\":";
    const accepted = "{\"status\":\"accepted\",\"kind\":\"message\",\"target\":\"k7m2qx\",\"state\":\"";
    const input = "\",\"input\":{\"type\":\"text\",\"bytes\":\"11\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"},\"queue\":{\"admission\":\"23\",\"admitted_at\":\"1762329000\"}";
    const binding = ",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"}";
    const work = ",\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null}}";
    const Case = struct { body: ?[]const u8, store: enum { took, other }, verdict: ?Submission.Verdict, asked: bool = true };
    const cases = [_]Case{
        .{ .body = head ++ accepted ++ "processing" ++ input ++ binding ++ work ++ "}}", .store = .took, .verdict = .taken },
        .{ .body = head ++ accepted ++ "queued" ++ input ++ work ++ "}}", .store = .took, .verdict = .queued },
        .{ .body = head ++ accepted ++ "cancelled" ++ input ++ ",\"result\":{\"status\":\"cancelled\",\"code\":\"cancelled\"}}}", .store = .took, .verdict = .stopped },
        .{ .body = head ++ "{\"status\":\"absent\"}}", .store = .took, .verdict = .unverified },
        .{ .body = head ++ "{\"status\":\"accepted\",\"kind\":\"message\",\"target\":\"a1b2c3\",\"state\":\"processing" ++ input ++ binding ++ work ++ "}}", .store = .took, .verdict = .unverified },
        .{ .body = null, .store = .took, .verdict = null },
        .{ .body = head ++ accepted ++ "processing" ++ input ++ binding ++ work ++ "}}", .store = .other, .verdict = .elsewhere, .asked = false },
    };
    const Action = struct {
        case: Case,
        pub fn run(action: *@This(), host: *FakeHost, _: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            const paths = try client.resolveClientPaths(io, root);
            var probe: Submission.Probe = .{ .store = paths.store_identity, .key = key.* };
            if (action.case.store == .other) try probe.store.set("/another-store");
            const settled = readAccepted(.{ .io = io }, &paths, "k7m2qx", probe);
            if (action.case.verdict) |verdict| try std.testing.expectEqual(verdict, try settled) else try std.testing.expect(std.meta.isError(settled));
            try std.testing.expectEqual(@as(usize, @intFromBool(action.case.asked)), host.observed);
            try std.testing.expectEqual(@as(usize, 0), host.pages + host.others);
        }
    };
    for (cases) |case| {
        var host: FakeHost = .{ .history = 0, .tail = &.{}, .end = 0, .observation = case.body };
        var action: Action = .{ .case = case };
        try host.withHost(&action);
    }
}

test "SUI-49 Message placement preserves provenance across pages" {
    const Domain = struct {
        const user = View.Mark.body ++ "please wait\nfor the build" ++ View.Mark.reset ++ "\n";
        const link = TerminalText.link_open ++ TerminalText.session_link ++ "9f8e7d" ++ TerminalText.link_end ++ "\x1b[4mPeer" ++ TerminalText.link_close ++ View.Mark.reset ++ View.Mark.summary;
        const received = View.Mark.summary ++ "← Received message from " ++ link ++ View.Mark.reset ++ "\n";
        const Sink = struct {
            out: *std.Io.Writer,
            lowest: ?u64 = null,
            pub fn feed(self: *@This(), bytes: []const u8) !void {
                try self.out.writeAll(bytes);
            }
            pub fn excluding(self: *@This(), position: u64) void {
                self.lowest = position;
            }
        };
        const Expected = struct { text: []const u8 = "", provisional: bool = false, lowest: ?u64 = null };

        fn check(root: []const u8, rows: []const protocol.ActivityItem, expected: []const Expected, held: bool) !void {
            const requests: client.Requests = .{ .io = std.testing.io };
            for ([_]bool{ false, true }) |backward| for (0..rows.len + 1) |split| {
                for (0..2) |part| {
                    const newer = (part == 1) != backward;
                    const low = if (newer) split else 0;
                    const high = if (newer) rows.len else split;
                    var offset: usize = 0;
                    while (offset < high - low) {
                        const count = @min(protocol.ActivityPage.items, high - low - offset);
                        for (0..count) |at| {
                            const index = if (backward) high - offset - at - 1 else low + offset + at;
                            var buffer: [8192]u8 = undefined;
                            var out = std.Io.Writer.fixed(&buffer);
                            var sink: Sink = .{ .out = &out };
                            const provisional = try View.render(requests, root, "k7m2qx", undefined, null, rows[index], held, &sink, false, "", .{ .viewport = .wcwidth }, .none, false);
                            try row_text.expectVisible(expected[index].text, out.buffered());
                            try std.testing.expectEqual(expected[index].provisional, provisional);
                            try std.testing.expectEqual(expected[index].lowest, sink.lowest);
                        }
                        offset += count;
                    }
                }
            };
        }

        pub fn run(_: *@This(), host: *FakeHost, _: std.Io.Dir, root: []const u8) !void {
            var peer: protocol.NamedPeer = .{ .session = .{} };
            try peer.session.set("9f8e7d");
            try peer.label.set("Peer");
            var incoming = FakeHost.message(90).admission;
            incoming.origin = .{ .peer = peer };
            incoming.admitted_at = std.math.maxInt(u64);
            for ([_]enum { person, script, session }{ .person, .script, .session }) |source| {
                for (std.enums.values(@FieldType(protocol.ActivityItem.Message, "state"))) |state| {
                    for ([_]bool{ false, true }) |held| {
                        var value = FakeHost.message(1).admission;
                        value.state = state;
                        value.turn = if (state == .applied) 1 else null;
                        value.admitted_at = std.math.maxInt(u64);
                        if (source == .script) try value.key.set("script");
                        if (source == .session) value.origin = .{ .peer = peer };
                        const rows = [_]protocol.ActivityItem{
                            .{ .position = 2, .at = 1, .value = if (source == .session) .{ .received = value } else .{ .admission = value } },
                            .{ .position = 3, .at = 1, .value = .{ .received = incoming } },
                            .{ .position = 4, .at = 1, .value = if (state == .applied) .{ .user = value } else .{ .session_changed = .{ .revision = 2, .field = .label } } },
                        };
                        const expected = [_]Expected{
                            .{ .text = if (source == .session) received else "" },
                            .{ .text = received },
                            .{ .text = if (state == .applied and source != .session) user else "" },
                        };
                        try check(root, &rows, &expected, held);
                    }
                }
            }

            const max = protocol.ActivityPage.items * 2 + 7;
            var tail: [max]FakeHost.Tail = undefined;
            var rows: [max]protocol.ActivityItem = undefined;
            var texts: [max][]const u8 = undefined;
            var words: [max][32]u8 = undefined;
            var shown: [max][128]u8 = undefined;
            var expected: [max]Expected = undefined;
            var clock_buffer: [5]u8 = undefined;
            const time = View.clock(1, &clock_buffer).?;
            var prefix_buffer: [64]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&prefix_buffer, View.Mark.sidenote ++ "{s}" ++ View.Mark.reset ++ View.Mark.body, .{time});
            for ([_]usize{ 0, 1, protocol.ActivityPage.items * 2 + 1 }) |excluded| {
                for ([_]bool{ false, true }) |applied_boundary| {
                    const stop_at = excluded + 5;
                    for (0..stop_at) |index| {
                        texts[index] = try std.fmt.bufPrint(&words[index], "Message {d}", .{index + 1});
                        var value = FakeHost.message(index + 1).admission;
                        value.admitted_at = 1;
                        value.content = .{ .value = .{ .text = .{ .length = texts[index].len, .digest = protocol.contentDigest(texts[index]) } } };
                        tail[index] = .{ .value = .{ .admission = value } };
                        expected[index] = .{};
                    }
                    tail[0].excluded_at = 2;
                    tail[1].value = .{ .stop = .{ .key = .{}, .turn = null, .cutoff = 1, .completion = .completed } };
                    if (applied_boundary) {
                        tail[2].value.admission.state = .applied;
                        tail[2].value.admission.turn = 1;
                    } else tail[2].value = .{ .session_changed = .{ .revision = 2, .field = .label } };
                    for (3..excluded + 3) |index| tail[index].excluded_at = stop_at;
                    tail[stop_at - 1].value = .{ .stop = .{ .key = .{}, .turn = null, .cutoff = excluded + 3, .completion = .completed } };
                    host.tail = tail[0..stop_at];
                    host.end = stop_at;
                    host.content_texts = texts[0..stop_at];
                    for (0..stop_at) |index| rows[index] = host.item(.{ .position = index + 1 }, stop_at);
                    expected[1] = .{ .text = try std.fmt.bufPrint(&shown[1], "◌ not sent\n{s}{s}" ++ View.Mark.reset ++ "\n\n▪ Stopped\n", .{ prefix, texts[0] }), .lowest = 1 };
                    var stop_buffer: [8192]u8 = undefined;
                    var stop_out = std.Io.Writer.fixed(&stop_buffer);
                    for (3..excluded + 3) |index| try stop_out.print("{s}◌ not sent\n{s}{s}" ++ View.Mark.reset ++ "\n", .{ if (index == 3) "" else "\n", prefix, texts[index] });
                    try stop_out.writeAll(if (excluded == 0) "▪ Stopped\n" else "\n▪ Stopped\n");
                    expected[stop_at - 1] = .{ .text = stop_out.buffered(), .lowest = if (excluded == 0) null else 4 };
                    try check(root, rows[0..stop_at], expected[0..stop_at], false);
                }
            }
        }
    };
    var host: FakeHost = .{ .history = 0, .tail = &.{}, .end = 0 };
    var domain: Domain = .{};
    try host.withHost(&domain);
}

test "CLI-35 an Activity read keeps its resolved Store across alias retarget" {
    const Host = struct {
        first: [8192]u8 = undefined,
        first_len: usize = 0,
        pub fn answer(self: *@This(), fd: std.posix.fd_t) !void {
            var request_buffer: [8192]u8 = undefined;
            const request = try fake_host.readRequest(fd, &request_buffer) orelse return;
            try std.testing.expect(request.is("/v1/activity-page"));
            if (self.first_len == 0) {
                @memcpy(self.first[0..request.body.len], request.body);
                self.first_len = request.body.len;
            } else {
                try std.testing.expectEqualSlices(u8, self.first[0..self.first_len], request.body);
            }
            var storage: [2048]u8 = undefined;
            var arena = std.heap.FixedBufferAllocator.init(&storage);
            const body = try std.json.parseFromSliceLeaky(struct { store: []const u8 }, arena.allocator(), request.body, .{ .ignore_unknown_fields = true });
            const fixture: FakeHost = .{ .history = 50, .tail = &.{}, .end = 50 };
            var page = fixture.page(50, 25, null, .backward, .full, 7);
            try page.work.workspace.set(body.store);
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            try activity_reply.writePage(&output.writer, &page);
            fake_host.respond(fd, "200 OK", "application/json", "", output.written());
        }
    };
    const Action = struct {
        pub fn run(_: *@This(), host: *Host, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            try dir.createDir(io, "other", .fromMode(0o700));
            try dir.symLink(io, ".", "alias", .{ .is_directory = true });
            var alias_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const alias = try std.fmt.bufPrint(&alias_buffer, "{s}/alias", .{root});
            const paths = try client.resolveClientPaths(io, alias);
            const requests: client.Requests = .{ .io = io };
            const cursor: protocol_reply.ActivityCursor = .{ .end = 50, .position = 25, .direction = .backward, .limit = 7 };
            try std.testing.expectError(error.InvalidSession, requests.activityPageAt(&paths, "invalid", cursor));
            try std.testing.expectError(error.InvalidCursor, requests.activityPageAt(&paths, "k7m2qx", .{ .limit = 0 }));
            var cancelled: client.Cancellation = .{};
            cancelled.requestStop();
            try std.testing.expectError(error.Cancelled, (client.Requests{ .io = io, .cancellation = &cancelled }).activityPageAt(&paths, "k7m2qx", cursor));
            const initial = try requests.activityPage(alias, "k7m2qx", cursor);
            try std.testing.expect(initial == .page);
            try std.testing.expectEqualStrings(paths.store_identity.slice(), initial.page.facts.work.workspace.slice());
            try dir.deleteFile(io, "alias");
            try dir.symLink(io, "other", "alias", .{ .is_directory = true });
            const retargeted = try client.resolveClientPaths(io, alias);
            try std.testing.expect(!paths.store_identity.eql(retargeted.store_identity.slice()));
            const reply = try requests.activityPageAt(&paths, "k7m2qx", cursor);
            try std.testing.expect(reply == .page);
            try std.testing.expectEqualStrings(paths.store_identity.slice(), reply.page.facts.work.workspace.slice());
            try std.testing.expectEqualDeep(initial.page.continuation(), reply.page.continuation());
            try std.testing.expectEqual(@as(u64, 18), reply.page.continuation().?.position);
            _ = host;
        }
    };
    var host: Host = .{};
    var action: Action = .{};
    try fake_host.withHost(&host, &action);
}

test "CLI-36 one Session scan and permission retain their resolved Store route" {
    const current = "{\"version\":\"" ++ protocol.wire_version ++ "\"," ++
        \\"type":"session_report","delta":"full","since":null,"profile":"current","session":{"reference":"k7m2qx","parent":null,"workspace":"/w","connection":"codex","model":"model-a","compaction_trigger":"115200","context_estimate":"56","output_reservation":"0","compaction_trigger_override":"115200","output_reservation_override":null,"reasoning_effort":"low","reasoning_effort_override":"low","revision":"1","tools":["bash","web_search"],"loaded_tools":["bash","web_search"],"app_tools":[],"permission_mode":"ask","instructions":{"type":"text","bytes":"0","sha256":"11fba2ec1cfcbd2a4453bc49eb07258f9742a754a795c7c3dba4fd05416f4528"},"output_schema":null,"label":null,"created_at":"1"},"archive_state":"active","pending_messages":"0","work":{"state":{"kind":"approval","since":"1"},"turn":"2","operation":"2","first_action":"2","actions":{"stop":true,"interrupt":null,"decide":"2"},"latest_outcome":null},"peers":{"from_person_at":"1"},"first_message":{"position":"1","admission":"1","admitted_at":"1","sender":null,"content":{"type":"text","bytes":"5","sha256":"295e577a7a0c2608c470cb327496d5b7f60b8f53b5ebf48f6878d2cdd614e333"}},"selected_message":"golden-mixed-key","recent_messages":[{"turn":"1","message":"golden-answer-key","outcome":"completed"}],"actions":{"count":"2","unresolved":[{"action":"2","parent_operation":"2","call_ordinal":"1","tool":"bash","permission_revision":"1","authorization":"pending","call_id":{"type":"text","bytes":"3","sha256":"8e86e6644aa2b109430eaa8ca07939190490ac61a33862f788b398d49d2e35a5"},"arguments":{"type":"text","bytes":"52","sha256":"7ef3f0e0b68ea2d333b93093dbe1261a18c901ad73ef684361bf94d12056045c"},"presentation":{"line":{"before":"Run","peer":null,"after":null},"code":"pending_permission","sign":"needs_you","publication_position":null}}],"resolved":[{"action":"1","parent_operation":"2","call_ordinal":"0","code":"denied","acceptance_position":"13","result":{"type":"text","bytes":"18","sha256":"a251e0c566a1f73bb2338367bf1cd6e75d2ebc1e0b6d0657a7debe776a3bd881"},"presentation":{"line":{"before":"Run","peer":null,"after":null},"code":"denied","sign":"stopped","publication_position":null}}]},"rejected_calls":{"count":"1","items":[{"parent_operation":"2","call_ordinal":"2","code":"unknown_tool","acceptance_position":"12","result":{"type":"text","bytes":"20","sha256":"e64dbe3bb67e66a800ef3ea2b21801b5f5d5025f4ba2d7a088788e6b4e0d23a7"},"name":{"type":"text","bytes":"5","sha256":"f23807757d15c3493a5f622898047eee4f2949fc3ae4d5d05afa1185dcbd240b"},"call_id":{"type":"text","bytes":"5","sha256":"3decf9438cc4009dec87c0e881fc714a1ad6abdd7fb6f231e1b5996e7aa26932"},"arguments":{"type":"text","bytes":"2","sha256":"de16d1a68a8e3c9eea4e69185cb547810c9ac3a2999dec7e76dbf073dac34663"},"presentation":{"line":null,"code":"unknown_tool","sign":"failed","publication_position":null}}]},"actionable_permissions":[{"action":"2","permission_revision":"1"}],"background_actions":[],"execution":{"status":"partial","dispatch_fenced":false,"custody_occupied":"0","scratch_used_bytes":"0","unavailable":["structured_output"]}}
    ;
    const Mode = enum { queued, stop, permission };
    const Host = struct {
        mode: Mode,
        change_alias: bool,
        refuse_content: bool,
        retarget_after_stop_search: bool = false,
        dir: std.Io.Dir = undefined,
        root: []const u8 = "",
        moved: bool = false,
        page_count: usize = 0,
        content_count: usize = 0,
        current_count: usize = 0,
        arguments_count: usize = 0,

        fn retarget(self: *@This()) !void {
            if (!self.change_alias or self.moved) return;
            try self.dir.deleteFile(std.testing.io, "route-alias");
            try self.dir.symLink(std.testing.io, "other", "route-alias", .{ .is_directory = true });
            self.moved = true;
        }

        pub fn answer(self: *@This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            const request = try fake_host.readRequest(fd, &buffer) orelse return;
            var storage: [4096]u8 = undefined;
            var arena = std.heap.FixedBufferAllocator.init(&storage);
            const Cursor = struct { store: []const u8, session: []const u8, action: ?[]const u8 = null, end: ?[]const u8 = null, position: ?[]const u8 = null, ordinal: ?[]const u8 = null, direction: []const u8 = "forward", kinds: []const protocol.ActivityItem.Kind = &.{}, limit: []const u8 = "16" };
            const wire = try std.json.parseFromSliceLeaky(Cursor, arena.allocator(), request.body, .{ .ignore_unknown_fields = true });
            try std.testing.expectEqualStrings(self.root, wire.store);
            try std.testing.expectEqualStrings("k7m2qx", wire.session);
            if (request.is("/v1/activity-page")) {
                self.page_count += 1;
                var page: protocol.ActivityFacts = undefined;
                if (self.mode == .permission) {
                    page = .{ .end = 2, .aggregates = .{ .as_of = 2 }, .direction = .backward, .work = .{ .revision = 1, .work = .{ .state = .{ .approval = .{ .since = 1 } }, .turn = 2, .operation = 2, .first_action = 2, .actions = .{ .stop = true, .decide = 2 } } } };
                    try page.work.workspace.set("/w");
                } else {
                    const admission = FakeHost.message(1);
                    const tails = [_]FakeHost.Tail{
                        .{ .value = admission, .excluded_at = if (self.mode == .stop) 2 else null },
                        .{ .value = .{ .stop = .{ .key = .{}, .turn = null, .cutoff = 1, .completion = .completed } } },
                    };
                    const fixture: FakeHost = .{ .history = 0, .tail = tails[0..if (self.mode == .stop) 2 else 1], .end = if (self.mode == .stop) 2 else 1, .held = self.mode == .queued };
                    const end = if (wire.end) |value| try std.fmt.parseInt(u64, value, 10) else fixture.end;
                    const position = if (wire.position) |value| try std.fmt.parseInt(u64, value, 10) else 0;
                    const ordinal = if (wire.ordinal) |value| try std.fmt.parseInt(u64, value, 10) else null;
                    var kinds: protocol.ActivityPage.Kinds = .{};
                    for (wire.kinds) |kind| kinds.insert(kind);
                    page = fixture.page(end, position, ordinal, if (std.mem.eql(u8, wire.direction, "backward")) .backward else .forward, kinds, try std.fmt.parseInt(u8, wire.limit, 10));
                }
                if (self.mode != .permission and self.page_count == 1 and !self.retarget_after_stop_search) try self.retarget();
                if (self.mode == .stop and self.page_count == 2 and self.retarget_after_stop_search) try self.retarget();
                var output = std.Io.Writer.Allocating.init(std.testing.allocator);
                defer output.deinit();
                try activity_reply.writePage(&output.writer, &page);
                fake_host.respond(fd, "200 OK", "application/json", "", output.written());
                return;
            }
            if (request.is("/v1/activity-content")) {
                self.content_count += 1;
                if (self.refuse_content) return fake_host.refuse(fd, .activity_unavailable, "ContentNotFound");
                fake_host.respondContent(fd, FakeHost.text);
                return;
            }
            if (request.is("/v1/inspect-session")) {
                self.current_count += 1;
                try self.retarget();
                fake_host.respond(fd, "200 OK", "application/json", "", current);
                return;
            }
            if (request.is("/v1/read-action-arguments")) {
                self.arguments_count += 1;
                try std.testing.expectEqualStrings("2", wire.action.?);
                fake_host.respond(fd, "200 OK", "text/plain; charset=utf-8", "", "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}");
                return;
            }
            return error.UnexpectedRequest;
        }
    };
    const Action = struct {
        mode: Mode,
        pub fn run(self: *@This(), host: *Host, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            try dir.createDir(io, "other", .fromMode(0o700));
            try dir.symLink(io, ".", "route-alias", .{ .is_directory = true });
            var alias_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const alias = try std.fmt.bufPrint(&alias_buffer, "{s}/route-alias", .{root});
            const names = [_][]const u8{ "scan-scratch", "scan-inspection", "scan-action", "scan-details", "scan-actions-0", "scan-actions-1", "scan-parts" };
            var files: [names.len]std.Io.File = undefined;
            for (names, &files) |name, *file| file.* = try dir.createFile(io, name, .{ .read = true });
            defer for (files) |file| file.close(io);
            host.dir = dir;
            host.root = root;
            var job: Job = .{ .env = .{ .store = alias, .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = if (self.mode == .queued) 1 else 2 } } };
            job.env.files = .{ .scratch = files[0], .inspection = files[1], .action = files[2], .details = files[3], .actions = .{ files[4], files[5] }, .parts = files[6] };
            var task: Task = .{ .io = io };
            if (host.refuse_content) {
                try std.testing.expectError(error.HostInvocationFailed, scan(&job, &task));
                try std.testing.expectEqualStrings("ContentNotFound", task.read_failure.?.diagnostic.code.slice());
                return;
            }
            if (self.mode == .permission) try permission(&job, &task) else try scan(&job, &task);
            try std.testing.expectEqual(host.change_alias, host.moved);
            if (self.mode == .queued) {
                try std.testing.expectEqualStrings("please wait", job.result.queued_line.?.line.slice());
                try std.testing.expectEqual(@as(usize, 1), host.content_count);
            } else if (self.mode == .stop) {
                try std.testing.expectEqual(@as(usize, 3), host.page_count);
                try std.testing.expectEqual(@as(usize, 1), host.content_count);
            } else {
                try std.testing.expectEqual(@as(?u64, 2), job.result.action);
                var card: [128]u8 = undefined;
                const drawn = try files[2].readPositionalAll(io, &card, 0);
                try std.testing.expect(std.mem.indexOf(u8, card[0..drawn], "\n  in /w\n") != null);
                try std.testing.expectEqual(@as(usize, 1), host.current_count);
                try std.testing.expectEqual(@as(usize, 0), host.content_count);
                try std.testing.expectEqual(@as(usize, 1), host.arguments_count);
            }
        }
    };
    for ([_]Mode{ .queued, .stop, .permission }) |mode| for ([_]bool{ false, true }) |change_alias| {
        var host: Host = .{ .mode = mode, .change_alias = change_alias, .refuse_content = false };
        var action: Action = .{ .mode = mode };
        try fake_host.withHost(&host, &action);
    };
    {
        var host: Host = .{ .mode = .stop, .change_alias = true, .refuse_content = false, .retarget_after_stop_search = true };
        var action: Action = .{ .mode = .stop };
        try fake_host.withHost(&host, &action);
    }
    for ([_]bool{ false, true }) |change_alias| {
        var host: Host = .{ .mode = .queued, .change_alias = change_alias, .refuse_content = true };
        var action: Action = .{ .mode = .queued };
        try fake_host.withHost(&host, &action);
    }
    try std.testing.expect(!@hasDecl(client.SessionReads, "sendCaptured"));
    try std.testing.expect(!@hasDecl(client.SessionReads, "publishAction"));
    var cancelled: Task = .{ .io = std.testing.io };
    cancelled.cancellation.requestStop();
    var invalid: Job = .{ .env = .{ .store = "/never-open", .session = "invalid" } };
    try std.testing.expectError(error.Cancelled, scan(&invalid, &cancelled));
    var task: Task = .{ .io = std.testing.io };
    try std.testing.expectError(error.InvalidSession, scan(&invalid, &task));
    invalid.env.session = "k7m2qx";
    invalid.request.feed_page = .{ .direction = .forward, .kinds = .all, .started_from = null, .from = null, .limit = 0 };
    try std.testing.expectError(error.InvalidCursor, scan(&invalid, &task));
}

test "session_reads optional first message hint reads separately and tolerates refusal" {
    for ([_]bool{ false, true }) |refuse| {
        var host: FakeHost = .{ .history = 0, .tail = &.{}, .end = 1, .refuse_content = refuse };
        var job: Job = .{ .request = .{ .hint_first = .{ .position = 1, .content = .{ .value = FakeHost.textValue() } } } };
        try host.readWith(&job, readTitleHint);
        try std.testing.expectEqual(@as(usize, 0), host.pages);
        try std.testing.expectEqual(@as(usize, 1), host.contents);
        if (refuse) {
            try std.testing.expect(job.result.hint.? == .absent);
        } else {
            try std.testing.expectEqualStrings("please wait", job.result.hint.?.line.slice());
        }
    }
    {
        var host: FakeHost = .{ .history = 0, .tail = &.{}, .end = 1 };
        var job: Job = .{ .request = .{ .hint_first = .{ .position = 1, .content = .unavailable } } };
        try host.readWith(&job, readTitleHint);
        try std.testing.expectEqual(@as(usize, 0), host.contents);
        try std.testing.expect(job.result.hint.? == .absent);
    }
    const Canonical = struct {
        pub fn run(_: *@This(), _: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
            const file = try dir.createFile(std.testing.io, "hint-parts", .{ .read = true });
            defer file.close(std.testing.io);
            var job: Job = .{ .env = .{ .store = root, .session = "k7m2qx" }, .request = .{ .hint_first = .{ .position = 1, .content = .{ .value = FakeHost.textValue() } } } };
            job.env.files.parts = file;
            var task: Task = .{ .io = std.testing.io };
            try std.testing.expectError(error.CanonicalStoreFailure, readTitleHint(&job, &task));
        }
    };
    var host: FakeHost = .{ .history = 0, .tail = &.{}, .end = 1, .canonical_content = true };
    var action: Canonical = .{};
    try host.withHost(&action);
    const Disconnect = struct {
        pub fn run(_: *@This(), _: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
            const file = try dir.createFile(std.testing.io, "hint-parts", .{ .read = true });
            defer file.close(std.testing.io);
            var job: Job = .{ .env = .{ .store = root, .session = "k7m2qx" }, .request = .{ .hint_first = .{ .position = 1, .content = .{ .value = FakeHost.textValue() } } } };
            job.env.files.parts = file;
            var task: Task = .{ .io = std.testing.io };
            try std.testing.expectError(error.TruncatedResponse, readTitleHint(&job, &task));
            try std.testing.expectEqual(client.FailureOrigin.host_transport, task.result.failure_origin);
        }
    };
    var disconnected: FakeHost = .{ .history = 0, .tail = &.{}, .end = 1, .drop_content = true };
    var disconnect: Disconnect = .{};
    try disconnected.withHost(&disconnect);
}

test "session_reads opening reads one Activity page whatever the history before it" {
    for ([_]u64{ 10, 10_000 }) |earlier| {
        var host: FakeHost = .{ .history = earlier, .tail = &.{}, .end = earlier };
        var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = earlier } } };
        try host.read(&job);
        try std.testing.expectEqual(@as(usize, 1), host.pages);
        try std.testing.expectEqual(@as(usize, 0), host.others);
    }
}

test "session_reads the queued row's line fails the read when the Host refuses it" {
    const tail = [_]FakeHost.Tail{.{ .value = FakeHost.message(1) }};
    var host: FakeHost = .{ .history = 20, .tail = &tail, .end = 21, .held = true, .refuse_content = true };
    var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 21 } } };
    try std.testing.expectError(error.HostInvocationFailed, host.read(&job));
    try std.testing.expectEqual(@as(usize, 1), host.contents);
}

test "SUI-60 the queued strip reads a parts Message's first line through its owner" {
    const texts = [_][]const u8{ "Describe this screenshot.\nmore", "" };
    const parts = [_]content_value.Part{ value_reads.PartsHost.textPart(0, texts[0]), value_reads.PartsHost.imagePart(1, 2, 2, 70) };
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &texts, .served_owner = .{ .message = 1 } };
    var queued = FakeHost.message(1).admission;
    queued.content = .{ .value = value_reads.PartsHost.value };
    queued.content.value.parts.owner = .{ .message = queued.admission };
    const tail = [_]FakeHost.Tail{.{ .value = .{ .admission = queued } }};
    var host: FakeHost = .{ .history = 20, .tail = &tail, .end = 21, .held = true, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 21 } } };
    try host.read(&job);
    try std.testing.expectEqualStrings("Describe this screenshot.", job.result.queued_line.?.line.slice());
    try std.testing.expectEqual(@as(usize, 0), host.contents);
    try std.testing.expectEqual(@as(usize, 1), parts_host.lists);
}

/// An image part whose digest is the real digest of `bytes`, so the content read verifies what it serves.
fn imagePartOf(ordinal: u32, bytes: []const u8) content_value.Part {
    var hash = protocol.contentHasher();
    hash.update(bytes);
    return .{ .ordinal = ordinal, .kind = .{ .image = .{ .media = .{ .format = .png, .width = 2, .height = 2 }, .name = null } }, .reference = .{ .length = bytes.len, .digest = hash.finalResult() } };
}

/// The process Init the image path reads: only `gpa` and `io` are used by these tests.
fn imageInit(io: std.Io) std.process.Init {
    return .{ .minimal = undefined, .arena = undefined, .gpa = std.testing.allocator, .io = io, .environ_map = undefined, .preopens = undefined };
}

fn imageDigestOf(bytes: []const u8) [32]u8 {
    var hash = protocol.contentHasher();
    hash.update(bytes);
    return hash.finalResult();
}

/// One sent Message with a caption and two images, read as the opening row of a Session whose history is empty.
const ImageMessage = struct {
    const caption = "Describe these screenshots.";
    const first = "first png";
    const second = "second png";
    const texts = [_][]const u8{ caption, first, second };
    fn parts() [3]content_value.Part {
        return .{ value_reads.PartsHost.textPart(0, caption), imagePartOf(1, first), imagePartOf(2, second) };
    }

    fn tail() [1]FakeHost.Tail {
        // A received message is not provisional, so its row has a body to render; a queued admission has none.
        var peer: protocol.NamedPeer = .{ .session = .{} };
        peer.session.set("9f8e7d") catch unreachable;
        var received = FakeHost.received(1, peer);
        received.content = .{ .value = value_reads.PartsHost.value };
        received.content.value.parts.owner = .{ .message = received.admission };
        return .{.{ .value = .{ .received = received } }};
    }
};

test "session_reads with tiles on fills a sent message's image rows and stores each shown image by digest" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const store = try draft_image_store.Store.open(io, home_buffer[0..home_length]);
    defer store.remove(io) catch {};
    const parts = ImageMessage.parts();
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &ImageMessage.texts, .served_owner = .{ .message = 1 } };
    const tail = ImageMessage.tail();
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx", .images = store, .init = imageInit(io) }, .request = .{ .opening = true, .tiles = true, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);

    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    const images = job.result.rows[0].images;
    try std.testing.expectEqual(@as(u32, 2), images.total);
    try std.testing.expectEqual(@as(u8, 2), images.count);
    const shown = images.slice();
    try std.testing.expectEqualDeep(content_value.Owner{ .message = 1 }, shown[0].owner);
    try std.testing.expectEqual(@as(u32, 1), shown[0].ordinal);
    try std.testing.expectEqual(@as(u32, 2), shown[1].ordinal);
    try std.testing.expectEqualDeep(imageDigestOf(ImageMessage.first), shown[0].reference.digest);
    try std.testing.expectEqualDeep(imageDigestOf(ImageMessage.second), shown[1].reference.digest);
    // One read per shown image; rendering this received row reads no part content.
    try std.testing.expectEqual(@as(usize, 2), parts_host.part_reads);

    const first = try store.read(gpa, io, imageDigestOf(ImageMessage.first));
    defer gpa.free(first);
    try std.testing.expectEqualStrings(ImageMessage.first, first);
    const second = try store.read(gpa, io, imageDigestOf(ImageMessage.second));
    defer gpa.free(second);
    try std.testing.expectEqualStrings(ImageMessage.second, second);
}

test "session_reads with tiles off reads no image bytes and keeps no row images" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const store = try draft_image_store.Store.open(io, home_buffer[0..home_length]);
    defer store.remove(io) catch {};
    const parts = ImageMessage.parts();
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &ImageMessage.texts, .served_owner = .{ .message = 1 } };
    const tail = ImageMessage.tail();
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx", .images = store, .init = imageInit(io) }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);

    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expectEqual(@as(u32, 0), job.result.rows[0].images.total);
    try std.testing.expectEqual(@as(usize, 0), job.result.rows[0].images.slice().len);
    // Rendering reads no part content, and no image content is read.
    try std.testing.expectEqual(@as(usize, 0), parts_host.part_reads);
    try std.testing.expect(!store.has(io, imageDigestOf(ImageMessage.first)));
    try std.testing.expect(!store.has(io, imageDigestOf(ImageMessage.second)));
}

/// One tool result whose content is the Parts value with two images, owned by the action, as the opened or closed row reads it.
const ImageToolResult = struct {
    fn tail() ![1]FakeHost.Tail {
        const line = try protocol.ToolLine.plain("Read");
        return .{.{ .value = .{ .tool_result = .{ .content = .{ .value = value_reads.PartsHost.value }, .presentation = .{ .line = line, .code = .succeeded, .sign = .finished, .publication_position = 1 }, .call = 1, .input = .unavailable } } }};
    }

    fn parts() [3]content_value.Part {
        return .{ value_reads.PartsHost.textPart(0, ImageMessage.caption), imagePartOf(1, ImageMessage.first), imagePartOf(2, ImageMessage.second) };
    }
};

test "session_reads with tiles on fills an opened tool result's image rows with its action owner and no image labels" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const store = try draft_image_store.Store.open(io, home_buffer[0..home_length]);
    defer store.remove(io) catch {};
    const parts = ImageToolResult.parts();
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &ImageMessage.texts, .served_owner = .{ .action = 9 } };
    const tail = try ImageToolResult.tail();
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx", .images = store, .init = imageInit(io) }, .request = .{ .opening = true, .tiles = true, .target = .{ .tool = .{ .key = .{ .position = 1, .ordinal = 1 }, .open = true } }, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);

    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    const images = job.result.rows[0].images;
    try std.testing.expectEqual(@as(u32, 2), images.total);
    try std.testing.expectEqual(@as(u8, 2), images.count);
    const shown = images.slice();
    try std.testing.expectEqualDeep(content_value.Owner{ .action = 9 }, shown[0].owner);
    try std.testing.expectEqual(@as(u32, 1), shown[0].ordinal);
    try std.testing.expectEqual(@as(u32, 2), shown[1].ordinal);
    try std.testing.expectEqualDeep(imageDigestOf(ImageMessage.first), shown[0].reference.digest);
    try std.testing.expectEqualDeep(imageDigestOf(ImageMessage.second), shown[1].reference.digest);
    // The output's text carries the tiles mark and no detailed image label: the tiles draw the images.
    const row = job.result.rows[0];
    const text = host.shown[@intCast(row.offset)..][0..@intCast(row.length)];
    try std.testing.expect(std.mem.indexOf(u8, text, TerminalText.tiles_on) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ImageMessage.caption) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[image ") == null);
    // One read per shown image, plus the caption text the output renders as its first line.
    try std.testing.expectEqual(@as(usize, 3), parts_host.part_reads);

    const first = try store.read(std.testing.allocator, io, imageDigestOf(ImageMessage.first));
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings(ImageMessage.first, first);
}

test "session_reads with tiles on leaves a closed tool result's images out of the row" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const store = try draft_image_store.Store.open(io, home_buffer[0..home_length]);
    defer store.remove(io) catch {};
    const parts = ImageToolResult.parts();
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &ImageMessage.texts, .served_owner = .{ .action = 9 } };
    const tail = try ImageToolResult.tail();
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx", .images = store, .init = imageInit(io) }, .request = .{ .opening = true, .tiles = true, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);

    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expectEqual(@as(u32, 0), job.result.rows[0].images.total);
    try std.testing.expectEqual(@as(usize, 0), parts_host.part_reads);
    try std.testing.expect(!store.has(io, imageDigestOf(ImageMessage.first)));
}

test "session_reads with tiles off keeps an opened tool result's image text and reads no image bytes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const store = try draft_image_store.Store.open(io, home_buffer[0..home_length]);
    defer store.remove(io) catch {};
    const parts = ImageToolResult.parts();
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &ImageMessage.texts, .served_owner = .{ .action = 9 } };
    const tail = try ImageToolResult.tail();
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx", .images = store, .init = imageInit(io) }, .request = .{ .opening = true, .tiles = false, .target = .{ .tool = .{ .key = .{ .position = 1, .ordinal = 1 }, .open = true } }, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);

    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expectEqual(@as(u32, 0), job.result.rows[0].images.total);
    try std.testing.expectEqual(@as(usize, 0), job.result.rows[0].images.slice().len);
    const row = job.result.rows[0];
    const text = host.shown[@intCast(row.offset)..][0..@intCast(row.length)];
    // The detailed label stays in the output text, and no tiles mark is written.
    try std.testing.expect(std.mem.indexOf(u8, text, "[image 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, TerminalText.tiles_on) == null);
    // Only the caption text is read, for the output's first line; no image bytes are read.
    try std.testing.expectEqual(@as(usize, 1), parts_host.part_reads);
    try std.testing.expect(!store.has(io, imageDigestOf(ImageMessage.first)));
}

test "session_reads a failed image content read leaves that image absent and the row renders" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const store = try draft_image_store.Store.open(io, home_buffer[0..home_length]);
    defer store.remove(io) catch {};
    // The second image's content is served with other bytes, so its digest check fails.
    const parts = ImageMessage.parts();
    var parts_host: value_reads.PartsHost = .{ .parts = &parts, .texts = &ImageMessage.texts, .served_owner = .{ .message = 1 }, .served = .{ .ordinal = 2, .bytes = "wrong" } };
    const tail = ImageMessage.tail();
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .parts = &parts_host };
    var job: Job = .{ .env = .{ .session = "k7m2qx", .images = store, .init = imageInit(io) }, .request = .{ .opening = true, .tiles = true, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);

    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    const row = job.result.rows[0];
    try std.testing.expectEqual(@as(u8, 2), row.images.count);
    try std.testing.expect(row.length != 0);
    // The row is not provisional, so it renders a body. The caption is not checked: this harness writes
    // every output file to one inspection file, and the parts reply overwrites the body's bytes.
    try std.testing.expect(!row.provisional);
    try std.testing.expect(store.has(io, imageDigestOf(ImageMessage.first)));
    try std.testing.expect(!store.has(io, imageDigestOf(ImageMessage.second)));
}

test "SUI-50 queued reads preserve invisible replay identities in every work state" {
    var first = FakeHost.message(1).admission;
    var second = FakeHost.message(2).admission;
    try first.key.set("01234567-89ab-4cde-8012-0123456789ab");
    try second.key.set("01234567-89ab-4cde-8012-0123456789ac");
    const tail = [_]FakeHost.Tail{ .{ .value = .{ .admission = first } }, .{ .value = .{ .admission = second } } };
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("provider_temporary_http_429");
    const states = [_]protocol.WorkState{
        .{ .idle = .{ .since = 1 } },
        .{ .pending = .{ .since = 1 } },
        .{ .working = .{ .since = 1 } },
        .{ .working = .{ .since = 1, .compaction = true } },
        .{ .retrying = .{ .since = 1, .due_at_ms = 2000, .cause = code, .attempt = 1 } },
        .{ .bash = .{ .since = 1, .call = 1, .description = null, .running = 1, .approvals = 0 } },
        .{ .approval = .{ .since = 1 } },
        .{ .stopping = .{ .since = 1 } },
        .{ .finished = .{ .since = 1 } },
        .{ .failed = .{ .since = 1, .code = code, .resets_at = null } },
        .{ .stopped = .{ .since = 1, .cause = .stop } },
    };
    var seen: std.enums.EnumSet(protocol.session_work.Kind) = .empty;
    for (states) |state| {
        seen.insert(state);
        for (0..3) |count| {
            var host: FakeHost = .{ .history = 20, .tail = tail[0..count], .end = 20 + count, .work_state = state };
            var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 20 + count } } };
            try host.read(&job);
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "please wait"));
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "for the build"));
            try std.testing.expectEqual(@as(u64, @intCast(count)), job.result.queued.count);
            try std.testing.expectEqual(count, job.result.row_count);
            const keys = [_][36]u8{ first.key.slice()[0..36].*, second.key.slice()[0..36].* };
            for (job.result.rows[0..job.result.row_count], keys[0..count]) |row, key| {
                try std.testing.expect(row.length == 0 and row.provisional);
                try std.testing.expectEqual(key, row.message_key.?);
            }
            if (count == 0) {
                try std.testing.expect(job.result.queued_line == null);
            } else {
                const shown = job.result.queued_line.?;
                try std.testing.expectEqual(@as(u64, @intCast(count)), shown.admission);
                try std.testing.expectEqualStrings("please wait", shown.line.slice());
            }
            try std.testing.expectEqualDeep(if (count == 0) @as(?Key, null) else @as(?Key, .{ .position = 21 }), firstProvisional(&job.result));
        }
    }
    try std.testing.expect(seen.eql(.full));
}

const TestRowSink = struct {
    out: *std.Io.Writer,

    pub fn feed(self: *@This(), bytes: []const u8) !void {
        try self.out.writeAll(bytes);
    }

    pub fn excluding(_: *@This(), _: u64) void {}
};

test "SUI-126 closed tool headings defer missing, truncated and corrupt output until expansion or plain rendering" {
    const Failure = enum { missing, truncated, corrupt };
    const padding: [8192]u8 = @splat('x');
    const prefix = "saved output\n" ++ padding;
    const saved = prefix ++ "A";
    const Host = struct {
        failure: Failure,
        requests: usize = 0,

        pub fn answer(self: *@This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            const request = try fake_host.readRequest(fd, &buffer) orelse return;
            self.requests += 1;
            try std.testing.expect(request.is("/v1/activity-content"));
            switch (self.failure) {
                .missing => fake_host.refuse(fd, .activity_unavailable, "ContentNotFound"),
                .corrupt => fake_host.respondContent(fd, prefix ++ "B"),
                .truncated => {
                    const header = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {0d}\r\nConnection: close\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nX-Rui-Content-Bytes: {0d}\r\nX-Rui-Next-Offset: {0d}\r\n\r\n", .{saved.len});
                    const peer: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                    try peer.writeStreamingAll(std.testing.io, header ++ prefix);
                },
            }
        }
    };
    const Render = struct {
        fold: View.Fold,

        pub fn run(self: *@This(), host: *Host, _: std.Io.Dir, root: []const u8) !void {
            const item: protocol.ActivityItem = .{ .position = 1, .at = 1, .value = .{ .tool_result = .{
                .content = .{ .value = .{ .text = .{ .length = saved.len, .digest = protocol.contentDigest(saved) } } },
                .presentation = .{ .line = try protocol.ToolLine.plain("Read file"), .code = .succeeded, .sign = .finished, .publication_position = 1 },
                .call = 1,
                .input = .unavailable,
            } } };
            var buffer: [512]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            var sink: TestRowSink = .{ .out = &writer };
            const result = View.render(.{ .io = std.testing.io }, root, "k7m2qx", undefined, null, item, false, &sink, false, "", if (self.fold == .none) .terminal else .{ .viewport = .wcwidth }, self.fold, false);
            if (self.fold == .closed) {
                try std.testing.expect(!try result);
                try std.testing.expectEqualStrings(tool_fold.heading_marker ++ "✓ Read file\n", row_text.visible(writer.buffered()));
            } else {
                // The failed read fails the whole render; the caller keeps none of the row.
                try std.testing.expectError(switch (host.failure) {
                    .missing => error.HostInvocationFailed,
                    .truncated => error.TruncatedResponse,
                    .corrupt => error.ContentBindingMismatch,
                }, result);
            }
        }
    };
    for (std.enums.values(Failure)) |failure| for ([_]View.Fold{ .closed, .{ .open = .{} }, .none }) |fold| {
        errdefer std.debug.print("failure={s} fold={s}\n", .{ @tagName(failure), @tagName(fold) });
        var host: Host = .{ .failure = failure };
        var render: Render = .{ .fold = fold };
        try fake_host.withHost(&host, &render);
        try std.testing.expectEqual(@as(usize, if (fold == .closed) 0 else 1), host.requests);
    };
}

test "a tool result a database team deleted keeps its row and opens to content unavailable without reading the Host" {
    const item: protocol.ActivityItem = .{ .position = 1, .at = 1, .value = .{ .tool_result = .{
        .content = .unavailable,
        .presentation = .{ .line = try protocol.ToolLine.plain("Read file"), .code = .succeeded, .sign = .finished, .publication_position = 1 },
        .call = 1,
        .input = .unavailable,
    } } };
    for ([_]View.Fold{ .closed, .{ .open = .{} }, .none }) |fold| {
        errdefer std.debug.print("fold={s}\n", .{@tagName(fold)});
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        var sink: TestRowSink = .{ .out = &writer };
        // No Host listens at this root, so any content read would fail the render.
        _ = try View.render(.{ .io = std.testing.io }, "/nonexistent-rui-root", "k7m2qx", undefined, null, item, false, &sink, false, "", if (fold == .none) .terminal else .{ .viewport = .wcwidth }, fold, false);
        const shown = row_text.visible(writer.buffered());
        switch (fold) {
            .closed => try std.testing.expectEqualStrings(tool_fold.heading_marker ++ "✓ Read file\n", shown),
            .open => {
                try std.testing.expect(std.mem.indexOf(u8, shown, "✓ Read file") != null);
                try std.testing.expect(std.mem.indexOf(u8, shown, View.unavailable_words) != null);
            },
            .none => {
                try std.testing.expect(std.mem.indexOf(u8, shown, "✓ Read file") != null);
                try std.testing.expect(std.mem.indexOf(u8, shown, View.unavailable_words) == null);
            },
        }
    }
}

test "Session Activity draws zero-byte assistant items without a row and still verifies their content" {
    const Host = struct {
        text: []const u8,

        pub fn answer(self: *@This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            const request = try fake_host.readRequest(fd, &buffer) orelse return;
            try std.testing.expect(request.is("/v1/activity-content"));
            fake_host.respondContent(fd, self.text);
        }
    };
    const Action = struct {
        pub fn run(_: *@This(), host: *Host, _: std.Io.Dir, root: []const u8) !void {
            for ([_]bool{ false, true }) |final| for ([_]bool{ false, true }) |colour| {
                var buffer: [256]u8 = undefined;
                var writer = std.Io.Writer.fixed(&buffer);
                var sink: TestRowSink = .{ .out = &writer };
                var item: protocol.ActivityItem = .{ .position = 1, .at = 1, .value = .{
                    .assistant = .{ .content = .{ .value = .{ .text = .{ .length = host.text.len, .digest = protocol.contentDigest(host.text) } } }, .final = final },
                } };
                const requests: client.Requests = .{ .io = std.testing.io };
                _ = try View.render(requests, root, "k7m2qx", undefined, null, item, false, &sink, colour, "", .{ .viewport = .wcwidth }, .none, false);
                if (host.text.len == 0) {
                    try std.testing.expectEqualStrings("", writer.buffered());
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, row_text.visible(writer.buffered()), host.text) != null);
                }
                item.value.assistant.content.value.text.digest = protocol.contentDigest("different");
                try std.testing.expectError(error.ContentBindingMismatch, View.render(requests, root, "k7m2qx", undefined, null, item, false, &sink, colour, "", .{ .viewport = .wcwidth }, .none, false));
            };
        }
    };
    for ([_][]const u8{ "", "Visible answer" }) |text| {
        var host: Host = .{ .text = text };
        var action: Action = .{};
        try fake_host.withHost(&host, &action);
    }
}

test "activity golden stop with interrupted ending draws one line across pages" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
        pub fn body(self: *@This(), bytes: []const u8) !void {
            if (bytes.len == 0) return;
            try self.feed(TerminalText.body_on);
            try self.feed(bytes);
            try self.feed(TerminalText.body_off);
        }

        pub fn excluding(_: *@This(), _: u64) void {}
    };
    var session: protocol.Bounded(6) = .{};
    try session.set("a1b2c3");
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("cancelled");
    const stop: protocol.ActivityItem = .{ .position = 1, .at = 1, .value = .{ .stop = .{ .key = .{}, .turn = 2, .cutoff = 0, .completion = .completed } } };
    const ended: protocol.ActivityItem = .{ .position = 2, .at = 2, .value = .{ .turn_ended = .{ .session = session, .turn = 2, .operation = 3, .ending = .stopped, .code = code, .content = .{ .value = .{ .text = .{ .length = 99, .digest = @splat(0) } } } } } };
    const page = try std.testing.allocator.create(protocol_reply.ActivityPage);
    defer std.testing.allocator.destroy(page);
    for ([_]bool{ false, true }) |colour| {
        for ([_]bool{ false, true }) |historical| {
            for ([_]bool{ false, true }) |split| {
                var buffer: [256]u8 = undefined;
                var out = std.Io.Writer.fixed(&buffer);
                var sink: Sink = .{ .out = &out };
                page.* = .{ .facts = .{ .end = 2, .count = if (split) 1 else 2, .direction = if (historical) .backward else .forward } };
                page.facts.items[0] = if (historical and !split) ended else stop;
                if (!split) page.facts.items[1] = if (historical) stop else ended;
                for (0..page.facts.count) |index| {
                    const item = page.facts.items[if (historical) page.facts.count - index - 1 else index];
                    _ = try View.render(undefined, "unused", session.slice(), undefined, null, item, false, &sink, colour, "", .{ .viewport = .wcwidth }, .none, false);
                }
                if (split) {
                    try std.testing.expectEqualStrings("", out.buffered());
                    page.facts.items[0] = ended;
                    for (0..page.facts.count) |index| {
                        const item = page.facts.items[if (historical) page.facts.count - index - 1 else index];
                        _ = try View.render(undefined, "unused", session.slice(), undefined, null, item, false, &sink, colour, "", .{ .viewport = .wcwidth }, .none, false);
                    }
                }
                try std.testing.expectEqualStrings(if (colour) "\x1b[39m▪\x1b[39m Stopped\n" else "▪ Stopped\n", row_text.visible(out.buffered()));
            }
        }
    }
    page.* = .{ .facts = .{ .end = 1, .count = 1 } };
    page.facts.items[0] = stop;
    page.facts.items[0].value.stop.turn = null;
    var buffer: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var sink: Sink = .{ .out = &out };
    _ = try View.render(undefined, "unused", session.slice(), undefined, null, page.facts.items[0], false, &sink, true, "", .{ .viewport = .wcwidth }, .none, false);
    try std.testing.expectEqualStrings("\x1b[39m▪\x1b[39m Stopped\n", row_text.visible(out.buffered()));
}

test "session_reads rendered row kinds keep their own text and feed_window draws the gap from adjacency in every order" {
    const vaxis = @import("vaxis");
    const Window = feed_window.Window;
    const Entry = feed_window.Entry;
    const Text = feed_window.Text;
    const testing = std.testing;
    const Sink = struct {
        document: *Viewport.Sized(512, true),
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
        pub fn body(self: *@This(), bytes: []const u8) !void {
            if (bytes.len == 0) return;
            try self.feed(TerminalText.body_on);
            try self.feed(bytes);
            try self.feed(TerminalText.body_off);
        }

        pub fn excluding(_: *@This(), _: u64) void {}
    };
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    const search = try protocol.ToolLine.plain("Search");
    const find = try protocol.ToolLine.plain("Find");
    const content: content_value.Value = .{ .text = .{ .length = 3, .digest = @splat(0xab) } };
    const Kind = struct { value: protocol.ActivityItem.Value, line: []const u8, packed_: bool };
    const kinds = [_]Kind{
        .{ .value = .{ .received = .{ .admission = 5, .key = .{}, .turn = 3, .state = .applied, .content = .{ .value = content }, .admitted_at = std.math.maxInt(u64), .origin = .{ .peer = peer } } }, .line = "← Received message from 9f8e7d", .packed_ = true },
        .{ .value = .{ .hosted_call = .{ .presentation = .{ .line = search, .code = .succeeded, .sign = .finished, .publication_position = null }, .action = .{ .kind = .search } } }, .line = "✓ Search", .packed_ = true },
        .{ .value = .{ .hosted_call = .{ .presentation = .{ .line = find, .code = .failed, .sign = .failed, .publication_position = null }, .action = .{ .kind = .find_in_page } } }, .line = "× Find", .packed_ = false },
        .{ .value = .{ .stop = .{ .key = .{}, .turn = null, .cutoff = 0, .completion = .completed } }, .line = "▪ Stopped", .packed_ = false },
        .{ .value = .{ .user = .{ .admission = 6, .key = .{}, .turn = 3, .state = .applied, .content = .unavailable, .admitted_at = std.math.maxInt(u64) } }, .line = "content unavailable", .packed_ = false },
        .{ .value = .{ .assistant = .{ .content = .unavailable, .final = true } }, .line = "content unavailable", .packed_ = false },
    };
    var documents: [kinds.len]Viewport.Sized(512, true) = undefined;
    var texts: [kinds.len]Text = undefined;
    for (kinds, &documents, &texts, 0..) |kind, *document, *text_, index| {
        document.* = .{};
        var sink: Sink = .{ .document = document };
        const item: protocol.ActivityItem = .{ .position = index + 1, .at = 1, .value = kind.value };
        try testing.expect(!try View.render(undefined, "unused", "k7m2qx", undefined, null, item, false, &sink, false, "", .{ .viewport = .wcwidth }, .none, false));
        try document.prepare();
        text_.* = Text.fromDocument(document);
        try testing.expect(text_.bytes[0] != '\n' and std.mem.count(u8, text_.bytes, "\n") == 1);
        try testing.expectEqual(kind.packed_, View.tight(kind.value));
    }
    var cells: [40 * 8]vaxis.Cell = undefined;
    var screen: vaxis.Screen = .{ .width = 40, .height = 8, .width_method = .unicode, .buf = &cells };
    const pane: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 40, .height = 8, .screen = &screen };
    var buffer: [64]u8 = undefined;
    const Rows = struct {
        fn at(drawn: *const vaxis.Screen, index: u16, storage: []u8) []const u8 {
            var used: usize = 0;
            var column: u16 = 0;
            while (column < drawn.width) {
                const cell = drawn.readCell(column, index).?;
                @memcpy(storage[used..][0..cell.char.grapheme.len], cell.char.grapheme);
                used += cell.char.grapheme.len;
                column += @max(1, cell.char.width);
            }
            return std.mem.trimEnd(u8, storage[0..used], " ");
        }
    };
    for (0..kinds.len) |a| for (0..kinds.len) |b| for (0..kinds.len) |c| {
        const order = [_]usize{ a, b, c };
        for (0..3) |shape| {
            var window: Window = .{};
            var entries: [3]Entry = undefined;
            for (order, &entries, 0..) |kind, *entry, at| entry.* = .{ .key = .{ .position = at + 1 }, .text = texts[kind], .tight = View.tight(kinds[kind].value) };
            switch (shape) {
                0 => try window.append(&entries),
                1 => {
                    try window.append(entries[1..]);
                    try window.prepend(entries[0..1]);
                },
                else => {
                    try window.append(entries[2..]);
                    try window.prepend(entries[1..2]);
                    try window.prepend(entries[0..1]);
                },
            }
            for (entries) |entry| try testing.expectEqualStrings(entry.text.bytes, window.text(entry.key).bytes);
            _ = window.heights(.{ .width = 40, .method = .unicode });
            @memset(&cells, .{});
            window.draw(.{ .first = 0 }, pane, true, .{}, .{}, null);
            var row: u16 = 0;
            for (order, 0..) |kind, at| {
                if (at != 0 and !((kinds[order[at - 1]].packed_ and kinds[kind].packed_) or
                    ((order[at - 1] == 1 or order[at - 1] == 2) and (kind == 1 or kind == 2))))
                {
                    try testing.expectEqualStrings("", Rows.at(&screen, row, &buffer));
                    row += 1;
                }
                try testing.expectEqualStrings(kinds[kind].line, Rows.at(&screen, row, &buffer));
                row += 1;
            }
            try testing.expectEqualStrings("", Rows.at(&screen, row, &buffer));
        }
    };
}

test "session_reads policy cursor is inclusive only for a fresh provisional replay" {
    const job: Job = .{ .request = .{ .cursor = .{ .end = 90, .position = 40, .ordinal = 2 } } };
    for ([_]u64{ 0, 1, 7 }) |ordinal| {
        const key: Key = .{ .position = 40, .ordinal = ordinal };
        for ([_]bool{ false, true }) |continuing| {
            const cursor = pageCursor(&job, .{ .direction = .forward, .kinds = .all, .started_from = key, .from = key, .replace_from = key, .continuing = continuing });
            try cursor.validate();
            try std.testing.expectEqual(if (continuing or ordinal != 0) @as(u64, 40) else 39, cursor.position);
            try std.testing.expectEqual(if (continuing) @as(?u64, ordinal) else if (ordinal != 0) ordinal - 1 else null, cursor.ordinal);
            try std.testing.expectEqual(if (continuing) @as(?u64, 90) else null, cursor.end);
        }
    }
    const edge: Key = .{ .position = 40, .ordinal = std.math.maxInt(u64) };
    const cursor = pageCursor(&job, .{ .direction = .forward, .kinds = .all, .started_from = edge, .from = edge });
    try cursor.validate();
    try std.testing.expectEqual(@as(?u64, null), cursor.ordinal);
    const above = pageCursor(&job, .{ .direction = .backward, .kinds = .visible, .started_from = edge, .from = edge });
    try above.validate();
    try std.testing.expect(!above.kinds.contains(.call));
    try std.testing.expect(!above.kinds.contains(.approval_requested));
    try std.testing.expect(above.kinds.contains(.session_changed));
    try std.testing.expect(!above.kinds.contains(.compacted));
    try std.testing.expect(above.kinds.eql(activity_read.conversation));
}

test "SUI-51 opening reads expose ordered rows and scan boundaries" {
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    const tail = [_]FakeHost.Tail{
        .{ .value = .{ .received = FakeHost.received(1, peer) } },
        .{ .value = FakeHost.message(2) },
    };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 2 };
    var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 2 } } };
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 2), job.result.row_count);
    try std.testing.expectEqualDeep(@as(?Key, .{ .position = 1 }), job.result.low);
    try std.testing.expectEqualDeep(@as(?Key, .{ .position = 2, .ordinal = std.math.maxInt(u64) }), job.result.high);
    try std.testing.expectEqual(@as(u64, 2), job.result.cursor.position);
    try std.testing.expectEqual(@as(?u64, null), job.result.cursor.ordinal);
    try std.testing.expect(job.result.at_start and job.result.at_end);
    for (job.result.rows[0..job.result.row_count], 0..) |row, index| {
        try std.testing.expectEqual(@as(u64, index + 1), row.key.position);
        try std.testing.expectEqual(index == 1, row.provisional);
        try std.testing.expectEqual(index == 0, row.tight);
        const body = host.shown[@intCast(row.offset)..][0..@intCast(row.length)];
        try std.testing.expect(index == 1 or (body.len != 0 and body[0] != '\n'));
        try std.testing.expectEqual(@as(usize, if (index == 0) 1 else 0), std.mem.count(u8, body, "Received message"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, body, "please wait"));
    }
    try std.testing.expectEqual(job.result.rows[0].length, job.result.rows[1].offset);
    try std.testing.expectEqual(@as(usize, 1), job.result.new_rows);
    try std.testing.expectEqualDeep(@as(?Key, .{ .position = 2 }), firstProvisional(&job.result));

    var empty: FakeHost = .{ .history = 0, .tail = &.{}, .end = 0 };
    job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 0 } } };
    try empty.read(&job);
    try std.testing.expectEqual(@as(usize, 0), job.result.row_count);
    try std.testing.expectEqual(@as(?Key, null), job.result.high);
    try std.testing.expect(job.result.at_start and job.result.at_end);
}

test "SUI-52 visible fills leave live read state unchanged" {
    const tail = [_]FakeHost.Tail{.{ .value = FakeHost.message(1) }};
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .held = true };
    const edge: Key = .{ .position = 1, .ordinal = std.math.maxInt(u64) };
    var job: Job = .{ .request = .{ .cursor = .{ .position = 80 }, .feed_page = .{ .direction = .backward, .kinds = .visible, .started_from = edge, .from = edge }, .open_status = true } };
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 1), host.pages);
    try std.testing.expectEqual(@as(usize, 0), host.contents);
    try std.testing.expectEqual(@as(usize, 0), host.others);
    try std.testing.expect(job.result.line == null and job.result.hint == null and !job.result.status);
    try std.testing.expectEqual(@as(u64, 0), job.result.work.revision);
    try std.testing.expectEqual(@as(u64, 0), job.result.queued.count);
    try std.testing.expectEqual(@as(u64, 0), job.result.cursor.position);
    try std.testing.expectEqual(@as(u64, 80), job.request.cursor.position);
    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expect(job.result.rows[0].length == 0);
    try std.testing.expect(job.result.rows[0].provisional);
    try std.testing.expectEqualDeep(@as(?Key, .{ .position = 1 }), firstProvisional(&job.result));
}

test "SUI-53 replay replaces queued rows and counts only new rows" {
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    var incoming = FakeHost.message(90).admission;
    incoming.origin = .{ .peer = peer };
    var applied = FakeHost.message(1).admission;
    applied.state = .applied;
    applied.turn = 1;
    for ([_]bool{ false, true }) |excluded| {
        const tail = [_]FakeHost.Tail{
            .{ .value = FakeHost.message(1), .applied_at = if (excluded) null else 24, .excluded_at = if (excluded) 24 else null },
            .{ .value = .{ .received = incoming } },
            .{ .value = .{ .received = FakeHost.received(91, peer) } },
            .{ .value = if (excluded) .{ .stop = .{ .key = .{}, .turn = null, .cutoff = 1, .completion = .completed } } else .{ .user = applied } },
        };
        var host: FakeHost = .{ .history = 20, .tail = &tail, .end = 21 };
        var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 21 } } };
        try host.read(&job);
        for ([_]u64{ 23, 24 }) |end| {
            const previous = job.result.high;
            const replay = firstProvisional(&job.result);
            host.end = end;
            job.request.cursor = job.result.cursor;
            job.request.opening = false;
            job.request.feed_page = .{ .direction = .forward, .kinds = .all, .started_from = previous, .from = replay, .replace_from = replay, .novelty_after = previous };
            job.result = .{};
            job.request.line_read = .{ .revision = 1, .end = end };
            try host.read(&job);
            try std.testing.expectEqual(@as(usize, if (end == 23) 0 else 1), std.mem.count(u8, host.shown, "please wait"));
            try std.testing.expectEqual(@as(usize, if (end == 23) 2 else 1), job.result.new_rows);
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, host.shown, "Received message"));
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "Messaged"));
            try std.testing.expectEqualDeep(if (end == 23) @as(?Key, .{ .position = 21 }) else null, firstProvisional(&job.result));
            if (end == 24) {
                try std.testing.expect(std.mem.indexOf(u8, host.shown, "Received message").? < std.mem.indexOf(u8, host.shown, "please wait").?);
                try std.testing.expectEqual(@as(usize, @intFromBool(excluded)), std.mem.count(u8, row_text.visible(host.shown), "◌ not sent"));
            }
        }
    }
}

test "SUI-54 queued replay retains its starting point across pages" {
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    var tail: [40]FakeHost.Tail = undefined;
    tail[0] = .{ .value = FakeHost.message(1) };
    for (tail[1..], 2..) |*row, admission| row.* = .{ .value = .{ .received = FakeHost.received(admission, peer) } };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1 };
    var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);
    const provisional = firstProvisional(&job.result);
    const novelty_after = job.result.high;
    host.end = tail.len;
    var counted: usize = 0;
    for ([_]u64{ 16, 32, 40 }, 0..) |expected, page_index| {
        const edge = job.result.high;
        job.request.cursor = job.result.cursor;
        job.request.feed_page = .{ .direction = .forward, .kinds = .all, .started_from = edge, .from = if (page_index == 0) provisional else edge, .replace_from = provisional, .continuing = page_index != 0, .novelty_after = novelty_after };
        job.request.opening = false;
        job.result = .{};
        job.request.line_read = .{ .revision = 1, .end = host.end };
        try host.read(&job);
        counted += job.result.new_rows;
        try std.testing.expectEqual(expected, job.result.cursor.position);
        try std.testing.expectEqual(page_index == 2, job.result.at_end);
        try std.testing.expectEqualDeep(@as(?Key, .{ .position = 1 }), job.request.feed_page.?.replace_from);
        try std.testing.expectEqualDeep(if (page_index == 0) @as(?Key, .{ .position = 1 }) else null, firstProvisional(&job.result));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "please wait"));
    }
    try std.testing.expectEqual(@as(usize, 39), counted);
}

test "SUI-55 queued Message stays invisible when work becomes idle" {
    const tail = [_]FakeHost.Tail{.{ .value = FakeHost.message(1) }};
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .held = true };
    var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 1 } } };
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expect(job.result.rows[0].length == 0);
    try std.testing.expectEqual(@as(usize, 0), job.result.new_rows);
    const edge = job.result.high;
    const replay = firstProvisional(&job.result);
    job.request.cursor = job.result.cursor;
    job.request.feed_page = .{ .direction = .forward, .kinds = .all, .started_from = edge, .from = replay, .replace_from = replay, .novelty_after = edge };
    job.request.opening = false;
    job.result = .{};
    host.held = false;
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "please wait"));
    try std.testing.expectEqual(@as(usize, 0), job.result.new_rows);
}

test "session_reads row heads are bounded with ordered exact collapsed targets" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "row", .{ .read = true });
    defer file.close(io);
    var task: Task = .{ .io = io };
    var row: RenderedRow = .{ .key = .{ .position = 1 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
    var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row };
    try capture.feed("head\n");
    for (0..20) |index| try capture.collapsedSummary(.{ .position = index + 1, .ordinal = 0, .row = false, .content = FakeHost.textValue() }, View.Mark.summary ++ "┄ prior" ++ View.Mark.reset ++ "\n");
    try std.testing.expectEqual(@as(usize, 16), row.collapsed_count);
    for (row.collapsed_targets[0..row.collapsed_count], 1..) |target, position| try std.testing.expectEqual(@as(u64, position), target.position);
    const large = try std.testing.allocator.alloc(u8, 2 * feed_window.row_capacity);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    try capture.feed(large);
    try capture.collapsedSummary(.{ .position = 99, .ordinal = 0, .row = false, .content = FakeHost.textValue() }, View.Mark.summary ++ "┄ late" ++ View.Mark.reset);
    try capture.feed("tail");
    try capture.finish();
    const shown = large[0..try file.readPositionalAll(io, large, 0)];
    try std.testing.expect(shown.len <= feed_window.row_capacity);
    try std.testing.expect(std.mem.startsWith(u8, shown, "head\n"));
    try std.testing.expect(std.mem.endsWith(u8, shown, "┄ 4 more summaries; more content omitted" ++ View.Mark.reset ++ "\n"));
    try std.testing.expect(std.mem.indexOf(u8, shown, "tail") == null);
    try std.testing.expectEqual(@as(usize, 16), row.collapsed_count);
}

test "session_reads long Session opening and visible fill each cost one page of content reads" {
    var host: FakeHost = .{ .history = 10_000, .history_users = true, .tail = &.{}, .end = 10_000 };
    var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 10_000 } } };
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 1), host.pages);
    try std.testing.expectEqual(@as(usize, 16), host.contents);
    try std.testing.expectEqual(@as(usize, 16), job.result.row_count);
    try std.testing.expect(!job.result.at_start and job.result.at_end);
    const low = job.result.low;
    const cursor = job.result.cursor;
    job.request.feed_page = .{ .direction = .backward, .kinds = .visible, .started_from = low, .from = low };
    job.request.cursor = cursor;
    job.request.opening = false;
    job.result = .{};
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 32), host.contents);
    try std.testing.expectEqual(@as(usize, 16), job.result.row_count);
    try std.testing.expectEqual(@as(usize, 2), host.pages);
}

test "Activity reveal seeks a bounded window and requires the exact identity" {
    var host: FakeHost = .{ .history = 10_000, .history_users = true, .tail = &.{}, .end = 10_000 };
    var job: Job = .{ .request = .{ .reveal = .{ .position = 5000 } } };
    try host.readWith(&job, reveal);
    try std.testing.expectEqual(@as(usize, 3), host.pages);
    try std.testing.expectEqual(@as(usize, 16), job.result.row_count);
    try std.testing.expectEqual(@as(u64, 5000), job.result.rows[7].key.position);
    try std.testing.expect(!job.result.reveal_detail);
    var missing: Job = .{ .request = .{ .reveal = .{ .position = 5000, .ordinal = 1 } } };
    try std.testing.expectError(error.ActivityTargetMissing, host.readWith(&missing, reveal));
}

test "Activity reveal opens exact call and queued admission content" {
    const Action = struct {
        pub fn run(_: *@This(), host: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            const scratch = try dir.createFile(io, "reveal-scratch", .{ .read = true });
            defer scratch.close(io);
            const display = try dir.createFile(io, "display", .{ .read = true });
            defer display.close(io);
            var job: Job = .{ .env = .{ .store = root, .session = "k7m2qx", .files = .{ .scratch = scratch, .action = display, .inspection = display, .details = display, .actions = .{ display, display }, .parts = display } }, .request = .{ .reveal = .{ .position = 1 } } };
            var task: Task = .{ .io = io };
            try reveal(&job, &task);
            try std.testing.expect(job.result.reveal_detail);
            try std.testing.expect(job.result.landed == null);
            // A call also looks one page on for the result that answers it.
            try std.testing.expectEqual(@as(usize, if (host.tail[0].value == .call) 3 else 2), host.pages);
            try std.testing.expectEqual(@as(usize, 1), host.contents);
            var shown: [1024]u8 = undefined;
            const page = shown[0..try display.readPositionalAll(io, &shown, 0)];
            try std.testing.expect(std.mem.indexOf(u8, page, FakeHost.text) != null);
            try std.testing.expect(std.mem.indexOf(u8, page, "--position 1 --ordinal 0") != null);
        }
    };
    const call: protocol.ActivityItem.Value = .{ .call = .{ .position = 1, .operation = 1, .turn = 1, .call_ordinal = 0, .action = 1, .rejection = null, .fields = @splat(.{ .length = 0, .digest = @splat(0) }) } };
    for ([_]protocol.ActivityItem.Value{ FakeHost.message(1), call }) |value| {
        const tail = [_]FakeHost.Tail{.{ .value = value }};
        var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1 };
        var action: Action = .{};
        try host.withHost(&action);
    }
}

test "Activity reveal of a call lands on the tool row of the result that answers it" {
    const Action = struct {
        pub fn run(_: *@This(), _: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            const scratch = try dir.createFile(io, "reveal-scratch", .{ .read = true });
            defer scratch.close(io);
            const display = try dir.createFile(io, "display", .{ .read = true });
            defer display.close(io);
            var job: Job = .{ .env = .{ .store = root, .session = "k7m2qx", .files = .{ .scratch = scratch, .action = display, .inspection = display, .details = display, .actions = .{ display, display }, .parts = display } }, .request = .{ .reveal = .{ .position = 1 } } };
            var task: Task = .{ .io = io };
            try reveal(&job, &task);
            try std.testing.expect(!job.result.reveal_detail);
            const landed = job.result.landed.?;
            try std.testing.expectEqual(@as(u64, 2), landed.position);
            var shown = false;
            for (job.result.shownRows()) |row| shown = shown or row.key.order(landed) == .eq;
            try std.testing.expect(shown);
        }
    };
    const line = try protocol.ToolLine.plain("List files");
    const tail = [_]FakeHost.Tail{
        .{ .value = .{ .call = .{ .position = 1, .operation = 1, .turn = 1, .call_ordinal = 0, .action = 1, .rejection = null, .fields = @splat(.{ .length = 0, .digest = @splat(0) }) } } },
        .{ .value = .{ .tool_result = .{ .content = .{ .value = .{ .text = FakeHost.content() } }, .presentation = .{ .line = line, .code = .succeeded, .sign = .finished, .publication_position = 2 }, .call = 1, .input = .unavailable } } },
    };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = tail.len };
    var action: Action = .{};
    try host.withHost(&action);
}

test "session_reads row caps never split UTF-8 scalars or presentation controls" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "row", .{ .read = true });
    defer file.close(io);
    var task: Task = .{ .io = io };
    const bytes = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 100);
    defer std.testing.allocator.free(bytes);
    const Document = Viewport.Sized(feed_window.row_capacity + 100, true);
    const document = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(document);
    for ([_][]const u8{ "é", "💚", View.Mark.summary, TerminalText.link_open ++ "file:///tmp/a" ++ TerminalText.link_end, TerminalText.link_open ++ "file:///tmp/" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ TerminalText.link_end }) |piece| {
        for (0..piece.len + 1) |remaining| {
            @memset(bytes, 'x');
            var row: RenderedRow = .{ .key = .{ .position = 1 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
            var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row };
            try file.setLength(io, 0);
            try capture.feed(bytes[0 .. feed_window.row_capacity - RowCapture.notice_capacity - remaining]);
            for (piece) |byte| try capture.feed(&.{byte});
            try capture.feed("exceeds the cap");
            try capture.finish();
            const shown = bytes[0..try file.readPositionalAll(io, bytes, 0)];
            try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
            document.* = .{};
            try document.append(shown);
            try document.prepare();
            try std.testing.expect(std.mem.indexOf(u8, document.text(), "More") != null);
        }
    }
}

test "capped stop row reports the exact excluded identity without changing its prefix" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "stopped-row", .{ .read = true });
    defer file.close(io);
    const bytes = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 100);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    var task: Task = .{ .io = io };
    const earlier: View.Collapsed = .{ .position = 1, .ordinal = 0, .content = FakeHost.textValue(), .row = false };
    var baseline_row: RenderedRow = .{ .key = .{ .position = 9 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
    var baseline: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &baseline_row };
    try baseline.feed("earlier stopped input\n");
    try baseline.collapsedSummary(earlier, View.Mark.summary ++ "┄ Earlier full message" ++ View.Mark.reset ++ "\n");
    try baseline.feed(bytes);
    try baseline.finish();
    const expected = try std.testing.allocator.alloc(u8, @intCast(baseline.length));
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqual(expected.len, try file.readPositionalAll(io, expected, 0));
    try file.setLength(io, 0);
    var row: RenderedRow = .{ .key = .{ .position = 9 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
    var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row, .watch_key = @splat('K') };
    try capture.feed("earlier stopped input\n");
    try capture.collapsedSummary(earlier, View.Mark.summary ++ "┄ Earlier full message" ++ View.Mark.reset ++ "\n");
    try capture.feed(bytes);
    try std.testing.expect(capture.cut);
    capture.excludedMessage(&@as([36]u8, @splat('J')));
    try std.testing.expect(capture.excluded_key == null);
    capture.excludedMessage(&@as([36]u8, @splat('K')));
    try capture.finish();
    const shown = bytes[0..try file.readPositionalAll(io, bytes, 0)];
    try std.testing.expectEqualStrings(expected, shown);
    try std.testing.expectEqual(baseline_row.collapsed_count, row.collapsed_count);
    try std.testing.expectEqualDeep(baseline_row.collapsed_targets[0], row.collapsed_targets[0]);
    try std.testing.expect(std.mem.indexOf(u8, shown, "More content omitted") != null);
    try std.testing.expectEqual(@as(?[36]u8, @as([36]u8, @splat('K'))), capture.excluded_key);
}

test "session_reads stopped collapsed Messages retain their exact ordered identities up to the metadata bound" {
    const text = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen";
    for ([_]usize{ 3, 15, 16, 17 }) |count| {
        var tail: [18]FakeHost.Tail = undefined;
        var texts: [18][]const u8 = @splat(text);
        for (tail[0..count], 1..) |*row, position| {
            var message = FakeHost.message(position).admission;
            if (position == count) try message.key.set(&@as([36]u8, @splat('K')));
            message.content = .{ .value = .{ .text = .{ .length = text.len, .digest = protocol.contentDigest(text) } } };
            row.* = .{ .value = .{ .admission = message }, .excluded_at = count + 1 };
        }
        tail[count] = .{ .value = .{ .stop = .{ .key = .{}, .turn = null, .cutoff = count, .completion = .completed } } };
        var host: FakeHost = .{ .history = 0, .tail = tail[0 .. count + 1], .content_texts = &texts, .end = count + 1 };
        var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = count + 1 }, .local_message_key = @splat('K') } };
        try host.read(&job);
        try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
        const row = &job.result.rows[0];
        try std.testing.expectEqual(@as(?[36]u8, @as([36]u8, @splat('K'))), row.excluded_key);
        try std.testing.expectEqual(@min(count, 16), row.collapsed_count);
        try std.testing.expectEqual(@min(count, 16) + @intFromBool(count > 16), std.mem.count(u8, host.shown, "┄"));
        try std.testing.expectEqual(@as(u64, count + 1), row.key.position);
        var document: Viewport.Sized(feed_window.row_capacity, true) = .{};
        try document.append(host.shown);
        try document.prepare();
        try std.testing.expectEqual(@min(count, 16) + @intFromBool(count > 16), document.collapsed(0, document.length).count);
        if (count > 16) try std.testing.expect(std.mem.endsWith(u8, document.text(), "┄ 1 more summary\n"));
        for (row.collapsed_targets[0..row.collapsed_count], 1..) |target, position| {
            try std.testing.expectEqual(@as(u64, position), target.position);
            try std.testing.expectEqual(View.Collapsed{ .position = position, .ordinal = 0, .row = false, .content = .{ .text = .{ .length = text.len, .digest = protocol.contentDigest(text) } } }, target);
        }
    }
}

test "session_reads a row cut at the limit (an answer, or a sent message opened in place) ends in the mark that opens it whole" {
    const Domain = struct {
        text: []const u8,
        reference: content_value.Reference,
        opened: bool,
        pub fn run(self: *@This(), host: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            const inspection = try dir.createFile(io, "inspection", .{ .read = true });
            defer inspection.close(io);
            const scratch = try dir.createFile(io, "message-stage", .{ .read = true });
            defer scratch.close(io);
            var job: Job = .{ .env = .{ .store = root, .session = "k7m2qx", .init = imageInit(io), .files = .{ .scratch = scratch, .inspection = inspection, .action = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection } }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 1 } } };
            if (self.opened) job.request.target = .{ .tool = .{ .key = .{ .position = 1 }, .open = true } };
            var task: Task = .{ .io = io };
            try scan(&job, &task);
            const row = job.result.rows[0];
            try std.testing.expect(row.length <= feed_window.row_capacity);
            try std.testing.expectEqual(@as(usize, 1), row.collapsed_count);
            const target = row.collapsed_targets[0];
            try std.testing.expectEqualDeep(content_value.Value{ .text = self.reference }, target.content);
            try std.testing.expectEqual(@as(u64, 1), target.position);
            try std.testing.expectEqual(@as(u64, 0), target.ordinal);
            try std.testing.expect(!target.row);
            var document: Viewport.Sized(feed_window.row_capacity + 100, true) = .{};
            var preview: [feed_window.row_capacity]u8 = undefined;
            try document.append(preview[0..try inspection.readPositionalAll(io, &preview, 0)]);
            try document.prepare();
            try std.testing.expectEqual(@as(usize, 1), document.collapsed(0, document.length).count);
            job.request.target = .{ .message = target };
            try fullMessage(&job, &task);
            const shown = try std.testing.allocator.alloc(u8, self.text.len + 1024);
            defer std.testing.allocator.free(shown);
            const length = try inspection.readPositionalAll(io, shown, 0);
            try std.testing.expect(std.mem.indexOf(u8, shown[0..length], self.text) != null);
            try std.testing.expectEqual(@as(usize, 2), host.contents);
        }
    };
    const text = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 500);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    @memcpy(text[text.len - 12 ..], "WHOLE answer");
    var hash = protocol.contentHasher();
    hash.update(text);
    const reference: content_value.Reference = .{ .length = text.len, .digest = hash.finalResult() };
    const content: content_value.Available = .{ .value = .{ .text = reference } };
    const answer = [_]FakeHost.Tail{.{ .value = .{ .assistant = .{ .content = content, .final = true } } }};
    const sent = [_]FakeHost.Tail{.{ .value = .{ .user = .{ .admission = 1, .key = .{}, .turn = 1, .state = .applied, .content = content, .admitted_at = 1 } } }};
    for ([_]struct { tail: []const FakeHost.Tail, opened: bool }{ .{ .tail = &answer, .opened = false }, .{ .tail = &sent, .opened = true } }) |case| {
        var host: FakeHost = .{ .history = 0, .tail = case.tail, .end = 1, .content_texts = &.{text} };
        var domain: Domain = .{ .text = text, .reference = reference, .opened = case.opened };
        try host.withHost(&domain);
    }
}

test "session_reads a long answer reads in pieces: the opening page ends at its last piece, the rest come from the cache" {
    const Domain = struct {
        text: []const u8,
        pub fn run(self: *@This(), host: *FakeHost, dir: std.Io.Dir, root: []const u8) !void {
            const io = std.testing.io;
            const inspection = try dir.createFile(io, "inspection", .{ .read = true });
            defer inspection.close(io);
            const scratch = try dir.createFile(io, "message-stage", .{ .read = true });
            defer scratch.close(io);
            const pieces_file = try dir.createFile(io, "pieces", .{ .read = true });
            defer pieces_file.close(io);
            var cache: Env.Pieces = .{};
            var job: Job = .{ .env = .{ .store = root, .session = "k7m2qx", .init = imageInit(io), .files = .{ .scratch = scratch, .inspection = inspection, .action = inspection, .details = inspection, .actions = .{ inspection, inspection }, .parts = inspection }, .pieces = .{ .file = pieces_file, .cache = &cache } }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 1 } } };
            var task: Task = .{ .io = io };
            try scan(&job, &task);
            const contents = host.contents;
            try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
            const last = job.result.rows[0];
            try std.testing.expect(last.pieces >= 5);
            try std.testing.expectEqual(last.pieces - 1, last.key.piece);
            try std.testing.expectEqual(last.key, job.result.low.?);
            try std.testing.expect(!job.result.at_start);
            var shown: [feed_window.row_capacity]u8 = undefined;
            const text = try std.testing.allocator.alloc(u8, self.text.len + 4096);
            defer std.testing.allocator.free(text);
            var start = text.len;
            var row = last;
            while (true) {
                try std.testing.expect(row.length <= feed_window.row_capacity);
                const bytes = shown[0..try inspection.readPositionalAll(io, shown[0..@intCast(row.length)], row.offset)];
                var document: Viewport.Sized(feed_window.row_capacity, true) = .{};
                try document.append(bytes);
                try document.prepare();
                const piece_text = document.text();
                start -= piece_text.len;
                @memcpy(text[start..][0..piece_text.len], piece_text);
                if (row.key.piece == 0) break;
                job.request = .{ .line_read = .{ .revision = 1, .end = 1 }, .feed_read = .fill_above, .feed_page = .{ .direction = .backward, .kinds = .visible, .started_from = row.key, .from = row.key, .piece = true } };
                job.result = .{};
                try nextPiece(&job, &task);
                try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
                try std.testing.expectEqual(row.key.piece - 1, job.result.rows[0].key.piece);
                row = job.result.rows[0];
            }
            try std.testing.expectEqual(contents, host.contents);
            try std.testing.expect(std.mem.indexOf(u8, text[start..], "first line") != null);
            try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text[start..], "\n"), "WHOLE answer"));
            try std.testing.expectEqual(std.mem.count(u8, self.text, "x"), std.mem.count(u8, text[start..], "x"));
            job.request = .{ .line_read = .{ .revision = 1, .end = 1 }, .feed_read = .fill_below, .feed_page = .{ .direction = .forward, .kinds = .visible, .started_from = row.key, .from = row.key, .piece = true } };
            job.result = .{};
            cache.drawn = null;
            try nextPiece(&job, &task);
            try std.testing.expectEqual(@as(u32, 1), job.result.rows[0].key.piece);
            try std.testing.expectEqual(contents + 1, host.contents);
        }
    };
    const text = try std.testing.allocator.alloc(u8, 6 * feed_window.row_capacity);
    defer std.testing.allocator.free(text);
    for (text, 0..) |*byte, at| byte.* = if (at % 64 == 63) '\n' else 'x';
    @memcpy(text[0..11], "first line\n");
    @memcpy(text[text.len - 13 ..], "WHOLE answer\n");
    var hash = protocol.contentHasher();
    hash.update(text);
    const content: content_value.Available = .{ .value = .{ .text = .{ .length = text.len, .digest = hash.finalResult() } } };
    const answer = [_]FakeHost.Tail{.{ .value = .{ .assistant = .{ .content = content, .final = true } } }};
    var host: FakeHost = .{ .history = 0, .tail = &answer, .end = 1, .content_texts = &.{text} };
    var domain: Domain = .{ .text = text };
    try host.withHost(&domain);
}

test "session_reads cap target follows prior collapsed markers without mispairing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "row", .{ .read = true });
    defer file.close(io);
    var task: Task = .{ .io = io };
    const large = try std.testing.allocator.alloc(u8, feed_window.row_capacity * 2);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    for (0..17) |prior| {
        try file.setLength(io, 0);
        var row: RenderedRow = .{ .key = .{ .position = 99 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
        const target: View.Collapsed = .{ .position = 99, .ordinal = 7, .row = false, .content = FakeHost.textValue() };
        var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row, .cap_target = target };
        for (0..prior) |index| {
            try capture.collapsedSummary(.{ .position = index + 1, .ordinal = 0, .row = true, .content = FakeHost.textValue() }, View.Mark.summary ++ "┄ prior" ++ View.Mark.reset ++ "\n");
        }
        try capture.feed(large);
        try capture.finish();
        var document: Viewport.Sized(feed_window.row_capacity + 100, true) = .{};
        var preview: [feed_window.row_capacity]u8 = undefined;
        try document.append(preview[0..try file.readPositionalAll(io, &preview, 0)]);
        try document.prepare();
        const keyed = prior < row.collapsed_targets.len;
        try std.testing.expectEqual(prior + 1, document.collapsed(0, document.length).count);
        try std.testing.expectEqual(prior + @intFromBool(keyed), row.collapsed_count);
        for (row.collapsed_targets[0..prior], 1..) |value, position| try std.testing.expectEqual(@as(u64, position), value.position);
        if (keyed) try std.testing.expectEqualDeep(target, row.collapsed_targets[prior]);
    }
}

test "session_reads summary byte overflow retains neither partial mark nor target before exact source cap" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "summary-cap", .{ .read = true });
    defer file.close(io);
    var task: Task = .{ .io = io };
    const bytes = try std.testing.allocator.alloc(u8, feed_window.row_capacity);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    for ([_]View.Collapsed{ .{ .position = 37, .ordinal = 2, .row = false, .content = FakeHost.textValue() }, .{ .position = 39, .ordinal = 3, .row = true, .content = FakeHost.textValue() } }) |source| {
        try file.setLength(io, 0);
        @memset(bytes, 'x');
        var row: RenderedRow = .{ .key = .{ .position = source.position }, .offset = 0, .length = 0, .tight = false, .provisional = false };
        var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row, .cap_target = source };
        try capture.feed(bytes[0 .. feed_window.row_capacity - RowCapture.notice_capacity - 5]);
        var omitted = source;
        omitted.position = 100;
        try View.writeCollapsed(&capture, omitted, View.Mark.summary ++ "┄ missing summary" ++ View.Mark.reset);
        try std.testing.expect(capture.cut);
        try std.testing.expectEqual(@as(usize, 0), row.collapsed_count);
        try capture.finish();
        try std.testing.expectEqual(@as(usize, 1), row.collapsed_count);
        try std.testing.expectEqualDeep(source, row.collapsed_targets[0]);
        const shown = bytes[0..try file.readPositionalAll(io, bytes, 0)];
        try std.testing.expect(shown.len <= feed_window.row_capacity);
        try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
        try std.testing.expect(std.mem.indexOf(u8, shown, "missing summary") == null);
        var document: Viewport.Sized(feed_window.row_capacity, true) = .{};
        try document.append(shown);
        try document.prepare();
        try std.testing.expectEqual(@as(usize, 1), document.collapsed(0, document.length).count);
    }
}

test "chat info worker owns typed model and label bytes until completion" {
    var job: Job = .{};
    var label = "lane four".*;
    try job.request.setInfoEdit(.{ .label = &label });
    @memset(&label, 'x');
    try std.testing.expectEqualStrings("lane four", job.request.infoEdit().?.label);
    const copied = job.request;
    @memset(&job.request.command_text, 'y');
    try std.testing.expectEqualStrings("lane four", copied.infoEdit().?.label);
    var model = "future-chat".*;
    try job.request.setInfoEdit(.{ .model = &model });
    @memset(&model, 'x');
    try std.testing.expectEqualStrings("future-chat", job.request.infoEdit().?.model);
    try job.request.setInfoEdit(.{ .permission = .ask });
    try std.testing.expectEqual(ChatInfo.Edit{ .permission = .ask }, job.request.infoEdit().?);
}

test "SUI-16 session_reads recall passes over a Message the draft refuses in one step, whatever refuses it" {
    for ([_]?[]const u8{ "\x01x", "\u{301}x", null }) |refused| for (0..3) |bad| {
        errdefer std.debug.print("refused={any} bad position={d}\n", .{ refused, bad + 1 });
        var texts = [_][]const u8{ "older", "middle", "newer" };
        texts[bad] = refused orelse "parts";
        var tail: [3]FakeHost.Tail = undefined;
        for (&tail, texts, 1..) |*row, body, admission| {
            var value = FakeHost.message(admission);
            const reference: content_value.Reference = .{ .length = body.len, .digest = protocol.contentDigest(body) };
            value.admission.content = .{ .value = if (refused == null and admission == bad + 1) .{ .parts = .{ .identity = reference, .owner = .{ .message = admission } } } else .{ .text = reference } };
            row.* = .{ .value = value };
        }
        var host: FakeHost = .{ .history = 0, .tail = &tail, .end = tail.len, .content_texts = &texts };
        var from: ?Input.Recalled = null;
        var shown: [3]?u64 = .{ null, null, null };
        var passed: [3]bool = .{ false, false, false };
        for (0..3) |press| {
            var job: Job = .{ .request = .{ .recall = .{ .from = from, .older = true, .revision = 0 } } };
            try host.readWith(&job, recall);
            passed[press] = job.result.recall_passed;
            const found = job.result.recalled orelse break;
            try std.testing.expectEqual(texts[@intCast(found.at.position - 1)].len, found.length);
            shown[press] = found.at.position;
            from = found.at;
        }
        const expected_shown: [3]?u64 = switch (bad) {
            0 => .{ 3, 2, null },
            1 => .{ 3, 1, null },
            else => .{ 2, 1, null },
        };
        const expected_passed: [3]bool = switch (bad) {
            0 => .{ false, false, true },
            1 => .{ false, true, false },
            else => .{ true, false, false },
        };
        try std.testing.expectEqual(expected_shown, shown);
        try std.testing.expectEqual(expected_passed, passed);
        try std.testing.expectEqual(@as(usize, if (refused == null) 2 else 3), host.contents);
    };
}

test "SUI-56 selection extraction includes shown Messages and excludes undisplayed text" {
    const gpa = std.testing.allocator;
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    try peer.label.set("Other Session");
    var received = FakeHost.message(2).admission;
    received.origin = .{ .peer = peer };
    const source = "  雪e\u{301}\n  body\n\nlast";
    var authored = FakeHost.message(1);
    authored.admission.content = .{ .value = .{ .text = .{ .length = source.len, .digest = protocol.contentDigest(source) } } };
    const Case = enum { person, peer, stopped };
    for (std.enums.values(Case)) |case| {
        const tail = [_]FakeHost.Tail{
            .{ .value = switch (case) {
                .peer => .{ .received = received },
                else => authored,
            }, .excluded_at = if (case == .stopped) 3 else null },
            .{ .value = .{ .received = received } },
            .{ .value = .{ .stop = .{ .key = .{}, .turn = null, .cutoff = 2, .completion = .completed } } },
        };
        var host: FakeHost = .{ .history = 0, .tail = tail[0..if (case == .stopped) 3 else 1], .end = if (case == .stopped) 3 else 1, .content_texts = &.{source} };
        var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = host.end } } };
        try host.read(&job);
        try std.testing.expectEqual(@as(usize, if (case == .stopped) 2 else 1), job.result.row_count);
        const document = try gpa.create(Viewport.Sized(feed_window.row_capacity, true));
        defer gpa.destroy(document);
        document.* = .{};
        const window = try gpa.create(feed_window.Window);
        defer gpa.destroy(window);
        window.* = .{};
        for (job.result.rows[0..job.result.row_count]) |row| {
            document.clear();
            try document.append(host.shown[@intCast(row.offset)..][0..@intCast(row.length)]);
            try document.prepare();
            try window.append(&.{.{ .key = row.key, .text = feed_window.Text.fromDocument(document) }});
        }
        document.clear();
        try document.append("Finished\n" ++ View.Mark.body ++ "unknown lookalike body\n" ++ View.Mark.reset);
        try document.prepare();
        try window.append(&.{.{ .key = .{ .position = 4 }, .text = feed_window.Text.fromDocument(document) }});
        const result = try @import("transcript_selection.zig").copy(gpa, &window.document, .{ .from = 0, .to = window.document.length });
        defer gpa.free(result.text.bytes);
        const selected = result.text.bytes;
        errdefer std.debug.print("selected={s}\n", .{selected});
        try std.testing.expect(std.mem.indexOf(u8, selected, "Finished\nunknown lookalike body") != null);
        for ([_][]const u8{ "雪e\u{301}", "body\n\nlast", "not sent" }) |visible| {
            try std.testing.expectEqual(case == .stopped, std.mem.indexOf(u8, selected, visible) != null);
        }
        if (case != .person) try std.testing.expect(std.mem.indexOf(u8, selected, "Other Session") != null);
        try std.testing.expect(std.mem.indexOf(u8, selected, "rui-session:") == null);
    }
}

test "quote body extraction clears provenance at bounded capture notices and split controls" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "quote-cap", .{ .read = true });
    defer file.close(io);
    var task: Task = .{ .io = io };
    const bytes = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 128);
    defer std.testing.allocator.free(bytes);
    const document = try std.testing.allocator.create(Viewport.Sized(feed_window.row_capacity + 128, true));
    defer std.testing.allocator.destroy(document);
    for ([_][]const u8{ "é", "\x1b[1m", TerminalText.link_open ++ "https://example.test/" ++ TerminalText.link_end, TerminalText.body_off }) |piece| {
        for (0..piece.len + 1) |remaining| {
            try file.setLength(io, 0);
            @memset(bytes, 'x');
            var row: RenderedRow = .{ .key = .{ .position = 1 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
            var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row };
            try capture.body(bytes[0 .. feed_window.row_capacity - RowCapture.notice_capacity - TerminalText.body_on.len - remaining]);
            for (piece) |byte| try capture.body(&.{byte});
            try capture.body("exceeds the cap");
            try capture.finish();
            const shown = bytes[0..try file.readPositionalAll(io, bytes, 0)];
            document.* = .{};
            try document.append(shown);
            try document.prepare();
            const notice = std.mem.indexOf(u8, document.text(), "More").?;
            try std.testing.expect(document.bodyAt(0));
            for (notice..document.length) |at| try std.testing.expect(!document.bodyAt(at));
        }
    }
}

test "chat info worker owns semantic tool edits across source reuse" {
    const job = try std.testing.allocator.create(Job);
    defer std.testing.allocator.destroy(job);
    var edit: ChatInfo.Edit = .{ .tools = .{
        .allowed = try .of(&.{ "bash", "none" }),
        .loaded = try .of(&.{"none"}),
    } };
    try job.request.setInfoEdit(edit);
    @memset(edit.tools.allowed.names.bytes[0..edit.tools.allowed.names.len], 'x');
    @memset(edit.tools.loaded.names.bytes[0..edit.tools.loaded.names.len], 'y');
    edit.tools.allowed.names.len = 0;
    edit.tools.loaded.names.len = 0;
    try std.testing.expectEqualStrings("bash none", job.request.infoEdit().?.tools.allowed.names.slice());
    try std.testing.expectEqualStrings("none", job.request.infoEdit().?.tools.loaded.names.slice());
}

test "session_reads native queued personal bands preserve peer presentation and hide background Actions" {
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    var incoming = FakeHost.message(1).admission;
    incoming.origin = .{ .peer = peer };
    var background = FakeHost.message(2).admission;
    background.origin = .{ .action = 19 };
    const tail = [_]FakeHost.Tail{ .{ .value = .{ .received = incoming } }, .{ .value = .{ .received = background } } };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 2, .held = true };
    var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 2 } } };
    try host.read(&job);
    try std.testing.expect(std.mem.indexOf(u8, host.shown, "Received message") != null);
    try std.testing.expect(std.mem.indexOf(u8, host.shown, "Background Action 19") == null);
    try std.testing.expect(std.mem.indexOf(u8, host.shown, TerminalText.user_message_on) == null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "please wait"));
    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    for (job.result.rows[0..job.result.row_count]) |row| {
        try std.testing.expect(row.length != 0);
        try std.testing.expect(!row.provisional and row.message_key == null);
    }
}

test "session_reads hides every background Action admission without fetching content" {
    for ([_]bool{ false, true }) |held| {
        for ([_]protocol.ActivityItem.Kind{ .received, .user }) |kind| for (std.enums.values(@FieldType(protocol.ActivityItem.Message, "state"))) |state| {
            if (kind == .user and state != .applied) continue;
            var background = FakeHost.message(7).admission;
            background.state = state;
            background.turn = if (state == .applied) 1 else null;
            background.origin = .{ .action = 19 };
            const value: protocol.ActivityItem.Value = switch (kind) {
                .received => .{ .received = background },
                .user => .{ .user = background },
                else => unreachable,
            };
            const tail = [_]FakeHost.Tail{.{ .value = value }};
            var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 1, .held = held, .refuse_content = true };
            var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 1 } } };
            try host.read(&job);
            try std.testing.expectEqual(@as(usize, 0), host.contents);
            try std.testing.expectEqual(@as(usize, 0), job.result.row_count);
            try std.testing.expectEqual(@as(u64, 0), job.result.queued.count);
            try std.testing.expect(job.result.queued_line == null);
            try std.testing.expectEqualDeep(@as(?Key, .{ .position = 1 }), job.result.low);
            try std.testing.expectEqual(@as(u64, 1), job.result.cursor.position);
        };
    }
}

test "session_reads queued summary ignores background Actions among person and peer Messages" {
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    const newest_text = "update the docs\nwith this example";
    var newest = FakeHost.message(2).admission;
    newest.content = .{ .value = .{ .text = .{ .length = newest_text.len, .digest = protocol.contentDigest(newest_text) } } };
    var incoming = FakeHost.message(3).admission;
    incoming.origin = .{ .peer = peer };
    var background = FakeHost.message(4).admission;
    background.origin = .{ .action = 19 };
    const tail = [_]FakeHost.Tail{
        .{ .value = FakeHost.message(1) },
        .{ .value = .{ .admission = newest } },
        .{ .value = .{ .received = incoming } },
        .{ .value = .{ .received = background } },
    };
    for ([_]bool{ false, true }) |held| {
        var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 4, .held = held, .content_texts = &.{ FakeHost.text, newest_text, FakeHost.text, FakeHost.text } };
        var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 4 } } };
        try host.read(&job);
        try std.testing.expectEqualDeep(protocol.Queued{
            .count = 2,
            .oldest_position = 1,
            .newest_admission = 2,
            .newest_position = 2,
            .newest_content = newest.content,
        }, job.result.queued);
        try std.testing.expectEqual(@as(u64, 2), job.result.queued_line.?.admission);
        try std.testing.expectEqualStrings("update the docs", job.result.queued_line.?.line.slice());
        try std.testing.expectEqual(@as(usize, 3), job.result.row_count);
        try std.testing.expect(std.mem.indexOf(u8, host.shown, "Received message") != null);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, host.shown, "Background Action"));
    }
}

test "session_reads queued summary shows the newest queued Message a database team deleted as content unavailable" {
    var gone = FakeHost.message(2).admission;
    gone.content = .unavailable;
    const tail = [_]FakeHost.Tail{ .{ .value = FakeHost.message(1) }, .{ .value = .{ .admission = gone } } };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 2, .held = true, .content_texts = &.{ FakeHost.text, "" } };
    var job: Job = .{ .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = 2 } } };
    try host.read(&job);
    try std.testing.expectEqualDeep(protocol.Queued{ .count = 2, .oldest_position = 1, .newest_admission = 2, .newest_position = 2, .newest_content = .unavailable }, job.result.queued);
    try std.testing.expectEqual(@as(u64, 2), job.result.queued_line.?.admission);
    try std.testing.expectEqualStrings(View.unavailable_words, job.result.queued_line.?.line.slice());
}

test "session_reads advances through pages containing only hidden background Actions" {
    var background = FakeHost.message(1).admission;
    background.origin = .{ .action = 19 };
    var tail: [21]FakeHost.Tail = undefined;
    for (tail[0..20]) |*row| row.* = .{ .value = .{ .received = background } };
    tail[20] = .{ .value = FakeHost.message(21) };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = 21, .held = true };
    var job: Job = .{ .request = .{ .line_read = .{ .revision = 1, .end = 21 } } };
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 0), job.result.row_count);
    try std.testing.expectEqual(@as(u64, 16), job.result.cursor.position);
    try std.testing.expect(!job.result.at_end);
    job.request.cursor = job.result.cursor;
    job.result = .{};
    try host.read(&job);
    try std.testing.expectEqual(@as(u64, 21), job.result.cursor.position);
    try std.testing.expect(job.result.at_end);
    try std.testing.expectEqual(@as(usize, 1), job.result.row_count);
    try std.testing.expectEqual(@as(u64, 21), job.result.rows[0].key.position);
    try std.testing.expect(job.result.rows[0].provisional);
}

pub fn writeExport(sink: anytype, store: []const u8, session: []const u8, position: u64, ordinal: u64) !void {
    var buffer: [64]u8 = undefined;
    try sink.feed("Raw export: rui session read-content --store-hex ");
    try writeHex(sink, store);
    try sink.feed(" --session ");
    try sink.feed(session);
    try sink.feed(try std.fmt.bufPrint(&buffer, " --position {d} --ordinal {d}", .{ position, ordinal }));
}

fn writeHex(sink: anytype, bytes: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var used: usize = 0;
    for (bytes) |byte| {
        const encoded = std.fmt.bytesToHex([1]u8{byte}, .lower);
        @memcpy(buffer[used..][0..2], &encoded);
        used += 2;
        if (used == buffer.len) {
            try sink.feed(&buffer);
            used = 0;
        }
    }
    if (used != 0) try sink.feed(buffer[0..used]);
}

test "historical export preserves hex Store escaping and canonical Session IDs" {
    const Sink = struct {
        bytes: [2048]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    var sink: Sink = .{};
    try writeExport(&sink, "/tmp/a'$(false)\x1b[2J\né\u{202e}", "09azvw", 2, 0);
    try std.testing.expectEqualStrings("Raw export: rui session read-content --store-hex 2f746d702f6127242866616c7365291b5b324a0ac3a9e280ae --session 09azvw --position 2 --ordinal 0", sink.bytes[0..sink.length]);
    sink = .{};
    const long: [200]u8 = @splat('a');
    try writeExport(&sink, &long, "09azvw", 7, 2);
    const hex: [400]u8 = @bitCast(@as([200][2]u8, @splat("61".*)));
    try std.testing.expectEqualStrings("Raw export: rui session read-content --store-hex " ++ hex ++ " --session 09azvw --position 7 --ordinal 2", sink.bytes[0..sink.length]);
}

test "an open tool row shows its input and its output as parts, each whole when short and opening in place when long" {
    const input = "{\"cmd\":\"seq 1 9\"}";
    const output = "1\n2\n3\n4\n5\n6\n7\n8\n9\n";
    const Shown = struct {
        var storage: [4096]u8 = undefined;

        /// The row's text as cells show it: escape sequences and links left out.
        fn plain(bytes: []const u8) []const u8 {
            var length: usize = 0;
            var at: usize = 0;
            while (at < bytes.len) {
                if (bytes[at] != 0x1b or at + 1 == bytes.len) {
                    storage[length] = bytes[at];
                    length += 1;
                    at += 1;
                } else if (bytes[at + 1] == ']') {
                    at = (std.mem.indexOfPos(u8, bytes, at, "\x1b\\") orelse bytes.len - 2) + 2;
                } else {
                    at += 2;
                    while (at < bytes.len and (bytes[at] < 0x40 or bytes[at] > 0x7e)) at += 1;
                    at += 1;
                }
            }
            return storage[0..length];
        }

        fn reference(bytes: []const u8) content_value.Reference {
            var hash = protocol.contentHasher();
            hash.update(bytes);
            return .{ .length = bytes.len, .digest = hash.finalResult() };
        }
    };
    const line = try protocol.ToolLine.plain("Print nine lines");
    const tail = [_]FakeHost.Tail{
        .{ .value = .{ .assistant = .{ .content = .{ .value = .{ .text = Shown.reference(input) } }, .final = false } } },
        .{ .value = .{ .tool_result = .{ .content = .{ .value = .{ .text = Shown.reference(output) } }, .presentation = .{ .line = line, .code = .succeeded, .sign = .finished, .publication_position = 2 }, .call = 1, .input = .{ .value = .{ .text = Shown.reference(input) } } } } },
    };
    const cases = [_]struct { open: bool, parts: tool_fold.Parts, shows: []const []const u8, hides: []const []const u8 }{
        .{ .open = false, .parts = .{}, .shows = &.{"✓ Print nine lines\n"}, .hides = &.{ "Input", "Output" } },
        .{ .open = true, .parts = .{}, .shows = &.{ "✓ Print nine lines\n", "  Input\n  cmd: seq 1 9\n", "▸ Output\n  1\n  2\n┄ 7 more lines\n" }, .hides = &.{ "  3\n", "show less" } },
        .{ .open = true, .parts = .{ .output = true }, .shows = &.{ "▾ Output\n  1\n", "  9\n┄ show less\n" }, .hides = &.{"more lines"} },
        // A short part shows whole whether or not it was opened.
        .{ .open = true, .parts = .{ .input = true }, .shows = &.{ "  Input\n  cmd: seq 1 9\n", "▸ Output\n" }, .hides = &.{"show less"} },
    };
    for (cases) |case| {
        var host: FakeHost = .{ .history = 0, .tail = &tail, .end = tail.len, .content_texts = &.{ input, output } };
        var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = tail.len } } };
        var tools: feed_window.Tools = .{};
        try tools.setOpen(.{ .position = 2, .ordinal = 1 }, case.open);
        try tools.setParts(.{ .position = 2, .ordinal = 1 }, case.parts);
        job.request.opened = tools.openRows();
        job.request.parts = tools.openParts();
        try host.read(&job);
        try std.testing.expectEqual(@as(usize, 2), job.result.row_count);
        const row = job.result.rows[1];
        const shown = Shown.plain(host.shown[@intCast(row.offset)..][0..@intCast(row.length)]);
        errdefer std.debug.print("open={} parts={} shown=\n{s}\n", .{ case.open, case.parts, shown });
        for (case.shows) |words| try std.testing.expect(std.mem.indexOf(u8, shown, words) != null);
        for (case.hides) |words| try std.testing.expect(std.mem.indexOf(u8, shown, words) == null);
        // The output's mark opens or closes that part of this row in place.
        if (case.open) try std.testing.expectEqualDeep(View.Collapsed{ .position = 2, .ordinal = 1, .content = .{ .text = Shown.reference(output) }, .row = false, .part = .output }, row.collapsed_targets[0]);
    }
}

test "an open tool part cut at the row limit ends in a mark that opens it on its own page" {
    const input = "{\"cmd\":\"seq\"}";
    const output = try std.testing.allocator.alloc(u8, feed_window.row_capacity + 4096);
    defer std.testing.allocator.free(output);
    for (output, 0..) |*byte, at| byte.* = if (at % 64 == 63) '\n' else 'x';
    const Ref = struct {
        fn of(bytes: []const u8) content_value.Reference {
            var hash = protocol.contentHasher();
            hash.update(bytes);
            return .{ .length = bytes.len, .digest = hash.finalResult() };
        }
    };
    const line = try protocol.ToolLine.plain("Print many lines");
    const tail = [_]FakeHost.Tail{
        .{ .value = .{ .assistant = .{ .content = .{ .value = .{ .text = Ref.of(input) } }, .final = false } } },
        .{ .value = .{ .tool_result = .{ .content = .{ .value = .{ .text = Ref.of(output) } }, .presentation = .{ .line = line, .code = .succeeded, .sign = .finished, .publication_position = 2 }, .call = 1, .input = .{ .value = .{ .text = Ref.of(input) } } } } },
    };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = tail.len, .content_texts = &.{ input, output } };
    var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = tail.len } } };
    var tools: feed_window.Tools = .{};
    try tools.setOpen(.{ .position = 2, .ordinal = 1 }, true);
    try tools.setParts(.{ .position = 2, .ordinal = 1 }, .{ .output = true });
    job.request.opened = tools.openRows();
    job.request.parts = tools.openParts();
    try host.read(&job);
    const row = job.result.rows[1];
    try std.testing.expect(row.length <= feed_window.row_capacity);
    try std.testing.expectEqualDeep(View.Collapsed{ .position = 2, .ordinal = 1, .content = .{ .text = Ref.of(output) }, .row = false }, row.collapsed_targets[row.collapsed_count - 1]);
}

test "peer activity joins settled work through the feed scan" {
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    try peer.label.set("Reviewer");
    const sent = try protocol.ToolLine.fromParts("Messaged ", peer, "");
    const search = try protocol.ToolLine.plain("Search");
    const tail = [_]FakeHost.Tail{
        .{ .value = .{ .tool_result = .{ .content = .{ .value = FakeHost.textValue() }, .presentation = .{ .line = sent, .code = .succeeded, .sign = .sent, .publication_position = 1 }, .call = 1, .input = .unavailable } } },
        .{ .value = .{ .received = FakeHost.received(2, peer) } },
        .{ .value = .{ .hosted_call = .{ .presentation = .{ .line = search, .code = .failed, .sign = .failed, .publication_position = 3 }, .action = .{ .kind = .search } } } },
    };
    var host: FakeHost = .{ .history = 0, .tail = &tail, .end = tail.len, .refuse_content = true };
    var job: Job = .{ .env = .{ .session = "k7m2qx" }, .request = .{ .opening = true, .line_read = .{ .revision = 1, .end = tail.len } } };
    try host.read(&job);
    try std.testing.expectEqual(@as(usize, 0), host.contents);
    try std.testing.expectEqual(@as(usize, 3), job.result.row_count);
    var docs: [3]Viewport.Sized(1024, true) = .{ .{}, .{}, .{} };
    var entries: [3]feed_window.Entry = undefined;
    for (job.result.rows[0..3], &docs, &entries) |row, *doc, *entry| {
        try doc.append(host.shown[@intCast(row.offset)..][0..@intCast(row.length)]);
        try doc.prepare();
        entry.* = .{ .key = row.key, .text = feed_window.Text.fromDocument(doc), .tight = row.tight, .joins_group = row.joins_group, .at = row.at };
    }
    try std.testing.expect(std.mem.indexOf(u8, host.shown, TerminalText.session_link ++ "9f8e7d") != null);
    var window: feed_window.Window = .{};
    try window.append(entries[1..]);
    try window.prepend(entries[0..1]);
    const layout: Viewport.Layout = .{ .width = 80, .method = .unicode };
    const closed = window.heights(layout);
    try std.testing.expectEqual(@as(u32, 1), closed[0].lines[0]);
    try std.testing.expectEqual(@as(usize, 0), closed[1].lines.len);
    try std.testing.expectEqual(@as(usize, 0), closed[2].lines.len);
    try window.toggleGroup(entries[0].key);
    const opened = window.heights(layout);
    try std.testing.expectEqual(@as(u32, 2), opened[0].lines[0]);
    try std.testing.expectEqual(@as(u32, 1), opened[1].lines[0]);
    try std.testing.expectEqual(@as(u32, 1), opened[2].lines[0]);
    try std.testing.expect(std.mem.indexOf(u8, window.text(entries[0].key).bytes, "Messaged") != null);
    try std.testing.expect(std.mem.indexOf(u8, window.text(entries[1].key).bytes, "Received message") != null);
    try std.testing.expect(std.mem.indexOf(u8, window.text(entries[2].key).bytes, "Search") != null);
}

test "session_reads takes the running tools' rows from the Current report, in background order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "current", .{ .read = true });
    defer file.close(io);
    const text = "{\"type\":\"text\",\"bytes\":\"7\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"}";
    const presentation = "{\"line\":{\"before\":\"Watch the release\",\"peer\":null,\"after\":null},\"code\":\"background\",\"sign\":\"finished\",\"publication_position\":null}";
    const fetch = "{\"line\":{\"before\":\"Read the docs page\",\"peer\":null,\"after\":null},\"code\":\"background\",\"sign\":\"finished\",\"publication_position\":null}";
    const report = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_report\",\"delta\":\"full\",\"since\":null,\"profile\":\"current\",\"archive_state\":\"active\",\"session\":{\"reference\":\"k7m2qx\",\"parent\":null,\"workspace\":\"/w\",\"connection\":\"codex\",\"model\":\"m\",\"revision\":\"1\",\"tools\":[],\"loaded_tools\":[],\"app_tools\":[],\"permission_mode\":\"ask\",\"instructions\":" ++ text ++ ",\"output_schema\":null,\"reasoning_effort\":null,\"reasoning_effort_override\":null,\"compaction_trigger\":null,\"output_reservation\":\"0\",\"compaction_trigger_override\":null,\"output_reservation_override\":null,\"label\":null,\"created_at\":\"1\"},\"pending_messages\":\"0\",\"work\":{\"state\":{\"kind\":\"idle\",\"since\":\"1\"},\"turn\":null,\"operation\":null,\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null,\"retry_offer\":null},\"latest_outcome\":null},\"peers\":{\"from_person_at\":null},\"selected_message\":null,\"recent_messages\":[],\"actions\":{\"count\":\"0\",\"unresolved\":[],\"resolved\":[]},\"rejected_calls\":{\"count\":\"0\",\"items\":[]},\"actionable_permissions\":[],\"background_actions\":[" ++
        "{\"action\":\"2001\",\"tool\":\"bash\",\"presentation\":" ++ presentation ++ ",\"attempted_at\":null,\"background_at\":\"1792925300\",\"values\":\"1\",\"latest_value\":{\"ordinal\":\"1\",\"published_at\":\"1792925450\",\"text\":" ++ text ++ ",\"line\":\"3 of 10 built\"}}," ++
        "{\"action\":\"2002\",\"tool\":\"fetch_page\",\"server\":\"docs\",\"presentation\":" ++ fetch ++ ",\"attempted_at\":null,\"background_at\":\"1792925310\",\"values\":\"0\",\"latest_value\":null}" ++
        "],\"execution\":{\"status\":\"partial\",\"dispatch_fenced\":false,\"custody_occupied\":\"0\",\"scratch_used_bytes\":\"0\",\"unavailable\":[\"structured_output\"]}}";
    try file.writePositionalAll(io, report, 0);
    const reply = try protocol_reply.CurrentReply.decode(io, file, "k7m2qx", .{ .report = .{ .bytes = report.len } });
    const rows = try readTools(io, &reply.current, file);
    try std.testing.expectEqualSlices(u64, &.{ 2001, 2002 }, rows.listed());
    const shown = rows.shown();
    try std.testing.expectEqualStrings("Watch the release", shown[0].words.slice());
    try std.testing.expectEqualStrings("3 of 10 built", shown[0].line.slice());
    try std.testing.expectEqual(@as(u64, 1792925300), shown[0].since);
    // A tool with no value yet shows no line.
    try std.testing.expectEqualStrings("Read the docs page", shown[1].words.slice());
    try std.testing.expectEqualStrings("", shown[1].line.slice());
}

test "a repair page names the original's key, then its held failure or what its state lets the person do, then its last error" {
    const key: [36]u8 = @splat('K');
    const incomplete = "Publication/admission may be incomplete; Ctrl-R retries this exact original.";
    const rejected = "Submission rejected; /discard releases only this original, retaining the next draft.";
    const Case = struct { state: Submission.State, failure: ?[]const u8 = null, last_error: ?anyerror = null, expected: []const u8 };
    const cases = [_]Case{
        .{ .state = .not_started, .expected = "Original reserved request: " ++ key ++ "\n" ++ incomplete ++ "\n" },
        .{ .state = .unconfirmed, .expected = "Original reserved request: " ++ key ++ "\n" ++ incomplete ++ "\n" },
        .{ .state = .rejected, .expected = "Original reserved request: " ++ key ++ "\n" ++ rejected ++ "\n" },
        .{ .state = .rejected, .failure = "Changed refusal.", .expected = "Original reserved request: " ++ key ++ "\nChanged refusal.\n" },
        .{ .state = .not_started, .failure = "Shorten these variables.", .last_error = error.RequestBindingMismatch, .expected = "Original reserved request: " ++ key ++ "\nShorten these variables.\nLast submission error: RequestBindingMismatch\n" },
    };
    for (cases) |case| {
        var buffer: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try writeSubmission(.{ .kind = .message, .state = case.state, .key = key, .last_error = case.last_error }, case.failure, &out);
        try std.testing.expectEqualStrings(case.expected, out.buffered());
    }
    var buffer: [8]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try writeSubmission(null, "ignored", &out);
    try std.testing.expectEqualStrings("", out.buffered());
}

test "session_reads a row that can go to pieces keeps every summary: past its marks or its room, it goes to pieces" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "row", .{ .read = true });
    defer file.close(io);
    const pieces_file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer pieces_file.close(io);
    var task: Task = .{ .io = io };
    const large = try std.testing.allocator.alloc(u8, feed_window.row_capacity);
    defer std.testing.allocator.free(large);
    const summary = View.Mark.summary ++ "┄ prior" ++ View.Mark.reset ++ "\n";
    // Past the row's marks (20 summaries), or past its room (a summary that no longer fits).
    for ([_]usize{ 20, 1 }) |summaries| {
        const cache = try std.testing.allocator.create(Env.Pieces);
        defer std.testing.allocator.destroy(cache);
        cache.* = .{};
        const drawn: Env.Drawn = .{ .key = .{ .position = 1 }, .fold = .closed, .colour = true, .width_method = .wcwidth, .tiles = false };
        var row: RenderedRow = .{ .key = .{ .position = 1 }, .offset = 0, .length = 0, .tight = false, .provisional = false };
        var capture: RowCapture = .{ .task = &task, .file = file, .start = 0, .row = &row, .pieces = .{ .room = .{ .file = pieces_file, .cache = cache }, .drawn = drawn } };
        try capture.feed("head\n");
        @memset(large, 'x');
        if (summaries == 1) try capture.feed(large[0 .. feed_window.row_capacity - RowCapture.notice_capacity - 5]);
        for (0..summaries) |index| try capture.collapsedSummary(.{ .position = index + 1, .ordinal = 0, .row = false, .content = FakeHost.textValue() }, summary);
        for (0..3) |_| {
            try capture.feed(large[0 .. 16 * 1024 - 1]);
            try capture.feed("\n");
        }
        try capture.finish();
        try std.testing.expect(row.pieces > 1);
        try std.testing.expectEqual(summaries, cache.mark_count);
        for (cache.marks[0..cache.mark_count], 1..) |held, position| try std.testing.expectEqual(@as(u64, position), held.target.position);
        var shown: [feed_window.row_capacity]u8 = undefined;
        for (0..row.pieces) |piece| {
            const part = cache.span(@intCast(piece));
            const text = shown[0..try pieces_file.readPositionalAll(io, shown[0..@intCast(part.length)], part.start)];
            try std.testing.expect(std.mem.indexOf(u8, text, "more summar") == null);
            try std.testing.expect(std.mem.indexOf(u8, text, "omitted") == null);
        }
    }
}
