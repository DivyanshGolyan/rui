const std = @import("std");
const glyph_set = @import("widgets/glyphs.zig");
const text_cut = @import("text_cut.zig");
const duration_text = @import("duration_text.zig");
const configure_outcome = @import("configure_outcome.zig");
const session_archive = @import("session_archive.zig");
const session_class = @import("session_class.zig");
const Bounded = @import("bounded.zig").Bounded;
const session_line = @import("session_line.zig");
const attention = @import("attention.zig");
const change_ring = @import("change_ring.zig");
const host_link = @import("host_link.zig");
const failure_class = @import("failure_class.zig");
const state_marks = @import("marks.zig");
const say_text = @import("testing/say_text.zig");
const lit = @import("widgets/lit.zig");
const model_capability = @import("model_capability.zig");
const model_picker = @import("model_picker.zig");
const model_list = @import("model_list.zig");
const model_picker_view = @import("model_picker_view.zig");
const overview_style = @import("overview_style.zig");
const provider_name = @import("provider_name.zig");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const preference_document = @import("preference_document.zig");
const provider_route = @import("provider_route.zig");
const session_list = @import("session_list.zig");
const session_work = @import("session_work.zig");
const session_upgrade = @import("session_upgrade.zig");
const upgrade_status = @import("upgrade_status.zig");
const submission = @import("submission_state.zig");
const TerminalText = @import("TerminalText.zig");
const work_line = @import("work_line.zig");
const utf8_validation = @import("utf8_validation.zig");
const content_value = @import("content_value.zig");
const unicode = @import("terminal_unicode");
const gwidth = @import("terminal_width");
const Caps = @import("terminal.zig").Caps;

const Allocator = std.mem.Allocator;
pub const Kind = session_work.Kind;
pub const WorkState = session_work.WorkState;
pub const Token = change_ring.Token;
pub const ArchiveState = session_archive.State;
pub const ArchiveFilter = session_archive.Filter;

pub const Reference = change_ring.Id;

pub const max_label_bytes = @import("tool_presentation.zig").max_label_bytes;

pub const max_page_rows = 8;

pub const new_icon = "✚";
pub const max_first_line_reads = 8;

pub const max_line_bytes = session_line.max_line_bytes;

pub const max_line_read_bytes = max_line_bytes + 1;

pub const max_requests = 8;

pub const list_interval_ms = 1000;

pub const spin_interval_ms = 120;

pub const mark_column = 1;
pub const text_column = 3;

pub const max_handle_bytes = 36;
pub const max_configure_intent_bytes = 1024;
const configure_departure_prefix = "rui: Configure for {s} in Store ";
const configure_departure_suffix = " is not confirmed: {s}. Original: ~/.config/rui/requests/{s}.json. Recovery with rui request recover {s} may apply this older setting.\n";
pub const max_departure_entry_bytes = @max(512, configure_departure_prefix.len + configure_departure_suffix.len + @sizeOf(Reference) + TerminalText.max_bytes_per_byte * @import("store_path.zig").max_bytes + max_configure_intent_bytes + 2 * @max(max_handle_bytes, session_work.max_code_bytes));
const remember_chat_departure = "rui: Chat settings confirmed; could not {s}.\n";
const unsent_departure = "rui: {d} selected {s} requests did not run.\n";
pub const max_departure_bytes = unsent_departure.len + 20 + @tagName(Multi.Operation.archive).len + @as(usize, max_requests) * max_departure_entry_bytes + remember_chat_departure.len + @max(RememberChatFailure.read.text().len, RememberChatFailure.publish.text().len);

pub const Selection = union(enum) { none, new_session, sessions, archived, session: Reference, settings };
pub const Mark = state_marks.Mark;
pub const Colour = overview_style.Colour;
pub const Background = overview_style.Background;

pub const Rule = struct {
    colour: Colour,
    word: ?[]const u8 = null,

    says: bool = false,

    spins: bool = false,

    held: ?[]const u8 = null,

    cause: bool = false,
};

pub const rules = std.enums.EnumArray(Kind, Rule).init(.{
    .idle = .{ .colour = .normal, .word = "idle" },
    .pending = .{ .colour = .quiet },
    .working = .{ .colour = .ink, .spins = true, .held = "working" },
    .retrying = .{ .colour = .ink, .says = true, .held = "retrying" },
    .tool = .{ .colour = .ink, .says = true, .spins = true, .held = "working" },
    .approval = .{ .colour = .attention },
    .stopping = .{ .colour = .ink, .says = true, .held = "stopping" },
    .finished = .{ .colour = .mark, .word = "finished" },
    .failed = .{ .colour = .failure, .word = "failed", .cause = true },
    .stopped = .{ .colour = .normal, .word = "stopped" },
});

comptime {
    for (std.enums.values(Kind)) |kind| {
        const rule = rules.get(kind);
        if ((kind.sign() == .active) != (rule.held != null)) @compileError("an active row's rule must name its held word, and only active rules may");
    }
}

pub const marks = state_marks.marks;

pub const spinner = state_marks.spinner;

pub const Action = enum {
    previous,
    next,
    toggle_row,
    restore,
    bulk_archive,
    bulk_pin,
    bulk_stop,
    select_previous,
    select_next,
    previous_session,
    next_session,
    first,
    last,
    clear,
    exit,
    stop,
    open_session,
    collapse_tree,
    expand_tree,
    next_question,
    search,
    new_session,
};

pub const Input = union(enum) { action: Action, enter, left, ignored };

pub const InputDelivery = struct {
    key: Input,
    under: bool = false,
    pasted: bool = false,
    list_origin: bool = true,
    at_ms: ?u64 = null,
};

pub const Delta = enum {
    not_modified,
    changed,
    full,

    pub fn of(delta: anytype) Delta {
        return switch (delta) {
            .not_modified => .not_modified,
            .changed => .changed,
            .full => .full,
            .window => unreachable,
        };
    }
};

pub const First = struct {
    position: u64,
    admission: u64,

    sender: ?Reference,
    content: ?content_value.Value,
    line: ?[]const u8 = null,
};

pub const Listed = struct {
    reference: Reference,
    creator: ?Reference = null,
    read_version: Token = .{ .instance = @splat(0), .generation = 0 },
    operation: ?u64 = null,
    archive_state: ArchiveState = .active,
    archive_seq: ?u64 = null,
    pin_order: ?@import("session_pin.zig").PinOrder = null,
    created_at: u64 = 0,
    state_change_at: u64,
    subtree_state_change_at: u64,
    descendant_count: u64,
    descendant_needs_you_count: u64,
    provider: Provider,
    model: []const u8 = "",
    label: ?[]const u8 = null,
    state: WorkState,

    turn: ?u64 = null,

    first_action: ?u64 = null,
    actions: session_work.Actions = .{},
    first: ?First = null,

    from_person_at: ?u64 = null,
    unreadable: bool = false,

    pub fn dupe(self: Listed, arena: Allocator) error{OutOfMemory}!Listed {
        var copy = self;
        copy.model = try arena.dupe(u8, self.model);
        if (self.label) |label| copy.label = try arena.dupe(u8, label);
        return copy;
    }

    pub fn of(row: anytype) Listed {
        return .{
            .reference = referenceOf(row.reference.slice()),
            .creator = if (row.creator) |*creator| referenceOf(creator.slice()) else null,
            .read_version = row.read_version,
            .operation = row.work.operation,
            .archive_state = row.archive_state,
            .archive_seq = row.archive_seq,
            .pin_order = row.pin_order,
            .created_at = row.created_at,
            .state_change_at = row.state_change_at,
            .subtree_state_change_at = row.subtree_state_change_at,
            .descendant_count = row.descendant_count,
            .descendant_needs_you_count = row.descendant_needs_you_count,
            .provider = row.provider,
            .model = row.model.slice(),
            .label = if (row.label) |*text| text.slice() else null,
            .state = row.work.state,
            .turn = row.work.turn,
            .first_action = row.work.first_action,
            .actions = row.work.actions,
            .first = if (row.first_message) |*message| .{
                .position = message.position,
                .admission = message.admission,
                .sender = if (message.sender) |*sender| referenceOf(sender.session.slice()) else null,
                .content = readable(message.content),
            } else null,
            .from_person_at = row.peers.from_person_at,
        };
    }

    fn readable(content: content_value.Available) ?content_value.Value {
        return switch (content) {
            .value => |value| value,
            .unavailable => null,
        };
    }

    fn referenceOf(bytes: []const u8) Reference {
        std.debug.assert(bytes.len == change_ring.id_bytes);
        return bytes[0..change_ring.id_bytes].*;
    }

    pub fn archived(row: anytype) Listed {
        return .{
            .reference = referenceOf(row.reference.slice()),
            .archive_state = .archived,
            .archive_seq = row.archive_seq,
            .label = if (row.label) |*text| text.slice() else null,
            .provider = pn(.codex),
            .state = .{ .stopped = .{ .since = row.stopped_at, .cause = .stop } },
            .state_change_at = 0,
            .subtree_state_change_at = 0,
            .descendant_count = 0,
            .descendant_needs_you_count = 0,
            .first = if (row.first) |*first| .{
                .position = first.position,
                .admission = first.admission,
                .sender = if (first.sender) |*sender| referenceOf(sender.session.slice()) else null,
                .content = readable(first.content),
                .line = if (row.first_prefix) |*prefix| prefix.slice() else null,
            } else null,
            .unreadable = row.unreadable,
        };
    }
};

pub const ArchivedPage = struct {
    since: Token,
    rows: []const Listed,
    first: ?u64,
    last: ?u64,
    more_above: bool,
    more_below: bool,

    pub fn of(page: anytype, buffer: []Listed) ArchivedPage {
        for (page.rows[0..page.count], buffer[0..page.count]) |*row, *listed| listed.* = Listed.archived(row);
        return .{ .since = page.since, .rows = buffer[0..page.count], .first = page.first, .last = page.last, .more_above = page.more_above, .more_below = page.more_below };
    }
};

pub const Answer = struct { delta: Delta, since: Token };

pub const Page = struct {
    rows: []const Listed,

    restarts: bool = false,

    answer: ?Answer,

    pub fn of(traversal: anytype, page: anytype, buffer: *[max_page_rows]Listed, since_walk: bool) Page {
        for (page.rows[0..page.count], buffer[0..page.count]) |*row, *listed| listed.* = .of(row);
        const restarts = traversal.restarts(page);
        const more = traversal.advance(page) and !(since_walk and page.delta == .full);
        return .{
            .rows = buffer[0..page.count],
            .restarts = restarts,
            .answer = if (more) null else .{ .delta = .of(traversal.delta), .since = traversal.since.? },
        };
    }
};

pub const ListReply = union(enum) { page: Page, failed };

pub const FirstLine = struct {
    reference: Reference,
    admission: u64,

    line: ?[]const u8,

    unanswered: bool = false,
};

pub const mib = 1024 * 1024;

pub const Memory = @import("process_memory.zig").Memory;

pub const Host = struct {
    instance: [16]u8 = @splat(0),
    started_at: u64,
    slots: u64,
    slots_in_use: u64,
    served: connection_names.NameSet = .{},
    limited: connection_names.NameSet = .{},
};

pub const MutationOutcome = union(enum) {
    completed,
    accepted: []const u8,
    failed: []const u8,
    not_sent: []const u8,
    unconfirmed: []const u8,
};

pub const PinRequest = struct { reference: Reference, pinned: bool };

pub const ArchiveRequest = struct {
    reference: Reference,
    archived: bool = true,
};

pub const ArchiveResult = struct { request: ArchiveRequest, outcome: MutationOutcome };

pub const ActionStop = struct { reference: Reference, action: u64 };

pub const RequestOrigin = struct {
    serial: u64,
    instance: ?[16]u8,
    visit: u64,
};

fn Issued(comptime Payload: type) type {
    return struct { origin: RequestOrigin, target: Payload };
}

pub const Mutation = enum { stop, stop_action, pin, archive };

pub fn unanswered(mutation: Mutation) []const u8 {
    return switch (mutation) {
        .stop, .stop_action => "stop_request_failed",
        .pin => "pin_request_failed",
        .archive => "archive_request_failed",
    };
}

const ViewRows = struct { first: Reference, last: Reference };
const ActiveRows = struct { anchor: Reference, before: u16, after: u16 };
const Viewport = union(enum) { active: ActiveRows, archived: ViewRows };
pub const WheelSource = union(enum) { active, archived, search: u64 };
const PendingWheel = union(enum) { queued, applied: Wheel };
const Scroll = struct { rows: Viewport, edge: Edge };
const Wheel = union(enum) { chats: Scroll, search: @import("overview_search.zig").Viewport };
const Focus = struct { first: usize, end: usize };

pub const DefaultsWrite = struct {
    saved: bool,
    written: bool,
    departure: ?anyerror,

    pub fn of(outcome: anyerror!void, left: bool) DefaultsWrite {
        outcome catch |err| return .{ .saved = preference_document.failure(err).saved, .written = false, .departure = if (left) err else null };
        return .{ .saved = true, .written = true, .departure = null };
    }
};

pub const Scene = struct {
    ground: bool,
    chat_in_front: bool,
    keys_here: bool,
    settings_selected: bool,
    search_lit: bool,

    pub const Facts = struct {
        whole: bool,
        first_run_sign_in: bool,
        hides_overview: bool,
        chat_open: bool,
        list_focused: bool,
        on_settings_row: bool,
        settings_chosen: bool,
        search_shown: bool,
    };

    pub fn of(facts: Facts) Scene {
        const chat_in_front = chatInFront(facts.chat_open, facts.list_focused);
        return .{
            .ground = facts.first_run_sign_in or (facts.whole and facts.hides_overview),
            .chat_in_front = chat_in_front,
            .keys_here = !chat_in_front or facts.on_settings_row,
            .settings_selected = facts.on_settings_row or (facts.list_focused and facts.settings_chosen),
            .search_lit = facts.search_shown and !chat_in_front,
        };
    }

    pub fn chatInFront(chat_open: bool, list_focused: bool) bool {
        return chat_open and !list_focused;
    }
};

pub const UpgradeRequest = struct {
    switching: bool,
    busy: session_upgrade.Busy,
};

pub const Event = union(enum) {
    input: InputDelivery,
    list_entered,
    current_chat,
    list_presence: struct { at_ms: u64, pointer_over: bool },
    pointer: Pointer,
    viewport: Scroll,

    layout: Laid,
    launch_start: LaunchIntent,
    relaunched: struct { composer_open: bool },
    prospect: ProspectChange,
    launch_size: struct { size: Size, wide: bool },
    launch_poll,
    presentation_start: u64,
    presentation_presented,
    presentation_tick: struct { now_ms: u64, list_visible: ?bool, host_unavailable: bool },

    tick: u64,
    list: ListReply,
    archived: ArchivedAnswer,
    first_line: FirstLine,
    mutation: struct { origin: RequestOrigin, outcome: MutationOutcome },

    leave,

    open: Reference,
    follow: Reference,

    host: ?Host,
    host_seen: HostSeen,
    link: host_link.Event,

    memory: Memory,

    upgrade: upgrade_status.Run,
    release: upgrade_status.Release,
    conversed: Conversed,

    models: ModelsRead,
    model_resolved: model_picker.Selection,
    model_refresh: struct { work: Refresh.Work, at_ns: i128, reply: ?ModelRefreshAnswer },

    defaults_saved: ?Default,
    defaults_written: bool,
    remember_chat_failed: RememberChatFailure,
    startup_model_picked: Default,
    composer_admitted: Reference,
    signed_in: SignedIn,

    start_upgrade: UpgradeRequest,
    activate_search: struct { layer: @import("app_input.zig").State, presented: bool, switching: bool },

    observed: Observed,
    conversation: ?Reference,

    clicked: struct { target: Click, upgrade: ?UpgradeRequest = null },

    unconfirmed: Unconfirmed,
};

pub const HostSeen = struct {
    ticket: host_link.Ticket,
    seen: @import("host_restart.zig").Seen,
    instance: ?[16]u8,
    start_available: bool,
};

pub const Click = union(enum) {
    mark: struct { reference: Reference, range: ?*const MarkOrder = null },
    bulk: Multi.Operation,
    restore: Reference,
    open: Reference,
    fold: Fold,
    pin: PinRequest,
    new_session,
    search,
    search_result: @import("overview_search.zig").Choice,
    sessions,
    archived,
    settings,
    update: upgrade_status.Target,
    next_question,

    pub fn takesListFocus(self: Click) bool {
        return switch (self) {
            .mark, .bulk, .restore, .sessions, .archived, .search_result => true,
            .open, .fold, .pin, .new_session, .search, .settings, .update, .next_question => false,
        };
    }
};

const Fold = struct { reference: Reference, folded: bool };

pub const Unconfirmed = struct { reference: Reference, recovery: submission.Recovery };

pub const Pointer = struct {
    over: ?Click,
    phase: enum { held, released },
    opening: enum { select, defer_selection, retarget } = .select,
};

pub const Carry = struct {
    pressed: ?Press = null,
    motion: enum { still, crossed, dragging } = .still,
    over: ?Click = null,
    source: ?ArchiveState = null,

    const Press = union(enum) { open: Reference, fold: Fold };

    pub fn dragging(self: Carry) bool {
        return self.motion == .dragging;
    }
};

fn dropTarget(state: *const State) ?Click {
    const carry = state.carry;
    if (!carry.dragging()) return null;
    const ref = carry.pressed.?.open;
    const row = state.find(ref) orelse return null;
    const at = position(state, ref) orelse return null;
    if (!std.meta.eql(state.ordered_refs.items[at], ref) or carry.source != row.archive_state or state.searchPresentation() != null) return null;
    switch (row.archive_state) {
        .active => {
            if (state.multi.busy() or batchBlock(state, &state.multi.preview) != null) return null;
            return .archived;
        },
        .archived => return if (archiveBlock(state, ref, row.archive_state, false) == null) .sessions else null,
        .archiving => return null,
    }
}

pub const max_unconfirmed_line_bytes = 80;

pub fn unconfirmedLine(state: *const State, buffer: *[max_unconfirmed_line_bytes]u8) ?state_marks.Say {
    var configure = false;
    var at = state.request_count;
    while (at > 0) {
        at -= 1;
        const request = &state.requests[at];
        if (request.status != .unknown) continue;
        if (request.kind == .configure) configure = true;
        if (request.kind != .send) continue;
        return .attention(switch (request.sent) {
            .saved => |saved| std.fmt.bufPrint(buffer, "Not confirmed · rui request recover {s}", .{&saved.original.key}),
            else => std.fmt.bufPrint(buffer, "{s}: send not confirmed; details on exit", .{&request.session.?}),
        } catch unreachable);
    }
    return if (configure) .attention("Config unconfirmed · exit for Store and intent") else null;
}

pub const StatusBuffer = [@max(upgrade_status.max_line_bytes, max_unconfirmed_line_bytes)]u8;

pub const StatusLine = struct {
    say: state_marks.Say,
    colour: Colour,

    fn drawn(self: StatusLine, buffer: *[max_status_bytes]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}{s}", .{ self.say.sign(), self.say.words }) catch unreachable;
    }
};

const max_status_bytes = state_marks.attention_sign.len + @typeInfo(StatusBuffer).array.len;

pub fn statusLine(state: *const State, caps: Caps, buffer: *StatusBuffer) ?StatusLine {
    if (statusSaid(state, caps, buffer[0..upgrade_status.max_line_bytes])) |line| return line;
    const said = unconfirmedLine(state, buffer[0..max_unconfirmed_line_bytes]) orelse if (state.upgrade.relaunch_held) |held| state_marks.Say.attention(held.words()) else return null;
    return .{ .say = said, .colour = .attention };
}

pub const max_notice_rows = 4;

fn noticeRows(text: []const u8, width: u16, caps: Caps, rows: *[max_notice_rows][]const u8) []const []const u8 {
    const glyphs = if (caps.unicode) unicode_glyphs else ascii_glyphs;
    const room = width -| 2;
    const lines = @min(1 + std.mem.count(u8, text, "\n"), rows.len);
    var spare = rows.len - lines;
    var count: usize = 0;
    var texts = std.mem.splitScalar(u8, text, '\n');
    for (0..lines) |_| {
        var rest = texts.next().?;
        while (spare > 0) : (spare -= 1) {
            const cut = wrapAt(caps, glyphs, rest, room) orelse break;
            rows[count] = rest[0..cut];
            count += 1;
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
        rows[count] = rest;
        count += 1;
    }
    return rows[0..count];
}

fn wrapAt(caps: Caps, glyphs: Glyphs, line: []const u8, room: usize) ?usize {
    if (measured(caps, glyphs, line) <= room) return null;
    var cut: ?usize = null;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, at, ' ')) |space| : (at = space + 1) {
        if (measured(caps, glyphs, line[0..space]) > room) break;
        if (space != 0) cut = space;
    }
    if (cut) |space| return space;
    var pieces: Pieces = .{ .bytes = line, .caps = caps, .glyphs = glyphs };
    var end: usize = 0;
    var cells: usize = 0;
    while (pieces.next()) |piece| : (end = pieces.at) {
        cells += piece.cells;
        if (cells > room) break;
    }
    return if (end == 0) null else end;
}

pub fn noticeSegments(arena: Allocator, state: *const State, width: u16, caps: Caps) error{OutOfMemory}!?[]const Segment {
    var buffer: StatusBuffer = undefined;
    const line = statusLine(state, caps, &buffer) orelse return null;
    var drawn: [max_status_bytes]u8 = undefined;
    var rows: [max_notice_rows][]const u8 = undefined;
    var built: Spans = .of(arena, caps, width);
    const newline: []const Segment = &.{.{ .text = "\n", .style = .{} }};
    var parts: [2 * max_notice_rows][]const Segment = undefined;
    var count: usize = 0;
    for (noticeRows(line.drawn(&drawn), width, caps, &rows), 0..) |row, at| {
        if (at != 0) {
            parts[count] = newline;
            count += 1;
        }
        built.begin();
        _ = try built.put(1, row, width -| 2, .{ .colour = line.colour });
        parts[count] = try segmentsOf(arena, try built.finish(), width, .{});
        count += 1;
    }
    return try std.mem.concat(arena, Segment, parts[0..count]);
}

fn unknownConfigure(request: *const Request, reference: Reference) bool {
    return request.kind == .configure and request.status == .unknown and request.session != null and
        std.mem.eql(u8, &request.session.?, &reference) and request.text.len == 36;
}

fn originalOf(request: *const Request) configure_outcome.Original {
    return .{ .key = request.text.slice()[0..36].*, .store = request.configure_store };
}

pub fn unknownConfigureKeys(state: *const State, reference: Reference, out_keys: *[max_requests]configure_outcome.Original) usize {
    var count: usize = 0;
    for (state.requests[0..state.request_count]) |*request| {
        if (!unknownConfigure(request, reference)) continue;
        out_keys[count] = originalOf(request);
        count += 1;
    }
    return count;
}

pub fn requestStatus(state: *const State, kind: RequestKind, reference: Reference) ?RequestStatus {
    var at = state.request_count;
    while (at > 0) {
        at -= 1;
        const request = &state.requests[at];
        if (request.kind != kind) continue;
        if (request.session) |made_for| if (std.mem.eql(u8, &made_for, &reference)) return request.status;
    }
    return null;
}

pub const ModelRequest = union(enum) { list, retry: model_picker.Lookup };

pub fn requestModels(state: *State, request: ModelRequest) ?model_list.Read {
    var effects: Effects = .{};
    switch (request) {
        .list => state.askModels(&effects, .list),
        .retry => |drawn| state.models.selected.retry(drawn),
    }
    return if (effects.slice().len > 0) effects.slice()[0].list_models else null;
}

pub const ModelWork = union(enum) { list: model_list.Read, resolve: model_picker.Lookup, refresh: Refresh.Work };

pub const PendingMode = enum { all, lent };

pub fn Pending(comptime Local: type) type {
    return struct {
        pub const Job = union(enum) {
            host: ?host_link.Ticket,
            start_host: struct { restore: bool = false },
            dial: host_link.Dial,
            list,
            archived: ArchivedRead,
            lines: Reads,
            stop: Issued(Reference),
            stop_action: Issued(ActionStop),
            archive: Issued(ArchiveRequest),
            pin: Issued(PinRequest),
            models: ModelWork,
            defaults: Local.Defaults,
            mcp: Local.Mcp,
            saved_connections,
            connection_detail: Local.Detail,
            connection_check: struct { ticket: u64, request: Local.Check },
            connection_edit: Local.Edit,
            sign_out: Local.SignOut,
            restart,

            pub fn coalesce(queued: *Job, later: Job) void {
                switch (later) {
                    .host => |ticket| if (ticket) |value| {
                        queued.host = value;
                    },
                    .restart => {},
                    else => unreachable,
                }
            }
        };
        pub const Queue = @import("command_queue.zig").Queue(Job, 11 + max_requests, .{
            .host = .{ .class = .read, .coalesces = true },
            .start_host = .{ .launch_failure = .deliver, .class = .mutation },
            .dial = .{ .class = .read },
            .list = .{ .class = .read },
            .archived = .{ .class = .read },
            .lines = .{ .class = .read },
            .stop = .{ .class = .mutation, .urgent = true },
            .stop_action = .{ .class = .mutation, .urgent = true },
            .archive = .{ .class = .mutation },
            .pin = .{ .class = .mutation },
            .models = .{ .class = .read },
            .defaults = .{ .class = .mutation, .saves = true },
            .restart = .{ .class = .mutation, .saves = true, .coalesces = true },
            .mcp = .{ .launch_failure = .deliver, .class = .mutation, .saves = true },
            .saved_connections = .{ .launch_failure = .deliver, .class = .read },
            .connection_detail = .{ .launch_failure = .deliver, .class = .read },
            .connection_check = .{ .launch_failure = .deliver, .class = .read },
            .connection_edit = .{ .launch_failure = .deliver, .class = .mutation, .saves = true },
            .sign_out = .{ .launch_failure = .deliver, .class = .mutation, .saves = true },
        });

        pub const Intent = union(enum) { sign_in, defaults, saved_connections: bool, connection, sign_out, mcp, restart };

        pub fn admits(state: *const State, queue: *const Queue, running: ?Job, signing_in: bool, intent: Intent) bool {
            return switch (intent) {
                .sign_in => !signing_in and admitsDefaultsEdit(state) and queue.custody(running, .defaults) == null and queue.custody(running, .sign_out) == null,
                .defaults => admitsDefaultsEdit(state) and queue.custody(running, .defaults) == null and !queue.full(),
                .saved_connections => |supported| supported and !state.hasLeft() and !queue.full() and queue.custody(running, .saved_connections) == null,
                .connection => !state.hasLeft() and !queue.full(),
                .sign_out => !state.hasLeft() and !signing_in and queue.custody(running, .sign_out) == null,
                .mcp, .restart => !state.hasLeft(),
            };
        }

        pub const CheckCancellation = union(enum) { ignore, cancel, release: Job };

        pub fn cancelCheck(queue: *Queue, running: ?Job, ticket: u64) CheckCancellation {
            for (queue.queued(), 0..) |job, index| {
                if (job == .connection_check and job.connection_check.ticket == ticket) return .{ .release = queue.withdraw(index) };
            }
            if (running) |job| if (job == .connection_check and job.connection_check.ticket == ticket) return .cancel;
            return .ignore;
        }

        pub const Upgrade = enum { wait, cancel_search, dispatch, cancel_read, finish };

        pub fn quiesce(confirming: bool, searching: bool, running: ?Queue.Kind) Upgrade {
            if (confirming) return .wait;
            if (searching) return .cancel_search;
            const kind = running orelse return .dispatch;
            return if (Queue.rule(kind).class == .read) .cancel_read else .finish;
        }

        pub const Mode = PendingMode;
        pub const Observation = union(enum) {
            poll: struct { at_ns: i128, busy: bool },
            discarded,
            model_target: ?model_picker.Target,
        };
        pub const Dispatch = union(enum) { idle, launch: Job, discard: Effects, model_target };

        pub fn dispatch(state: *State, queue: *Queue, mode: Mode, observation: Observation, menu: *const model_picker.Menu) Dispatch {
            if (state.hasLeft()) return .idle;
            switch (observation) {
                .poll => |poll| {
                    const opportunity = state.modelRefreshOpportunity(poll.at_ns, poll.busy or !queue.empty());
                    if (poll.busy) return .idle;
                    if (opportunity) |work| return .{ .launch = .{ .models = .{ .refresh = work } } };
                },
                .discarded => {},
                .model_target => |target| {
                    const resolution = state.models.selected.request(models(state, menu), target) orelse return .idle;
                    return .{ .launch = .{ .models = .{ .resolve = resolution } } };
                },
            }
            var command = queue.next(if (mode == .lent) .lent else .all) orelse return if (state.upgrading()) .idle else .model_target;
            if (command == .host and command.host == null) command.host = host_link.refreshTicket(&state.link);
            if (command == .list) {
                var effects: Effects = .{};
                if (!state.admitListBatch(&effects)) return .{ .discard = effects };
            }
            return .{ .launch = command };
        }
    };
}

pub fn models(state: *const State, menu: *const model_picker.Menu) model_picker.Snapshot {
    return .{
        .menu = if (state.models.read == .read or state.models.menu.entries) menu else null,
        .selected = &state.models.selected,
        .revision = state.models.revision,
        .ready = state.models.ready(),
        .limited = if (state.host) |host| host.limited else .{},
    };
}

pub fn latestUnknownConfigure(state: *const State, reference: Reference) ?configure_outcome.Original {
    var at = state.request_count;
    while (at > 0) {
        at -= 1;
        if (unknownConfigure(&state.requests[at], reference)) return originalOf(&state.requests[at]);
    }
    return null;
}

pub fn canHoldSend(state: *const State) bool {
    return state.request_count < max_requests;
}

const Shown = struct {
    rows: []const Row,
    order: []const u32,
    archive: ArchiveFilter,
    selected_at: ?usize = null,
    selected_included: bool = false,
    selected_held: bool = false,
    viewport_top: ?usize = null,

    fn ref(self: Shown, at: usize) Reference {
        return self.rows[self.order[at]].reference;
    }
};

const Cursor = struct {
    pending_entry: ?Reference = null,
    selected: Selection = .new_session,

    const Step = enum { first, last, next, previous };

    const Transition = union(enum) {
        move: Step,
        tab_left,
        tab_right,
        row: Reference,
        new_session,
        view: ArchiveFilter,
        view_changed,
        adjacent: struct { next: bool, conversation_at: ?usize },
        listed: struct { opening: bool },
        conversation: ?usize,
        window_trimmed: Reference,
        entered: ?Reference,
    };

    fn apply(self: *Cursor, event: Transition, shown: Shown) void {
        const count = shown.order.len;
        switch (event) {
            .move => |direction| self.move(direction, shown),
            .tab_left => if (self.selected == .archived) {
                self.selected = .sessions;
            },
            .tab_right => if (self.selected == .sessions) {
                self.selected = .archived;
            },
            .row => |reference| self.selected = .{ .session = reference },
            .new_session, .view_changed => self.selected = .new_session,
            .view => |filter| self.selected = if (filter == .archived) .archived else .sessions,
            .adjacent => |walk| {
                if (count == 0) return;
                const anchor = walk.conversation_at orelse shown.selected_at;
                const target = if (anchor) |at|
                    (if (walk.next) @min(at + 1, count - 1) else at -| 1)
                else if (walk.next) 0 else count - 1;
                self.selected = .{ .session = shown.ref(target) };
            },
            .listed => |listing| switch (self.selected) {
                .session => if (shown.selected_at == null and !shown.selected_held) {
                    self.selected = .none;
                },
                .new_session => if (listing.opening and count != 0) {
                    self.selected = .{ .session = shown.ref(0) };
                },
                .none, .sessions, .archived, .settings => {},
            },
            .conversation => |was_at| {
                const at = was_at orelse return;
                if (!shown.selected_included and !shown.selected_held) self.selected = if (at < count) .{ .session = shown.ref(at) } else .new_session;
            },
            .window_trimmed => |reference| if (self.selected == .session and std.mem.eql(u8, &self.selected.session, &reference)) {
                self.selected = .none;
            },
            .entered => |current| {
                if (current) |ref| for (shown.order) |index| {
                    if (std.mem.eql(u8, &shown.rows[index].reference, &ref)) {
                        self.selected = .{ .session = ref };
                        return;
                    }
                };
                if (self.selected == .none) self.move(.next, shown);
            },
        }
    }

    fn move(self: *Cursor, direction: Step, shown: Shown) void {
        const count = shown.order.len;
        const tab: Selection = if (shown.archive == .archived) .archived else .sessions;
        if (self.selected == .none and (direction == .previous or direction == .next)) {
            self.selected = if (direction == .previous) tab else if (count != 0) .{ .session = shown.ref(0) } else .settings;
            return;
        }
        const current: usize = switch (self.selected) {
            .none => 1,
            .new_session => 0,
            .sessions, .archived => 1,
            .session => if (shown.selected_at) |at| at + 2 else if (shown.viewport_top) |top| top + 1 else 0,
            .settings => count + 2,
        };
        const target = switch (direction) {
            .first => 0,
            .last => count + 2,
            .next => @min(current + 1, count + 2),
            .previous => current -| 1,
        };
        self.selected = if (target == 0) .new_session else if (target == 1) tab else if (target > count + 1) .settings else .{ .session = shown.ref(target - 2) };
    }
};

const Models = struct {
    menu: MenuFacts = .{},
    selected: model_picker.Selection = .{},
    revision: u64 = 0,
    read: model_picker_view.Read = .unread,
    refresh: Refresh.State = .{},
    asking: ?struct { ticket: Refresh.Read, mode: model_list.Read } = null,

    const Transition = union(enum) {
        answered: struct { read: ModelsRead, left: bool },
        refreshed: struct { work: Refresh.Work, at_ns: i128, reply: ?ModelRefreshAnswer, host: ?@import("protocol.zig").InstanceId, left: bool },
        release,
    };

    fn apply(self: *Models, event: Transition) void {
        var installs: ?MenuFacts = null;
        switch (event) {
            .answered => |answer| {
                const asking = self.asking;
                self.asking = null;
                if (asking) |read| if (!std.meta.eql(read.ticket, self.refresh.readTicket())) return;
                switch (answer.read) {
                    .menu => |menu| if (!answer.left) {
                        installs = menu;
                    },
                    .unanswered => self.read = .unanswered,
                    .invalid => self.read = .invalid,
                }
            },
            .refreshed => |result| {
                const reply = result.reply;
                const effect = self.refresh.complete(result.work, result.at_ns, result.host, if (reply) |value| .{ .received = .{ .ticket = value.ticket, .status = value.status, .cause = value.cause } } else .failed);
                if (reply) |value| if (!result.left) switch (effect) {
                    .install => installs = value.menu,
                    .status_only => self.menu.catalog_refreshing = self.menu.catalog_refreshing or value.menu.catalog_refreshing,
                    .ignore, .expired => {},
                };
            },
            .release => {
                self.refresh.depart();
                self.revision += 1;
                self.menu = .{};
                self.read = .unread;
            },
        }
        if (installs) |menu| {
            self.revision += 1;
            self.menu = menu;
            self.read = .read;
        }
    }

    fn ask(self: *Models, mode: model_list.Read) bool {
        if (self.asking != null) return false;
        if (mode == .snapshot and !self.menu.loading and !self.menu.catalog_refreshing) return false;
        self.asking = .{ .ticket = self.refresh.readTicket(), .mode = mode };
        return true;
    }

    fn ready(self: *const Models) bool {
        if (self.asking) |asking| if (asking.mode == .list) return false;
        return switch (self.read) {
            .unread => false,
            .read => !self.menu.loading,
            .unanswered, .invalid => true,
        };
    }
};

const StartupEvent = union(enum) {
    start: LaunchIntent,
    sized: struct { width: u16, wide: bool },
    polled: enum { wait, reopen, compose },
    presentation_start: u64,
    presentation_tick: struct { now_ms: u64, list_visible: ?bool, host_unavailable: bool },
    presented,
    host_lost,
    listed: struct { listed: bool, stale: bool },
    attended,
    engaged,
};

const Startup = struct {
    const Launch = enum { sizing, waiting, done };

    launch: Launch = .done,
    intent: LaunchIntent = .defaults,
    presentation: union(enum) { done, holding: u64, released } = .done,
    fell_back: bool = false,

    fn apply(self: *Startup, event: StartupEvent) bool {
        var release = false;
        switch (event) {
            .start => |intent| {
                self.launch = .sizing;
                self.intent = intent;
            },
            .sized => |frame| if (self.launch == .sizing and frame.width != 0) {
                self.launch = if (frame.wide) .waiting else .done;
            },
            .polled => |choice| if (self.launch == .waiting) switch (choice) {
                .wait => {},
                .reopen, .compose => {
                    self.launch = .done;
                    return true;
                },
            },
            .presentation_start => |now_ms| self.presentation = .{ .holding = now_ms +| 150 },
            .presented => if (self.presentation == .released) {
                self.presentation = .done;
            },
            .presentation_tick => |frame| if (self.presentation == .holding) {
                if (frame.now_ms >= self.presentation.holding or frame.host_unavailable or frame.list_visible == false) {
                    self.fell_back = true;
                    release = true;
                }
            },
            .host_lost => {
                self.launch = .done;
                release = true;
            },
            .listed => |walk| {
                if (!walk.listed and walk.stale and (self.launch == .sizing or self.launch == .waiting)) self.launch = .done;
                release = walk.listed or walk.stale;
            },
            .attended => if (self.fell_back and self.launch == .waiting) {
                self.launch = .done;
            },
            .engaged => self.launch = .done,
        }
        if (release and self.presentation == .holding) {
            self.presentation = .released;
            return true;
        }
        return false;
    }

    fn waiting(self: *const Startup) bool {
        return self.launch == .waiting;
    }

    fn hides(self: *const Startup) bool {
        return !self.fell_back and self.launch == .waiting;
    }

    const Initial = enum { held, released, done };

    fn initial(self: *const Startup, list_visible: bool) Initial {
        return switch (self.presentation) {
            .done => .done,
            .released => .released,
            .holding => if (list_visible) .held else .done,
        };
    }
};

const WalkEvent = union(enum) {
    request_band,
    start: host_link.Ticket,
    page_rejected,
    discarded,
    failed,
    answered: Token,
    restart,
    host_changed,
};

const WalkEffect = struct {
    start: ?ListRequest = null,
    became_stale: bool = false,
    ended: ?struct { ticket: host_link.Ticket, read: bool } = null,
};

const Walk = struct {
    phase: union(enum) {
        idle,
        walking: struct { since: bool, wanted: bool, ticket: host_link.Ticket, predates_admission: bool = false },
    } = .idle,
    listed: bool = false,
    stale: bool = false,
    from: union(enum) { initial, page, since: Token } = .initial,
    pending: Vec(Row) = .{},
    shown: usize = 0,
    seen_above: u32 = 0,
    seen_below: u32 = 0,
    archived: ArchivedKeys = .{},

    pub fn token(self: *const Walk) ?Token {
        return if (self.from == .since) self.from.since else null;
    }

    fn clear(self: *Walk) void {
        self.pending.items.len = 0;
        self.shown = 0;
        self.seen_above = 0;
        self.seen_below = 0;
        self.archived = .{};
    }

    fn showingDue(self: *const Walk) bool {
        const arrived = self.pending.items.len;
        const window_holds_all = self.seen_above == 0 and self.seen_below == 0;
        return !self.listed and !self.asksChangesOnly() and window_holds_all and arrived != 0 and arrived >= 2 * self.shown;
    }

    fn apply(self: *Walk, event: WalkEvent) WalkEffect {
        const effect: WalkEffect = switch (event) {
            .request_band => blk: {
                self.from = .page;
                break :blk .{};
            },
            .start => |ticket| blk: {
                std.debug.assert(self.phase == .idle);
                self.phase = .{ .walking = .{ .since = self.from == .since, .wanted = true, .ticket = ticket } };
                break :blk .{ .start = .{ .since = self.token(), .archive = .active } };
            },
            .discarded => .{ .ended = self.ended(false) },
            .page_rejected, .failed => blk: {
                self.clear();
                if (event == .page_rejected and self.from == .since) self.from = .initial;
                var effect = self.goStale();
                effect.ended = self.ended(false);
                break :blk effect;
            },
            .answered => |since| blk: {
                self.clear();
                self.from = .{ .since = since };
                self.listed = true;
                self.stale = false;
                break :blk .{ .ended = self.ended(true) };
            },
            .restart => blk: {
                self.clear();
                self.phase.walking.since = false;
                break :blk .{ .start = .{ .since = null, .archive = .active } };
            },
            .host_changed => blk: {
                const partial = self.shown != 0;
                self.clear();
                if (self.from == .since) self.from = .initial;
                if (self.phase == .walking) self.phase.walking.wanted = false;
                break :blk if (partial) self.goStale() else .{};
            },
        };
        if (effect.ended != null) self.phase = .idle;
        return effect;
    }

    fn goStale(self: *Walk) WalkEffect {
        defer self.stale = true;
        return .{ .became_stale = !self.stale };
    }

    fn ended(self: *const Walk, read: bool) @FieldType(WalkEffect, "ended") {
        return .{ .ticket = self.phase.walking.ticket, .read = read };
    }

    fn discarding(self: *const Walk) bool {
        return self.phase == .walking and !self.phase.walking.wanted;
    }

    fn asksChangesOnly(self: *const Walk) bool {
        return self.phase == .walking and self.phase.walking.since;
    }
};

pub const ModelRefreshAnswer = struct {
    ticket: Refresh.Ticket,
    status: @import("protocol.zig").ModelRefreshStatus,
    cause: @import("protocol.zig").ModelRefreshCause,
    menu: MenuFacts,
};

pub const MenuFacts = struct {
    loading: bool = false,
    catalog_refreshing: bool = false,
    entries: bool = false,

    pub fn of(menu: *const model_picker.Menu) MenuFacts {
        return .{ .loading = menu.loading(), .catalog_refreshing = menu.catalog_status == .pending, .entries = menu.entries.len > 0 };
    }
};

test "a usable model menu stays ready while a shared catalog refresh is checked" {
    var state: Models = .{};
    for ([_]model_list.CatalogStatus{ .pending, .validated, .pending, .failed }) |status| {
        const menu: model_picker.Menu = .{ .catalog_status = status };
        state.apply(.{ .answered = .{ .read = .{ .menu = MenuFacts.of(&menu) }, .left = false } });
        try std.testing.expect(state.ready());
        try std.testing.expectEqual(status == .pending, state.ask(.snapshot));
        try std.testing.expect(state.ready());
        try std.testing.expect(!state.ask(.snapshot));
    }
}

test "an explicit check follows the shared catalog past a successful or failed live reply" {
    const name = connection.Name.parse("work").?;
    const ticket: Refresh.Ticket = .{ .instance = @splat(1), .generation = 4 };
    for ([_]struct { succeeded: bool, catalog_pending: bool }{
        .{ .succeeded = false, .catalog_pending = true },
        .{ .succeeded = true, .catalog_pending = true },
        .{ .succeeded = false, .catalog_pending = false },
    }) |case| {
        const succeeded = case.succeeded;
        var state: Models = .{ .read = .read, .menu = .{ .entries = true } };
        state.refresh.move(name);
        const begin = state.refresh.opportunity(0, false).work;
        state.apply(.{ .refreshed = .{
            .work = begin,
            .at_ns = 1,
            .host = ticket.instance,
            .left = false,
            .reply = .{ .ticket = ticket, .status = .accepted, .cause = .none, .menu = .{ .catalog_refreshing = true } },
        } });
        try std.testing.expect(state.ready() and state.menu.entries);
        try std.testing.expectEqual(0, state.revision);
        const now = state.refresh.waiting.?.due;
        const observe = state.refresh.opportunity(now, false).work;
        state.apply(.{ .refreshed = .{
            .work = observe,
            .at_ns = now,
            .host = ticket.instance,
            .left = false,
            .reply = .{
                .ticket = ticket,
                .status = if (succeeded) .succeeded else .failed,
                .cause = if (succeeded) .none else .unauthorized,
                .menu = .{ .entries = succeeded, .catalog_refreshing = case.catalog_pending },
            },
        } });
        const expected: Refresh.Check = if (succeeded) .{ .done = .reachable } else .{ .done = .{ .failed = .unauthorized } };
        try std.testing.expectEqualDeep(expected, state.refresh.check(name));
        try std.testing.expectEqual(@intFromBool(succeeded), state.revision);
        try std.testing.expect(state.ask(.snapshot));
        try std.testing.expect(state.ready() and state.menu.entries);
        state.apply(.{ .answered = .{ .read = .{ .menu = .{} }, .left = false } });
        try std.testing.expect(!state.menu.entries);
        try std.testing.expect(!state.ask(.snapshot));
        try std.testing.expectEqualDeep(expected, state.refresh.check(name));
    }
}

pub const ModelsRead = union(enum) {
    menu: MenuFacts,

    unanswered,

    invalid,

    pub fn failed(err: anyerror) ModelsRead {
        return switch (model_picker.ReadFailure.of(err)) {
            .invalid => .invalid,
            .unanswered => .unanswered,
        };
    }
};

const ReasoningEffort = model_capability.ReasoningEffort;

pub const Observed = struct { read_version: Token, reference: Reference, work: session_work.Work, opening: bool };

pub const ChatReads = @import("feed_reads.zig").Pacing;
pub const ChatRead = struct { chat: Reference, ticket: host_link.Ticket, instance: [16]u8 };

pub const ConversationInput = union(enum) {
    other,
    stop: bool,
    stop_action: u64,
    archive: ArchiveState,
    unarchive,
    pin: bool,
    configure: union(enum) {
        reserve: configure_outcome.Intent,
        completed: struct { origin: RequestOrigin, completion: configure_outcome.Completion },
        observed: configure_outcome.Resolved,
    },
    chat_read: struct { ticket: host_link.Ticket, read: bool },

    cancel_upgrade,

    upgrade_failed,
};
pub const Conversed = struct { reference: Reference, work: Kind, input: ConversationInput };

pub const Read = struct { reference: Reference, position: u64, admission: u64, content: content_value.Value };

pub const Reads = struct {
    items: [max_first_line_reads]Read = undefined,
    len: usize = 0,

    pub fn slice(self: *const Reads) []const Read {
        return self.items[0..self.len];
    }
};

pub const ArchivedRead = struct { from: session_list.ArchivedCursor, rows: u8, epoch: u32 };

pub const archived_page_rows: u8 = 40;
comptime {
    std.debug.assert(archived_page_rows >= 1 and archived_page_rows <= session_list.max_window_rows);
}

pub const ArchivedAnswer = struct {
    read: ArchivedRead,
    page: ?ArchivedPage,
};

pub const ArchivedWindow = struct {
    const Empty = enum { loading, failed, confirmed };
    const Retry = struct { at_ms: u64, failed: bool };

    epoch: u32 = 0,
    at_head: bool = false,
    more_below: bool = false,
    inflight: ?ArchivedRead = null,
    reanchor: bool = false,
    retry: ?Retry = null,
    refresh: ?session_list.ArchivedCursor = null,

    fn empty(self: *const ArchivedWindow) Empty {
        if (self.retry) |retry| if (retry.failed) return .failed;
        if (!self.at_head or self.more_below or self.reanchor or self.inflight != null or self.refresh != null) return .loading;
        return .confirmed;
    }

    fn leave(self: *ArchivedWindow) void {
        if (self.inflight) |read| if (read.epoch == self.epoch and read.from == .head) {
            self.refresh = .head;
        };
        self.epoch +%= 1;
        self.retry = null;
    }

    fn restart(self: *ArchivedWindow) void {
        self.epoch +%= 1;
        self.retry = null;
        self.reanchor = true;
        self.refresh = null;
    }

    fn settle(self: *ArchivedWindow, read: ArchivedRead) bool {
        const pending = self.inflight orelse return false;
        if (!std.meta.eql(read, pending)) return false;
        self.inflight = null;
        return read.epoch == self.epoch;
    }

    fn deferRead(self: *ArchivedWindow, read: ArchivedRead, at_ms: u64, failed: bool) void {
        self.retry = .{ .at_ms = at_ms, .failed = failed };
        if (!self.reanchor and self.refresh == null) self.refresh = read.from;
    }
};

pub const ListRequest = struct { since: ?Token, archive: ArchiveFilter };

pub const ProspectChange = union(enum) { kept, taken, left: struct { empty: bool } };

pub const Effect = union(enum) {
    list: ListRequest,
    continue_list,
    read_host: ?host_link.Ticket,
    link: host_link.Effect,
    read_first_lines: Reads,
    read_archived: ArchivedRead,

    compose: ?Default,
    compose_kept,
    drop_prospect,
    open: Opening.Destination,
    focus_chat,
    new_session,
    open_settings,
    open_search,
    choose_startup_model: Provider,

    stop: Issued(Reference),
    stop_action: Issued(ActionStop),
    archive: Issued(ArchiveRequest),
    pin: Issued(PinRequest),

    list_models: model_list.Read,

    cancel_upgrade,

    exit,
};

pub const Provider = connection.Name;

pub fn pn(provider: provider_name.Provider) Provider {
    return connection.Name.parse(@tagName(provider)).?;
}

fn shownOf(name: Provider) []const u8 {
    return if (provider_route.builtInOf(name)) |built_in| built_in.facts().shown else name.slice();
}

fn loginOf(name: Provider) ?[]const u8 {
    return if (provider_route.builtInOf(name)) |built_in| built_in.facts().login else null;
}

fn usageOf(name: Provider) ?[]const u8 {
    return if (provider_route.builtInOf(name)) |built_in| built_in.facts().usage else null;
}

pub const Default = struct {
    is_confirmed: bool = false,
    provider: Provider,
    model: Bounded(model_capability.max_model_bytes),

    pub fn of(provider: ?[]const u8, model: ?[]const u8) ?Default {
        var binding: Default = .{ .provider = connection.Name.parse(provider orelse return null) orelse return null, .model = .{} };
        binding.model.set(model orelse return null) catch return null;
        return binding;
    }

    pub fn confirmed(chat: configure_outcome.Confirmed) Default {
        return .{ .is_confirmed = true, .provider = chat.accepted.choice.connection, .model = chat.accepted.choice.model };
    }

    pub fn needsModel(self: Default) bool {
        return self.model.len == 0;
    }

    pub fn orFirstServed(binding: ?Default, served: *const connection_names.NameSet) ?Default {
        if (binding) |given| return given;
        const names = served.slice();
        return if (names.len == 0) null else .{ .provider = names[0], .model = .{} };
    }

    pub fn firstCreation(self: Default, saved: *const @import("preference_document.zig").Values, store: ?[]const u8, workspace: []const u8) error{ ValueTooLong, InvalidUtf8 }!@import("chat_creation.zig").FirstCreation {
        return .first(self.provider, self.model, saved, store, workspace);
    }

    pub fn eql(self: *const Default, other: *const Default) bool {
        return self.provider.eql(other.provider) and self.model.eql(other.model.slice());
    }
};

pub const LaunchIntent = enum {
    defaults,
    named,
    explicit_session,
    restoring,
};

pub const Size = struct { width: u16 = 0, height: u16 = 0 };

const visits = @import("chat_open.zig");
const Origin = visits.Handoff.Origin;
pub const Laid = struct {
    size: Size,
    pending_footer: bool = false,
    held_origin: ?Origin = null,
    publishing_chat: bool = false,
    sidebar: ?[4]u64 = null,
    list_focused: bool = false,
    card: bool = false,
};

pub const SignedIn = struct { at_s: u64, binding: ?Default, default_failed: bool };

pub const IntentAdmission = union(enum) { admitted, refused, reserved: RequestOrigin };

pub const IntentHolds = struct {
    opening: bool,
    prospective: bool = false,
    host_held: bool = false,
    upgrade: session_upgrade.Phase = .active,
};

pub const HeldAdmission = union(enum) { forward, refused, said: state_marks.Say };

pub fn admitIntent(intent: std.meta.Tag(ConversationInput), holds: IntentHolds) HeldAdmission {
    switch (intent) {
        .other, .configure, .chat_read, .cancel_upgrade, .upgrade_failed => return .forward,
        .stop => if (holds.opening) return .{ .said = state_marks.Say.quiet("Session is opening.") },
        .archive => if (holds.opening or holds.prospective) return .{ .said = state_marks.Say.quiet("Archive is available once the Session opens.") },
        .stop_action, .unarchive, .pin => {},
    }
    if (holds.prospective or holds.host_held) return .refused;
    if (holds.upgrade != .active) return .{ .said = session_upgrade.refusal(holds.upgrade) };
    return .forward;
}

pub const Effects = struct {
    follow_search: bool = false,
    intent_admission: IntentAdmission = .refused,
    archive_answered: ?ArchiveResult = null,
    remember_chat: ?configure_outcome.Confirmed = null,
    items: [8]Effect = undefined,
    len: usize = 0,

    pub fn slice(self: *const Effects) []const Effect {
        return self.items[0..self.len];
    }

    fn add(self: *Effects, effect: Effect) void {
        std.debug.assert(self.len < self.items.len);
        self.items[self.len] = effect;
        self.len += 1;
    }
};

pub const Said = struct {
    notice: ?state_marks.Say = null,
    stoppable: bool,
    stopping: ToolsStopping = .{},
};

pub const ToolsStopping = struct {
    actions: [max_requests]u64 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ToolsStopping) []const u64 {
        return self.actions[0..self.len];
    }
};

pub fn conversation(state: *const State, ref: Reference, can_stop: bool) Said {
    var stopping: ToolsStopping = .{};
    for (state.requests[0..state.request_count]) |*held| if (held.kind == .stop_action and held.status == .pending and std.mem.eql(u8, &held.session.?, &ref)) {
        stopping.actions[stopping.len] = held.action;
        stopping.len += 1;
    };
    return .{ .notice = footerNotice(state), .stoppable = can_stop and state.openStop(ref) == null, .stopping = stopping };
}

fn statusSaid(state: *const State, caps: Caps, buffer: *[upgrade_status.max_line_bytes]u8) ?StatusLine {
    const upgrade: ?upgrade_status.Line = if (state.upgrade.run) |run| upgrade_status.line(run, buffer, if (caps.unicode) .unicode else .ascii) else null;
    if (upgrade) |line| if (line.lasts == .until_done) return .{ .say = .quiet(line.text), .colour = .normal };
    if (upgrade) |line| if (line.lasts == .persistent)
        return .{ .say = .quiet(line.text), .colour = if (line.tone == .attention) .attention else .normal };
    return null;
}

const StopBaseline = struct {
    version: Token,
    work: session_work.Work,
};

pub const RequestKind = enum { stop, stop_action, archive, unarchive, pin, unpin, send, configure };
pub const RequestStatus = enum {
    pending,
    accepted,
    done,
    failed,
    not_sent,
    unknown,

    fn held(self: RequestStatus) bool {
        return self == .pending or self == .unknown or self == .not_sent;
    }
};

pub const Request = struct {
    origin: ?RequestOrigin = null,
    bulk: bool = false,
    kind: RequestKind,

    session: ?Reference = null,
    status: RequestStatus = .pending,
    stop_baseline: ?StopBaseline = null,
    stop_overlay: bool = true,
    action: u64 = 0,

    text: Bounded(@max(max_handle_bytes, session_work.max_code_bytes)) = .{},

    sent: submission.Recovery = .none,
    configure_intent: Bounded(max_configure_intent_bytes) = .{},
    configure_store: Bounded(@import("store_path.zig").max_bytes) = .{},
    configure_remember: ?configure_outcome.Remember = null,
    configure_default_effort: configure_outcome.EffortEdit = .keep,

    fn writeMutation(self: *const Request, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const ref = &self.session.?;
        const text = self.text.slice();
        const operation = switch (self.kind) {
            .archive => "Archive",
            .unarchive => "Restore",
            .pin => "Pin",
            .unpin => "Unpin",
            .stop, .stop_action => "Stop",
            .configure, .send => unreachable,
        };
        var buffer: ["tool  in ".len + 20 + @sizeOf(Reference)]u8 = undefined;
        const target = if (self.kind == .stop_action) std.fmt.bufPrint(&buffer, "tool {d} in {s}", .{ self.action, ref }) catch unreachable else ref;
        switch (self.status) {
            .pending => try writer.print("rui: {s} for {s} was not sent.\n", .{ operation, target }),
            .failed => {
                const verb = switch (self.kind) {
                    .unarchive => "restore",
                    .stop_action => "stop",
                    else => @tagName(self.kind),
                };
                try writer.print("rui: Could not {s} {s}: {s}\n", .{ verb, target, text });
            },
            .done => switch (self.kind) {
                .stop => try writer.print("rui: Stopped {s}.\n", .{ref}),
                .stop_action => try writer.print("rui: Tool {d} in {s} had already finished.\n", .{ self.action, ref }),
                .archive, .unarchive => try writer.print("rui: {s} request completed for {s}.\n", .{ operation, ref }),
                .pin, .unpin => try writer.print("rui: {s} request accepted for {s}.\n", .{ operation, ref }),
                .configure, .send => unreachable,
            },
            .accepted, .not_sent, .unknown => {
                const verdict = switch (self.status) {
                    .accepted => if (self.kind == .stop_action) "was accepted" else "was accepted and is pending",
                    .not_sent => "was not sent",
                    .unknown => "is unconfirmed",
                    else => unreachable,
                };
                try writer.print("rui: {s} for {s} {s}. Check with rui request inspect {s}\n", .{ operation, target, verdict, text });
                if (self.status == .accepted) return;
                if (self.kind == .stop or self.kind == .archive) try writer.writeAll("Resending can stop newer work. ");
                try writer.print("To resend, run rui request recover {s}\n", .{text});
            },
        }
    }
};

pub const RememberChatFailure = enum {
    read,
    publish,

    fn text(self: RememberChatFailure) []const u8 {
        return switch (self) {
            .read => "read New chat preferences",
            .publish => "remember them for New chat",
        };
    }
};

pub const Notice = struct {
    bytes: [768]u8 = undefined,
    len: usize = 0,
    colour: Colour,

    pub fn text(self: *const Notice) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn said(self: *const Notice) state_marks.Say {
        return .{ .words = self.text(), .tone = if (self.colour == .attention) .attention else .quiet };
    }
};

const FirstLineRead = union(enum) { unread, requested, unavailable, read: Bounded(max_line_bytes) };

const archived_sort_bit: u128 = 1 << 127;
const arrival_sort_bit: u128 = 1 << 126;

pub const Row = struct {
    membership_superseded: bool = false,
    reference: Reference,
    creator: ?Reference = null,
    listed: bool = true,
    read_version: ?Token = null,
    operation: ?u64 = null,
    archive_state: ArchiveState = .active,
    archive_seq: ?u64 = null,
    archived_since: ?u64 = null,
    pin_order: ?@import("session_pin.zig").PinOrder = null,
    created_at: u64 = 0,
    state_change_at: u64 = 0,
    subtree_state_change_at: u64 = 0,
    descendant_count: u64 = 0,
    descendant_needs_you_count: u64 = 0,
    list_needs_you: bool = false,
    clock_version: ?Token = null,
    ranked_at: ?u64 = null,
    born_held: bool = false,
    flash_until_ms: u64 = 0,

    provider: ?Provider = null,
    model: Bounded(model_capability.max_model_bytes) = .{},
    label: ?Bounded(max_label_bytes),
    state: WorkState,

    turn: ?u64,

    first_action: ?u64,
    actions: session_work.Actions = .{},
    first: ?First,
    from_person_at: ?u64,
    unreadable: bool = false,
    line: FirstLineRead = .unread,

    fn adoptArchived(self: *Row, incoming: *const Row) void {
        const was = self.*;
        self.* = incoming.*;
        if (was.read_version != null) {
            self.read_version = was.read_version;
            self.state = was.state;
            self.turn = was.turn;
            self.operation = was.operation;
            self.first_action = was.first_action;
            self.actions = was.actions;
            self.clock_version = was.clock_version;
            self.state_change_at = was.state_change_at;
            self.subtree_state_change_at = was.subtree_state_change_at;
            self.descendant_count = was.descendant_count;
            self.descendant_needs_you_count = was.descendant_needs_you_count;
            self.list_needs_you = was.list_needs_you;
        }
    }

    fn setArchivedSince(self: *Row, since: u64) void {
        self.archived_since = if (self.archive_state == .archived) since else null;
    }

    fn adoptMembership(self: *Row, incoming: *const Row) void {
        self.archive_state = incoming.archive_state;
        self.archive_seq = incoming.archive_seq;
        self.archived_since = incoming.archived_since;
    }

    fn updatedAt(self: *const Row, now_ms: u64) u64 {
        return if (self.archive_state == .archived) self.sinceAsOf(now_ms) else self.subtree_state_change_at;
    }

    fn sinceAsOf(self: *const Row, now_ms: u64) u64 {
        if (self.archive_state == .archived) if (self.archived_since) |since| return since;
        return self.state.asOf(now_ms).since();
    }

    fn active(self: *const Row) bool {
        return self.hasMembership() and self.archive_state != .archived;
    }

    fn hasMembership(self: *const Row) bool {
        return !self.membership_superseded;
    }

    fn work(self: *const Row) session_work.Work {
        return .{ .state = self.state, .turn = self.turn, .operation = self.operation, .first_action = self.first_action, .actions = self.actions };
    }
};

pub const Opening = union(enum) {
    idle,
    checking: Check,
    draining,
    queued: Reference,

    const SearchTarget = @import("overview_search.zig").Destination;
    const Check = struct { reference: Reference, notice: ?state_marks.Say = null };
    const Failure = struct { reference: Reference, err: anyerror };
    pub const missing_notice: state_marks.Say = .quiet("That Session no longer exists.");
    pub const Destination = struct { reference: Reference, landing: ?SearchTarget = null };
    pub const Result = union(enum) {
        confirmed,
        failed: anyerror,
        transport: anyerror,

        pub fn from(outcome: anyerror!void, transport: bool) Result {
            outcome catch |err| return if (transport) .{ .transport = err } else .{ .failed = err };
            return .confirmed;
        }
    };
    pub const Facts = struct {
        attached: bool = false,
        current: ?Reference = null,
        switching: bool = false,
        presented: visits.Visible = .none,
        peer_pending: bool = false,
        return_to: ?Reference = null,
    };
    pub const Change = union(enum) {
        request: Destination,
        peer_returned,
        search_landed,
        initial: Reference,
        cancel,
        completed: Result,
        failed: Failure,
    };
    pub const Operation = union(enum) {
        none,
        open_peer: Reference,
        start: Reference,
        confirm_initial: Reference,
        attach: Check,
        recover: Reference,
        store_failure,
        diagnose_transport: Failure,
        fail: Failure,
    };
    pub const SelectionEffect = struct {
        visit: visits.Visit,
        hold: enum { none, list, chat } = .none,
        bind: bool = false,
    };
    pub const Placement = struct {
        binding: visits.Binding,
        reveal: ?@import("overview_search.zig").Activity,
        focus: ?@FieldType(visits.Visit, "focus"),
        clear_return: bool = false,
    };
    pub const Cancellation = union(enum) {
        end,
        resident: enum { chat, search },
        restore: struct {
            return_to: ?Reference,
            operation: enum { detach, follow, close },
            composer: bool,
            focus_search: bool,
        },
    };

    pub fn returnTo(held: visits.Handoff.View) ?Reference {
        return switch (held.destination_on_cancel) {
            .list, .prospect => null,
            .chat => |reference| reference,
        };
    }

    pub fn cancelDestination(held: ?visits.Handoff.View, current: ?Reference, searching: bool) Cancellation {
        const pending = held orelse return .end;
        const focus_search = searching or pending.list != .unfocused;
        if (pending.resident) |resident| if (current) |chat| {
            if (std.mem.eql(u8, &resident, &chat)) return .{ .resident = if (focus_search) .search else .chat };
        };
        const back = returnTo(pending);
        return .{ .restore = .{
            .return_to = back,
            .operation = if (current != null) .detach else if (back != null) .follow else .close,
            .composer = pending.destination_on_cancel == .prospect,
            .focus_search = focus_search,
        } };
    }

    pub const Decision = struct {
        cancel: bool = false,
        clear_return: bool = false,
        selection: ?SelectionEffect = null,
        search: union(enum) { keep, abandon, land: SearchTarget } = .keep,
        action: Operation = .none,
    };

    fn visible(self: Opening) bool {
        return switch (self) {
            .idle, .draining => false,
            .checking, .queued => true,
        };
    }

    pub fn step(self: *Opening, change: Change, facts: Facts) Decision {
        switch (change) {
            .peer_returned => return .{ .search = if (facts.attached and !facts.peer_pending) .abandon else .keep },
            .search_landed => return .{ .clear_return = true },
            .initial => |reference| {
                std.debug.assert(self.* == .idle);
                self.* = .{ .checking = .{ .reference = reference } };
                return .{ .action = .{ .confirm_initial = reference } };
            },
            .request, .cancel => {
                const discard = self.visible();
                var decision: Decision = .{
                    .cancel = self.* == .checking,
                    .clear_return = discard and (change == .cancel or !facts.switching),
                    .search = if (discard or change == .cancel) .abandon else .keep,
                };
                if (discard) self.* = .draining;
                if (change == .cancel) return decision;
                const destination = change.request;
                if (destination.landing) |target| decision.search = .{ .land = target };
                if (facts.attached) {
                    decision.action = .{ .open_peer = destination.reference };
                } else if (self.* == .idle) {
                    self.* = .{ .checking = .{ .reference = destination.reference } };
                    decision.action = .{ .start = destination.reference };
                } else self.* = .{ .queued = destination.reference };
                return decision;
            },
            .completed => |result| {
                switch (result) {
                    .confirmed => {},
                    .failed, .transport => |err| if (err == error.CanonicalStoreFailure) {
                        self.* = .idle;
                        return .{ .clear_return = true, .search = .abandon, .action = .store_failure };
                    },
                }
                switch (self.*) {
                    .idle, .draining => {
                        self.* = .idle;
                        return .{};
                    },
                    .queued => |reference| {
                        self.* = .{ .checking = .{ .reference = reference } };
                        return .{ .action = .{ .start = reference } };
                    },
                    .checking => |check| {
                        self.* = .idle;
                        switch (result) {
                            .confirmed => return .{ .action = .{ .attach = check } },
                            .failed, .transport => |err| {
                                if (err == error.SessionNotConfigured) return self.failure(.{ .reference = check.reference, .err = error.SessionNotFound }, facts.return_to);
                                const failed: Failure = .{ .reference = check.reference, .err = err };
                                if (result == .transport) return .{ .action = .{ .diagnose_transport = failed } };
                                return self.failure(failed, facts.return_to);
                            },
                        }
                    },
                }
            },
            .failed => |failed| return self.failure(failed, facts.return_to),
        }
    }

    fn failure(self: *Opening, failed: Failure, return_to: ?Reference) Decision {
        if (failed.err == error.SessionNotFound) if (return_to) |back| {
            self.* = .{ .checking = .{ .reference = back, .notice = missing_notice } };
            return .{ .clear_return = true, .search = .abandon, .action = .{ .recover = back } };
        };
        return .{ .search = .abandon, .action = .{ .fail = failed } };
    }
};

const Multi = struct {
    const Member = struct {
        creator: ?Reference,
        pinned: bool,
        work: Kind,
        can_stop: bool,
        archive: ArchiveState,

        fn of(row: *const Row) Member {
            return .{ .creator = row.creator, .pinned = row.pin_order != null, .work = row.state, .can_stop = row.actions.stop, .archive = row.archive_state };
        }
    };
    const Marked = struct { range: bool = false, batch: bool = false };
    const TargetRow = struct {
        ref: Reference,
        member: Member,
        parent: ?usize = null,
        child_failed: bool = false,
        retry: bool = false,
    };
    const Operation = enum {
        archive,
        pin,
        unpin,
        stop,

        fn takesDescendants(self: Operation) bool {
            return self == .archive or self == .stop;
        }
    };
    const Membership = struct { generation: u64, member: Member };
    const Roster = std.AutoHashMapUnmanaged(Reference, Membership);
    roster_instance: ?[16]u8 = null,
    roster: Roster = .empty,
    staged: Roster = .empty,
    marked: std.AutoHashMapUnmanaged(Reference, Marked) = .empty,
    anchor: ?Reference = null,
    selection: Batch = .{},
    dragged: Batch = .{},
    preview: Batch = .{},

    const Batch = struct {
        root: ?Reference = null,
        targets: std.ArrayList(TargetRow) = .empty,
        operation: Operation = .archive,
        remaining: usize = 0,
        pending: bool = false,
        failed: bool = false,
        retryable: bool = false,
        retrying: bool = false,

        fn sameScope(self: *const Batch, gpa: Allocator, other: *const Batch) !bool {
            if (!std.meta.eql(self.root, other.root) or self.retrying != other.retrying or self.targets.items.len != other.targets.items.len) return false;
            var shown: std.AutoHashMapUnmanaged(Reference, usize) = .empty;
            defer shown.deinit(gpa);
            for (self.targets.items, 0..) |target, i| try shown.put(gpa, target.ref, i);
            for (other.targets.items) |target| {
                const original = self.targets.items[shown.get(target.ref) orelse return false];
                if (original.member.pinned != target.member.pinned or original.retry != target.retry) return false;
                const before: ?Reference = if (original.parent) |i| self.targets.items[i].ref else null;
                const after: ?Reference = if (target.parent) |i| other.targets.items[i].ref else null;
                if (!std.meta.eql(before, after)) return false;
            }
            return true;
        }
    };

    fn batchFor(self: *Multi, root: ?Reference) *Batch {
        return if (root == null) &self.selection else &self.dragged;
    }

    fn busy(self: *const Multi) bool {
        return self.selection.remaining != 0 or self.dragged.remaining != 0;
    }

    fn current(self: *Multi) *Batch {
        return if (self.dragged.remaining != 0) &self.dragged else &self.selection;
    }

    fn deinit(self: *Multi, gpa: Allocator) void {
        self.roster.deinit(gpa);
        self.staged.deinit(gpa);
        self.marked.deinit(gpa);
        self.selection.targets.deinit(gpa);
        self.dragged.targets.deinit(gpa);
        self.preview.targets.deinit(gpa);
    }

    fn stage(self: *Multi, gpa: Allocator, row: *const Row, changes: bool) !void {
        if (!row.active() and (!changes or !self.roster.contains(row.reference))) return;
        try self.staged.put(gpa, row.reference, .{ .generation = row.read_version.?.generation, .member = .of(row) });
    }

    fn rangeAnchor(self: *const Multi, from: Selection) ?Reference {
        return self.anchor orelse if (from == .session) from.session else null;
    }

    fn clear(self: *Multi) void {
        self.selection.retryable = false;
        self.marked.clearRetainingCapacity();
        self.anchor = null;
    }

    fn remove(self: *Multi, ref: Reference) void {
        _ = self.marked.remove(ref);
        if (self.marked.count() == 0 or std.meta.eql(self.anchor, @as(?Reference, ref))) self.anchor = null;
    }

    fn finish(self: *Multi, success: bool) void {
        const batch = self.current();
        batch.remaining -= 1;
        const target = &batch.targets.items[batch.remaining];
        batch.pending = false;
        target.retry = !success;
        if (!success or target.child_failed) {
            batch.failed = true;
            if (target.parent) |parent| batch.targets.items[parent].child_failed = true;
        } else if (batch.root == null and target.parent == null) {
            if (self.marked.get(target.ref)) |marking| if (marking.batch) self.remove(target.ref);
        }
    }
};

fn commitRoster(gpa: Allocator, state: *const State, delta: Delta) !void {
    if (delta == .not_modified) return;
    if (delta == .full) {
        state.multi.roster.clearRetainingCapacity();
        state.multi.roster_instance = state.read_instance;
    }
    var staged = state.multi.staged.iterator();
    while (staged.next()) |entry| {
        const ref = entry.key_ptr.*;
        const item = entry.value_ptr.*;
        if (item.member.archive == .archived) {
            _ = state.multi.roster.remove(ref);
        } else try state.multi.roster.put(gpa, ref, item);
    }
    try pruneMarks(gpa, state, .unlisted);
}

fn visualParent(state: *const State, ref: Reference) ?Reference {
    const parent = if (state.listedIndex(ref)) |index| listed: {
        const at = state.nodes.items[index].parent orelse return null;
        break :listed state.rows.items[at].reference;
    } else unloaded: {
        const member = (state.multi.roster.get(ref) orelse return null).member;
        if (member.pinned) return null;
        break :unloaded member.creator orelse return null;
    };
    return if (onCreatorCycle(state, ref, parent)) null else parent;
}

fn onCreatorCycle(state: *const State, ref: Reference, creator: Reference) bool {
    var cursor = creator;
    for (0..state.multi.roster.count()) |_| {
        if (std.meta.eql(cursor, ref)) return true;
        const member = state.selectionMember(cursor) orelse return false;
        cursor = member.creator orelse return false;
    }
    return false;
}

fn isDisplayedDescendant(state: *const State, ref: Reference, root: Reference) bool {
    if (std.meta.eql(ref, root)) return false;
    var cursor = ref;
    for (0..state.multi.roster.count()) |_| {
        cursor = visualParent(state, cursor) orelse return false;
        if (std.meta.eql(cursor, root)) return true;
    }
    return false;
}

fn pruneMarks(gpa: Allocator, state: *const State, which: union(enum) { unlisted, range, pinned, descendants: Reference }) !void {
    var removed: std.ArrayList(Reference) = .empty;
    defer removed.deinit(gpa);
    var it = state.multi.marked.iterator();
    while (it.next()) |entry| {
        const ref = entry.key_ptr.*;
        const drop = switch (which) {
            .unlisted => state.selectionMember(ref) == null,
            .range => entry.value_ptr.range,
            .descendants => |root| isDisplayedDescendant(state, ref, root),
            .pinned => if (state.selectionMember(ref)) |member| member.pinned else false,
        };
        if (drop) try removed.append(gpa, ref);
    }
    if (removed.items.len != 0) state.multi.selection.retryable = false;
    for (removed.items) |ref| state.multi.remove(ref);
}

fn batchBlock(state: *const State, batch: *const Multi.Batch) ?ArchiveBlock {
    for (batch.targets.items) |target| {
        if (batch.retrying and !target.retry) continue;
        const member = state.selectionMember(target.ref) orelse return .changed;
        if (archiveBlock(state, target.ref, member.archive, true)) |reason| return reason;
    }
    return if (batch.targets.items.len == 0) .changed else null;
}

fn runBatch(gpa: Allocator, state: *State, operation: Multi.Operation, root: ?Reference, preview: ?*const Multi.Batch, effects: *Effects) !void {
    if (state.multi.busy()) return state.say(.attention, "Selection action in progress.", .{});
    if (operation.takesDescendants() and !state.listedOnce()) return state.say(.attention, "Still loading chats; try again shortly.", .{});
    if (operation != .archive and !admitHostRequest(state)) return;
    var plan = try resolveBatch(gpa, state, operation, root);
    defer plan.targets.deinit(gpa);
    if (preview) |shown| {
        if (!try shown.sameScope(gpa, &plan)) return state.say(.attention, "Chats changed. Drag again.", .{});
    }
    if (operation == .archive) if (batchBlock(state, &plan)) |reason| return reason.report(state);
    if (operation == .pin) try pruneMarks(gpa, state, .pinned);
    if (root == null) for (plan.targets.items) |target| {
        if (target.parent != null) continue;
        if (state.multi.marked.getPtr(target.ref)) |mark| mark.batch = true;
    };
    state.notice = null;
    const batch = state.multi.batchFor(root);
    std.mem.swap(Multi.Batch, batch, &plan);
    batch.remaining = batch.targets.items.len;
    drainBulk(state, effects);
}

fn resolveBatch(gpa: Allocator, state: *const State, operation: Multi.Operation, root: ?Reference) !Multi.Batch {
    const previous = state.multi.batchFor(root);
    var plan: Multi.Batch = .{ .operation = operation, .root = root, .retryable = true };
    errdefer plan.targets.deinit(gpa);
    if (previous.retryable and previous.failed and previous.operation == operation and std.meta.eql(previous.root, root)) {
        plan.retrying = true;
        try plan.targets.appendSlice(gpa, previous.targets.items);
        for (plan.targets.items) |*target| {
            target.child_failed = false;
            if (!target.retry) continue;
            var ancestor = target;
            while (ancestor.parent) |parent| ancestor = &plan.targets.items[parent];
            if ((root == null and !state.marked(ancestor.ref)) or (target.parent != null and (!isFolded(state, ancestor.ref) or !isDisplayedDescendant(state, target.ref, ancestor.ref)))) target.retry = false;
        }
        return plan;
    }
    if (root) |ref| {
        if (state.selectionMember(ref)) |member| try plan.targets.append(gpa, .{ .ref = ref, .member = member });
    } else {
        var it = state.multi.marked.keyIterator();
        while (it.next()) |ref| {
            const member = state.selectionMember(ref.*) orelse continue;
            if (operation == .pin and member.pinned) continue;
            try plan.targets.append(gpa, .{ .ref = ref.*, .member = member });
        }
    }
    if (operation.takesDescendants()) try includeDescendants(gpa, state, &plan.targets);
    return plan;
}

fn includeDescendants(gpa: Allocator, state: *const State, targets: *std.ArrayList(Multi.TargetRow)) !void {
    var linked: std.AutoHashMapUnmanaged(Reference, ?usize) = .empty;
    defer linked.deinit(gpa);
    var folded = false;
    for (targets.items, 0..) |target, index| {
        const expand = isFolded(state, target.ref);
        folded = folded or expand;
        try linked.put(gpa, target.ref, if (expand) index else null);
    }
    if (!folded) return;
    var path: std.ArrayList(Reference) = .empty;
    defer path.deinit(gpa);
    var rows = state.multi.roster.keyIterator();
    while (rows.next()) |ref| {
        path.clearRetainingCapacity();
        var cursor = ref.*;
        const root: ?usize = while (true) {
            const visit = try linked.getOrPut(gpa, cursor);
            if (visit.found_existing) break visit.value_ptr.*;
            visit.value_ptr.* = null;
            const parent = visualParent(state, cursor) orelse break null;
            try path.append(gpa, cursor);
            cursor = parent;
        };
        var parent = root orelse continue;
        while (path.pop()) |child| {
            const index = targets.items.len;
            try targets.append(gpa, .{ .ref = child, .parent = parent, .member = state.selectionMember(child).? });
            linked.getPtr(child).?.* = index;
            parent = index;
        }
    }
}

fn drainBulk(state: *State, effects: *Effects) void {
    const batch = state.multi.current();
    while (batch.remaining > 0) {
        if (state.left or state.holdsHost()) return;
        const target = &batch.targets.items[batch.remaining - 1];
        if (!target.retry and batch.retrying) {
            state.multi.finish(true);
            continue;
        }
        if (batch.operation == .archive and target.child_failed) {
            state.multi.finish(false);
            continue;
        }
        if (batch.operation == .stop and !target.member.can_stop) {
            state.multi.finish(true);
            continue;
        }
        const before = effects.len;
        const notice = state.notice;
        switch (batch.operation) {
            .archive => {
                const member = state.selectionMember(target.ref) orelse {
                    ArchiveBlock.report(.changed, state);
                    state.multi.finish(false);
                    continue;
                };
                _ = archiveSession(state, .{ .reference = target.ref }, member.archive, effects);
            },
            .pin, .unpin => pinIntent(state, .{ .reference = target.ref, .pinned = batch.operation == .pin }, effects),
            .stop => stopKey(state, .{ .reference = target.ref, .can_stop = true, .work = target.member.work }, effects),
        }
        if (effects.len == before) {
            state.multi.finish(false);
            continue;
        }
        if (batch.failed) state.notice = notice;
        state.requests[state.request_count - 1].bulk = true;
        batch.pending = true;
        return;
    }
}

pub const MarkOrder = struct {
    refs: []const Reference,
    anchor: ?Reference,

    fn matches(self: MarkOrder, anchor: Reference, end: Reference, rows: []const Reference) bool {
        if (!std.meta.eql(self.anchor orelse end, anchor)) return false;
        for (self.refs, 0..) |first, i| {
            if (std.meta.eql(first, rows[0])) return std.mem.startsWith(u8, std.mem.sliceAsBytes(self.refs[i..]), std.mem.sliceAsBytes(rows));
        }
        return false;
    }
};

fn markRow(gpa: Allocator, state: *State, ref: Reference, range: ?struct { from: Selection, drawn: ?*const MarkOrder = null }) !void {
    if (!state.markable()) return;
    const to = position(state, ref) orelse return;
    const order = state.ordered_refs.items;
    if (!std.meta.eql(order[to], ref)) return;
    if (range) |extend| {
        const anchor = state.multi.rangeAnchor(extend.from) orelse ref;
        const start = position(state, anchor) orelse to;
        const rows = order[@min(start, to) .. @max(start, to) + 1];
        if (extend.drawn) |drawn| {
            if (!std.meta.eql(order[start], anchor) or !drawn.matches(anchor, ref, rows)) return;
        }
        try pruneMarks(gpa, state, .range);
        state.multi.anchor = order[start];
        for (rows) |row| {
            const entry = try state.multi.marked.getOrPut(gpa, row);
            if (!entry.found_existing) entry.value_ptr.* = .{ .range = true };
        }
    } else {
        var values = state.multi.marked.valueIterator();
        while (values.next()) |value| value.range = false;
        if (state.multi.marked.contains(ref)) state.multi.remove(ref) else {
            try state.multi.marked.put(gpa, ref, .{});
            state.multi.anchor = ref;
        }
    }
    state.multi.selection.retryable = false;
    selectCursor(state, .{ .row = ref });
}

const ListTop = struct {
    reference: Reference,
    heading: bool,
    archive_seq: ?u64 = null,
};

pub const Snapshot = struct {
    archive: ArchiveFilter = .active,
    selected: Selection = .new_session,
    folds: []const Fold = &.{},
    top: ?ListTop = null,
    band: Slice = .head,

    pub fn valid(self: Snapshot) bool {
        const id = @import("session_id.zig");
        if (self.archive == .all or self.folds.len > max_rows) return false;
        if (self.selected == .session and !id.valid(&self.selected.session)) return false;
        if (self.top) |top| {
            if (!id.valid(&top.reference)) return false;
            if (top.archive_seq) |seq| if (self.archive != .archived or seq == 0 or seq > std.math.maxInt(i64)) return false;
        }
        for (self.folds, 0..) |choice, at| {
            if (!id.valid(&choice.reference)) return false;
            for (self.folds[0..at]) |previous| if (std.mem.eql(u8, &previous.reference, &choice.reference)) return false;
        }
        return true;
    }
};

pub fn saveView(state: *const State, first: usize) Snapshot {
    var saved: Snapshot = .{
        .archive = state.archive,
        .selected = state.restoring_selection orelse state.cursor.selected,
        .folds = state.folded.items,
        .band = if (state.archive == .active) state.band else .head,
        .top = state.restoring_top orelse state.drawn_top,
    };
    if (saved.top != null or state.searchPresentation() != null) return saved;
    saved.top = listTop(state, first);
    return saved;
}

fn listTop(state: *const State, first: usize) ?ListTop {
    const at = Lines.rowsBefore(state, first);
    if (at == state.order.items.len) return null;
    const row = &state.rows.items[state.order.items[at]];
    return .{
        .reference = row.reference,
        .heading = Lines.lineOf(state, at) != first,
        .archive_seq = if (state.archive == .archived) row.archive_seq else null,
    };
}

pub fn rememberTop(state: *State, first: usize) void {
    if (state.searchPresentation() == null) state.drawn_top = listTop(state, first);
}

pub fn restore(state: *State, saved: Snapshot) error{OutOfMemory}!void {
    if (!saved.valid()) return;
    try state.folded.ensure(saved.folds.len);
    state.folded.items.len = saved.folds.len;
    @memcpy(state.folded.items, saved.folds);
    state.pending_wheel = null;
    state.viewport = null;
    state.archive = saved.archive;
    state.band = saved.band;
    state.restoring_selection = saved.selected;
    state.restoring_top = saved.top;
}

fn reconcileView(state: *State, complete: bool) void {
    if (state.restoring_top) |top| {
        if (position(state, top.reference) != null) {
            state.viewport = if (state.showsArchived())
                .{ .archived = .{ .first = top.reference, .last = top.reference } }
            else
                .{ .active = .{ .anchor = top.reference, .before = 0, .after = 0 } };
        } else if (complete) state.restoring_top = null;
    }
    const selected = state.restoring_selection orelse return;
    if (selected != .session) {
        state.cursor.selected = selected;
    } else if (position(state, selected.session)) |at| {
        selectCursor(state, .{ .row = state.rows.items[state.order.items[at]].reference });
    } else if (!complete) return;
    state.restoring_selection = null;
    state.presentation_revision +%= 1;
}

fn topLine(state: *const State, top: ListTop) ?u32 {
    const at = position(state, top.reference) orelse return null;
    const line = Lines.lineOf(state, at);
    const heading = top.heading and (if (at == 0) line != 0 else Lines.lineOf(state, at - 1) + 1 < line);
    return @intCast(line - @intFromBool(heading));
}

pub fn takeRestoredTop(state: *State) ?u32 {
    const top = state.restoring_top orelse return null;
    if (state.searchPresentation() != null or !state.walk.listed) return null;
    const line = topLine(state, top) orelse return null;
    if (state.archived.inflight == null and state.walk.phase == .idle) state.restoring_top = null;
    return line;
}

pub fn wheelTop(state: *const State) ?u32 {
    if (state.viewport == null and state.pending_wheel == null) return null;
    if (state.searchPresentation() != null) return null;
    return topLine(state, state.drawn_top orelse return null);
}

pub const State = struct {
    multi: *Multi = undefined,

    home: []const u8,

    now_ms: u64 = 0,

    login_at: ?u64 = null,

    archive: ArchiveFilter = .active,
    search: ?*@import("overview_search.zig").Search = null,

    rows: Vec(Row) = .{},
    archived: ArchivedWindow = .{},
    viewport: ?Viewport = null,
    pending_wheel: ?PendingWheel = null,

    by_reference: Vec(Keyed) = .{},

    order: Vec(u32) = .{},

    summary: Summary = .{},

    cursor: Cursor = .{},
    restoring_selection: ?Selection = null,
    restoring_top: ?ListTop = null,
    drawn_top: ?ListTop = null,

    conversing: ?Reference = null,
    resident_visit: u64 = 0,
    opening: Opening = .idle,
    destinations: visits.Visits = .{},
    band: Slice = .head,
    older: bool = false,
    newer: bool = false,
    chat_owed: ?@FieldType(host_link.Effect, "reread") = null,
    read_instance: ?[16]u8 = null,
    notice: ?Notice = null,
    remember_chat_departure_failure: ?RememberChatFailure = null,

    requests: [max_requests]Request = undefined,
    request_count: usize = 0,
    request_serial: u64 = 0,

    left: bool = false,

    host: ?Host = null,

    memory: ?Memory = null,

    upgrade: session_upgrade.Upgrade = .{},

    default: ?Default = null,
    prospect_kept: bool = false,
    defaults_written: ?bool = null,

    size: Size = .{},
    card: bool = false,
    pending_footer: bool = false,
    held_origin: ?Origin = null,
    publishing_chat: bool = false,
    sidebar: ?[4]u64 = null,
    list_focused: bool = false,
    startup: Startup = .{},

    models: Models = .{},

    walk: Walk = .{},
    full_restarts: u32 = 0,
    link: host_link.State = .{},
    facts_due_ms: u64 = 0,

    seen: Vec(Seen) = .{},

    unsettled: usize = 0,
    statuses_shown: bool = false,

    status_changes: u64 = 0,

    presentation_revision: u64 = 0,
    tree_presentation: ?u64 = null,

    arrivals: Vec(Seen) = .{},

    sort_keys: Vec(SortKey) = .{},
    nodes: Vec(Node) = .{},
    scratch: Vec(u32) = .{},
    folded: Vec(Fold) = .{},
    pin_end: usize = 0,
    ordered_refs: Vec(Reference) = .{},
    full_order: Vec(u32) = .{},
    last_question: ?Reference = null,
    pointer_over: bool = false,
    key_until_ms: u64 = 0,
    carry: Carry = .{},
    releasing: bool = false,

    fn conversingWith(self: *const State, ref: Reference) bool {
        return std.meta.eql(self.conversing, @as(?Reference, ref));
    }

    fn displayedChat(self: *const State) ?Reference {
        const origin = self.held_origin orelse return self.conversing;
        return switch (origin) {
            .chat => |ref| ref,
            .prospect, .list => null,
        };
    }

    pub fn showsMarks(self: *const State) bool {
        return !self.publishing_chat and self.hasMarks();
    }

    pub fn marked(self: *const State, ref: Reference) bool {
        return self.multi.marked.contains(ref);
    }

    fn listedIndex(self: *const State, ref: Reference) ?u32 {
        const index = lookup(self.by_reference.items, ref) orelse return null;
        return if (self.rows.items[index].listed) index else null;
    }

    fn selectionMember(self: *const State, ref: Reference) ?Multi.Member {
        if (self.listedIndex(ref)) |index| {
            const row = &self.rows.items[index];
            return if (row.active()) .of(row) else null;
        }
        return (self.multi.roster.get(ref) orelse return null).member;
    }

    pub fn wheelSource(self: *const State) WheelSource {
        if (self.searchPresentation()) |search| return .{ .search = search.generation };
        return if (self.showsArchived()) .archived else .active;
    }

    pub fn cancelPendingPosition(self: *State) void {
        self.pending_wheel = null;
        self.restoring_selection = null;
        self.restoring_top = null;
    }

    pub fn queueWheel(self: *State, source: WheelSource) bool {
        if (!std.meta.eql(source, self.wheelSource())) return false;
        self.cancelPendingPosition();
        self.pending_wheel = .queued;
        return true;
    }

    pub fn keepWheel(self: *State, source: WheelSource) bool {
        const pending = self.pending_wheel orelse return false;
        if (pending != .queued) return false;
        if (std.meta.eql(source, self.wheelSource())) return true;
        self.pending_wheel = null;
        return false;
    }

    pub fn takeWheel(self: *State) ?Wheel {
        const pending = self.pending_wheel orelse return null;
        if (pending == .queued) return null;
        const wheel = pending.applied;
        if (wheel == .chats and wheel.chats.rows == .active and self.walk.phase != .idle) return null;
        self.pending_wheel = null;
        return wheel;
    }

    pub fn searchAction(self: *State, allocator: Allocator, change: @import("overview_search.zig").Event) @import("overview_search.zig").Effect {
        const search = self.search orelse return .{};
        const effect = search.stepWithAllocator(allocator, change);
        if (change == .close or effect.follow) self.cancelPendingPosition();
        return effect;
    }

    fn searchPresentation(self: *const State) ?@import("overview_search.zig").Presentation {
        return if (self.search) |search| search.presentation() else null;
    }

    pub fn markable(self: *const State) bool {
        return self.archive == .active and self.searchPresentation() == null;
    }

    pub fn drawnMarkOrder(self: *const State, arena: Allocator) !?*const MarkOrder {
        if (!self.markable()) return null;
        const drawn = try arena.create(MarkOrder);
        drawn.* = .{
            .refs = try arena.dupe(Reference, self.ordered_refs.items),
            .anchor = if (self.publishing_chat) self.displayedChat() else self.multi.rangeAnchor(self.cursor.selected),
        };
        return drawn;
    }

    pub fn hasMarks(self: *const State) bool {
        return self.multi.marked.count() != 0 and self.markable();
    }

    fn pinOperation(self: *const State) Multi.Operation {
        var refs = self.multi.marked.keyIterator();
        while (refs.next()) |ref| if (!(self.selectionMember(ref.*) orelse return .pin).pinned) return .pin;
        return if (self.hasMarks()) .unpin else .pin;
    }

    pub const Options = struct {
        home: []const u8,
        login_at: ?u64 = null,
        default: ?Default = null,
    };

    pub fn stepOpening(self: *State, change: Opening.Change, facts: Opening.Facts) Opening.Decision {
        if (change == .request) {
            self.cancelPendingPosition();
            const goal = change.request;
            if (facts.current) |chat| if (std.mem.eql(u8, &chat, &goal.reference)) {
                if (goal.landing) |landing| self.destinations.request(landing);
                const hold = !facts.switching and facts.presented != .none and goal.landing != null and goal.landing.? == .match;
                return .{ .selection = .{
                    .visit = self.destinations.accept(chat),
                    .hold = if (hold) .chat else .none,
                    .bind = true,
                } };
            };
        }
        var decision = self.opening.step(change, facts);
        switch (decision.search) {
            .keep => {},
            .abandon => self.destinations.request(null),
            .land => |target| self.destinations.request(target),
        }
        if ((change == .request and !facts.attached) or decision.action == .recover) {
            const hold = !facts.switching and facts.presented == .list;
            if (hold or facts.switching) decision.selection = .{
                .visit = self.destinations.accept(if (decision.action == .recover) decision.action.recover else change.request.reference),
                .hold = if (hold) .list else .none,
            };
        }
        return decision;
    }

    pub fn retryVisit(self: *State, held: visits.Handoff.View) ?Opening.SelectionEffect {
        const previous = held.visit orelse return null;
        return .{ .visit = self.destinations.retry(previous), .bind = true };
    }

    pub fn bindVisit(self: *const State, visit: visits.Visit, actual: []const u8, switching: bool) ?Opening.Placement {
        const binding = self.destinations.bind(visit, actual) orelse return null;
        const focus = visit.requestedFocus();
        return .{ .binding = binding, .reveal = visit.activity(), .focus = if (focus == .chat and switching) null else focus };
    }

    pub fn attachedVisit(self: *State, reference: Reference, held: ?visits.Handoff.View) ?Opening.Placement {
        const active = if (held) |pending| pending.visit else null;
        const visit = active orelse self.destinations.accept(reference);
        if (active == null and visit.activity() == null) return null;
        var placed = self.bindVisit(visit, &reference, held != null) orelse return null;
        if (placed.reveal != null) placed.clear_return = self.opening.step(.search_landed, .{}).clear_return;
        return placed;
    }

    pub fn modelRefreshOpportunity(self: *State, now: i128, ordinary_queued: bool) ?Refresh.Work {
        return switch (self.models.refresh.opportunity(now, ordinary_queued)) {
            .work => |work| work,
            .none, .expired => null,
        };
    }

    pub fn init(self: *State, storage: *Storage, options: Options) void {
        self.* = .{ .multi = &storage.multi, .home = options.home, .login_at = options.login_at, .default = options.default };
        inline for (@typeInfo(Storage).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "multi") or std.mem.eql(u8, name, "expanded")) continue;
            const list = if (comptime std.mem.eql(u8, name, "pending")) &self.walk.pending else &@field(self, name);
            list.* = .over(&@field(storage, name));
        }
    }

    fn rowStorage(self: *const State) *Storage {
        return @alignCast(@fieldParentPtr("multi", self.multi));
    }

    fn appendRow(self: *State, gpa: Allocator, target: enum { current, pending }, row: Row) error{OutOfMemory}!void {
        const rows = switch (target) {
            .current => &self.rows,
            .pending => &self.walk.pending,
        };
        if (rows.items.len == rows.capacity and rows.capacity < row_capacity) {
            const bytes = gpa.rawAlloc(@sizeOf(ExpandedRows), .of(ExpandedRows), @returnAddress()) orelse return error.OutOfMemory;
            const expanded: *ExpandedRows = @ptrCast(@alignCast(bytes));
            self.rowStorage().expanded = expanded;
            self.rows.moveTo(&expanded.rows);
            self.walk.pending.moveTo(&expanded.pending);
        }
        try rows.append(row);
    }

    fn stageRow(self: *State, gpa: Allocator, row: Row, window: Window) error{OutOfMemory}!void {
        const full = !self.walk.phase.walking.since;
        if (full and row.active() and !window.kept.holds(&row)) switch (window.side(&row)) {
            .above => {
                self.walk.seen_above += 1;
                return;
            },
            .below => {
                self.walk.seen_below += 1;
                return;
            },
            .inside => {},
        };
        try self.appendRow(gpa, .pending, row);
        if (!row.active()) return;
        const dropped = trimActive(&self.walk.pending.items, window);
        self.walk.seen_above += @intFromBool(dropped.above);
        self.walk.seen_below += @intFromBool(dropped.below);
    }

    fn releaseRows(self: *State, gpa: Allocator) void {
        const owner = self.rowStorage();
        const expanded = owner.expanded orelse return;
        if (self.rows.items.len > small_rows / 2 or self.multi.roster.count() > small_rows / 2) return;
        std.debug.assert(self.walk.pending.items.len == 0);
        self.rows.moveTo(&owner.rows);
        self.walk.pending = .over(&owner.pending);
        owner.expanded = null;
        gpa.destroy(expanded);
    }

    pub fn followsDefaults(self: *const State) bool {
        return self.default == null or !self.default.?.is_confirmed;
    }

    pub fn nextStart(self: *const State) ?Default {
        return self.default;
    }
    pub fn find(self: *const State, ref: Reference) ?*const Row {
        const at = lookup(self.by_reference.items, ref) orelse return null;
        return &self.rows.items[at];
    }

    pub fn workOf(_: *const State, row: *const Row) session_work.Work {
        return row.work();
    }

    pub fn lineOf(_: *const State, row: *const Row) ?[]const u8 {
        return if (row.line == .read) row.line.read.slice() else null;
    }

    pub fn listedOnce(self: *const State) bool {
        return self.walk.listed;
    }

    pub fn admitListBatch(self: *State, effects: *Effects) bool {
        if (!self.walk.discarding()) return true;
        _ = self.walked(.discarded, effects);
        return false;
    }

    fn walked(self: *State, event: WalkEvent, effects: *Effects) WalkEffect {
        if (self.multi.staged.count() != 0) self.multi.staged.clearRetainingCapacity();
        if (self.walk.shown != 0) self.presentation_revision +%= 1;
        const effect = self.walk.apply(event);
        if (effect.became_stale) self.presentation_revision +%= 1;
        if (effect.ended) |ended| self.linked(if (ended.read) .{ .read_done = ended.ticket } else .{ .read_failed = ended.ticket }, effects);
        return effect;
    }

    fn askModels(self: *State, effects: *Effects, mode: model_list.Read) void {
        if (self.left or self.holdsHost()) return;
        if (self.models.ask(mode)) effects.add(.{ .list_models = mode });
    }

    fn linked(self: *State, event: host_link.Event, effects: *Effects) void {
        var out: host_link.Effects = .{};
        const active = if (self.walk.phase == .walking) self.walk.phase.walking.ticket else null;
        const before = self.link.instance;
        host_link.update(&self.link, event, self.now_ms, active, &out);
        if (!std.meta.eql(before, self.link.instance)) if (self.link.instance) |instance| self.observeInstance(instance, effects);
        if (active) |ticket| if (!self.walk.discarding() and !host_link.admits(&self.link, ticket)) {
            _ = self.walked(.host_changed, effects);
        };
        for (out.slice()) |effect| switch (effect) {
            .reread => |read| switch (read.target) {
                .list => if (self.walked(.{ .start = read.ticket }, effects).start) |list| {
                    effects.add(.{ .list = list });
                },
                .chat => self.chat_owed = read,
                .command => unreachable,
            },
            .read_host => |ticket| effects.add(.{ .read_host = ticket }),
            else => effects.add(.{ .link = effect }),
        };
    }

    fn observeInstance(self: *State, instance: [16]u8, effects: *Effects) void {
        if (self.read_instance) |known| if (!std.mem.eql(u8, &known, &instance)) {
            _ = self.walked(.host_changed, effects);
            self.archived.restart();
        };
        self.read_instance = instance;
    }

    pub fn interest(self: *const State) host_link.Interest {
        var wanted: host_link.Interest = .{ .list = !self.left };
        if (!self.left) if (self.conversing) |chat| wanted.addChat(chat);
        return wanted;
    }

    pub const ChatConnection = struct {
        instance: ?[16]u8 = null,
        pacing: ChatReads = .own,
        upgrading: @import("session_upgrade.zig").Upgrade = .{},
    };

    pub fn chatConnection(self: *const State, reference: ?Reference) ChatConnection {
        return .{
            .instance = self.read_instance,
            .pacing = if (reference != null and std.meta.eql(reference, self.conversing)) self.chatReads() else .own,
            .upgrading = self.upgradeFacts(),
        };
    }

    pub fn chatReads(self: *const State) ChatReads {
        if (self.left or self.conversing == null) return .own;
        if (self.owedRead() != null) return .owed;
        return if (host_link.reads(&self.link)) .linked else .own;
    }

    pub fn takeChatRead(self: *State) ?ChatRead {
        defer self.chat_owed = null;
        return self.owedRead();
    }

    fn owedRead(self: *const State) ?ChatRead {
        if (self.left) return null;
        const owed = self.chat_owed orelse return null;
        if (!host_link.admits(&self.link, owed.ticket)) return null;
        const open = self.conversing orelse return null;
        if (!std.mem.eql(u8, &owed.target.chat, &open)) return null;
        return .{ .chat = open, .ticket = owed.ticket, .instance = owed.instance };
    }

    fn started(self: *State, event: StartupEvent) void {
        if (self.startup.apply(event)) self.presentation_revision +%= 1;
    }

    pub fn listSoon(self: *State, effects: *Effects) void {
        self.linked(.{ .changed = .list }, effects);
    }

    pub fn admitHostRead(self: *State, asked: ?host_link.Ticket) union(enum) { stale, apply: ?host_link.Ticket } {
        const ticket = asked orelse return .{ .apply = null };
        return switch (host_link.takeHostRead(&self.link, ticket)) {
            .stale => .stale,
            .refresh => .{ .apply = null },
            .probe => .{ .apply = ticket },
        };
    }

    pub fn hostLost(self: *State, effects: *Effects) void {
        self.linked(.lost, effects);
    }

    pub fn wakeAt(self: *const State) ?u64 {
        var at = self.ownWakeAt();
        if (self.archived.retry) |retry| at = @min(at orelse retry.at_ms, retry.at_ms);
        if (host_link.deadline(&self.link)) |due| at = @min(at orelse due, due);
        if (!self.left) at = @min(at orelse self.facts_due_ms, self.facts_due_ms);
        return at;
    }

    fn ownWakeAt(self: *const State) ?u64 {
        var at: ?u64 = null;
        if (self.key_until_ms > self.now_ms) at = @min(at orelse self.key_until_ms, self.key_until_ms);
        for (self.rows.items) |*row| {
            if (!row.listed) continue;
            if (row.flash_until_ms > self.now_ms) at = @min(at orelse row.flash_until_ms, row.flash_until_ms);
            if (row.archive_state == .archived) continue;
            const work = (&row.state);
            if (work.* == .retrying) at = @min(at orelse work.retrying.due_at_ms, work.retrying.due_at_ms);
        }
        if (band(self)) |trouble| if (trouble.resets_at) |resets| {
            at = @min(at orelse resets *| 1000, resets *| 1000);
        };
        return at;
    }

    pub fn upgrading(self: *const State) bool {
        return self.upgrade.going();
    }

    pub fn hasLeft(self: *const State) bool {
        return self.left;
    }

    pub fn revision(self: *const State) u64 {
        return self.presentation_revision;
    }

    pub fn defaultsWritten(self: *const State) ?bool {
        return self.defaults_written;
    }

    pub fn upgradeFacts(self: *const State) session_upgrade.Upgrade {
        return self.upgrade;
    }

    pub fn upgradeRun(self: *const State) ?upgrade_status.Run {
        return self.upgrade.run;
    }

    pub fn availableUpgrade(self: *const State) ?upgrade_status.Version {
        return self.upgrade.release.offer();
    }

    pub fn release(self: *const State) upgrade_status.Release {
        return self.upgrade.release;
    }

    pub fn upgradeBlocks(self: *const State) bool {
        return self.upgrade.after == .blocked;
    }

    pub fn selection(self: *const State) Selection {
        return self.cursor.selected;
    }

    pub fn rosterUsage(self: *const State) @import("process_memory.zig").Roster {
        return .{
            .count = self.multi.roster.count(),
            .capacity = self.multi.roster.capacity(),
            .rows = @intCast(self.rows.items.len),
            .row_capacity = @intCast(self.rows.capacity),
        };
    }

    pub fn memoryShown(self: *const State) ?Memory {
        return self.memory;
    }

    pub fn served(self: *const State) ?@FieldType(Host, "served") {
        return if (self.host) |host| host.served else null;
    }

    pub fn needsYou(self: *const State) @FieldType(Counts, "needs_you") {
        return self.summary.counts.needs_you;
    }

    pub fn showsArchived(self: *const State) bool {
        return self.archive == .archived;
    }

    pub fn carrying(self: *const State) bool {
        return self.carry.pressed != null;
    }

    pub fn holdsRequests(self: *const State) bool {
        for (self.requests[0..self.request_count]) |*held| if (held.status.held()) return true;
        return self.multi.busy();
    }

    pub fn relaunchHeld(self: *State, held: upgrade_status.Held) state_marks.Say {
        self.upgrade.relaunch_held = held;
        return .attention(held.words());
    }

    pub fn relaunchFailed(self: *State, err: anyerror) state_marks.Say {
        self.say(.attention, "Restart failed. Copy drafts before exit. ({s})", .{@errorName(err)});
        return self.notice.?.said();
    }

    pub fn noticeShown(self: *const State) ?Notice {
        return self.notice;
    }

    pub fn drawsCard(self: *const State) bool {
        return self.card;
    }

    pub fn defaultChoice(self: *const State) ?Default {
        return self.default;
    }

    pub fn sidebarDays(self: *const State, comptime calendar: fn (u64) [4]u64) [4]u64 {
        const second = self.now_ms / 1000;
        if (self.sidebar) |days| {
            if (days[1] <= second and second < days[0]) return days;
        }
        return calendar(second);
    }

    pub fn pointerOver(self: *const State) bool {
        return self.pointer_over;
    }

    pub fn pointerLeft(self: *const State, list_visible: bool, on_main: bool) bool {
        return self.pointer_over and (!list_visible or !on_main);
    }

    pub fn holdsHost(self: *const State) bool {
        return self.upgrade.held();
    }

    fn selectedRow(self: *const State) ?*const Row {
        if (self.cursor.selected != .session) return null;
        const index = lookup(self.by_reference.items, self.cursor.selected.session) orelse return null;
        return if (index < self.nodes.items.len and self.nodes.items[index].included) &self.rows.items[index] else null;
    }

    pub fn initialPresentation(self: *const State, list_visible: bool) Startup.Initial {
        return self.startup.initial(list_visible);
    }

    pub fn hidesOverview(self: *const State) bool {
        return self.startup.hides();
    }

    pub fn launchPhase(self: *const State) Startup.Launch {
        return self.startup.launch;
    }

    fn openStop(self: *const State, ref: Reference) ?*const Request {
        for (self.requests[0..self.request_count]) |*held| {
            if (held.kind == .stop and std.mem.eql(u8, &held.session.?, &ref) and held.status.held()) return held;
        }
        return null;
    }

    fn stopOverlays(self: *const State, ref: Reference) bool {
        const held = self.openStop(ref) orelse return false;
        return held.status != .not_sent and held.stop_overlay;
    }

    fn pendingOrigin(self: *const State, origin: RequestOrigin) ?usize {
        for (self.requests[0..self.request_count], 0..) |*held, at| {
            if (held.status != .pending) continue;
            if (std.meta.eql(held.origin orelse continue, origin)) return at;
        }
        return null;
    }

    fn pendingAction(self: *const State, stop: ActionStop) ?usize {
        for (self.requests[0..self.request_count], 0..) |*held, at| {
            if (held.kind == .stop_action and held.status == .pending and held.action == stop.action and std.mem.eql(u8, &held.session.?, &stop.reference)) return at;
        }
        return null;
    }

    fn request(self: *State, kind: RequestKind, ref: Reference) ?RequestOrigin {
        if (self.request_count == max_requests) {
            self.say(.attention, "Busy; try again shortly.", .{});
            return null;
        }
        self.request_serial += 1;
        const origin: RequestOrigin = .{ .serial = self.request_serial, .instance = self.read_instance, .visit = self.resident_visit };
        self.requests[self.request_count] = .{ .kind = kind, .session = ref, .origin = origin };
        self.request_count += 1;
        return origin;
    }

    fn answer(self: *State, at: usize, status: @FieldType(Request, "status"), text: []const u8) void {
        if (self.requests[at].bulk) self.multi.finish(status == .done or status == .accepted);
        if (!status.held() and !self.left) {
            std.mem.copyForwards(Request, self.requests[at .. self.request_count - 1], self.requests[at + 1 .. self.request_count]);
            self.request_count -= 1;
            return;
        }
        const held = &self.requests[at];
        held.status = status;
        const end = utf8_validation.scalarStart(text, @min(text.len, held.text.bytes.len));
        held.text.set(text[0..end]) catch unreachable;
    }

    fn reportHold(self: *State, held: *const Request) void {
        const operation = switch (held.kind) {
            .stop_action => "tool stop",
            .unarchive => "restore",
            else => @tagName(held.kind),
        };
        const status = switch (held.status) {
            .pending => "pending",
            .not_sent => "not sent",
            .unknown => "unconfirmed",
            else => unreachable,
        };
        self.say(.attention, "{s} {s} {s} · details on exit", .{ &held.session.?, operation, status });
    }

    fn answerMutation(self: *State, at: usize, outcome: MutationOutcome) void {
        const held = &self.requests[at];
        switch (outcome) {
            .completed => self.answer(at, .done, ""),
            .accepted => |handle| self.answer(at, .accepted, handle),
            .failed => |code| {
                const ref = &held.session.?;
                switch (held.kind) {
                    .pin, .unpin => self.say(.attention, "{s} not {s}: {s}", .{ ref, if (held.kind == .pin) "pinned" else "unpinned", code }),
                    .archive, .unarchive => self.say(.attention, "{s} not {s}: {s}", .{ ref, if (held.kind == .archive) "archived" else "restored", code }),
                    .stop => self.say(.attention, "{s} not stopped: {s}", .{ ref, code }),
                    .stop_action => self.say(.attention, "{s} tool not stopped: {s}", .{ ref, code }),
                    .configure, .send => unreachable,
                }
                self.answer(at, .failed, code);
            },
            .not_sent, .unconfirmed => |handle| {
                self.answer(at, if (outcome == .not_sent) .not_sent else .unknown, handle);
                self.reportHold(held);
            },
        }
    }

    fn observe(self: *State, gpa: Allocator, read: Observed) error{OutOfMemory}!void {
        if (!self.accepts(read.read_version)) return;
        if (self.conversing) |open| if (std.mem.eql(u8, &open, &read.reference)) {
            var at = lookup(self.by_reference.items, read.reference);
            if (at == null) {
                at = @intCast(self.rows.items.len);
                try self.appendRow(gpa, .current, .{
                    .reference = read.reference,
                    .listed = false,
                    .label = null,
                    .state = .{ .idle = .{ .since = 0 } },
                    .turn = null,
                    .first_action = null,
                    .first = null,
                    .from_person_at = null,
                });
                try reindex(self);
            }
            const row = &self.rows.items[at.?];
            const before = RowPresentation.of(self, row);
            settleRow(self, row, .{ .read_version = read.read_version, .work = read.work });
            const after = RowPresentation.of(self, row);
            if (position(self, row.reference) != null and !before.eql(&after)) self.presentation_revision +%= 1;
            try arrange(self);
        };
        if (!read.opening or session_work.attention(read.work) == null) return;
        _ = attention.observe(&(try self.record(read.reference)).acknowledged, read.work);
    }

    fn accepts(self: *const State, version: Token) bool {
        const instance = self.read_instance orelse return false;
        return std.mem.eql(u8, &instance, &version.instance);
    }

    fn readListed(self: *State, ref: Reference, work: session_work.Work, opening: bool) error{OutOfMemory}!void {
        if (self.entryOf(ref)) |entry| {
            const now: attention.Reading = .of(work, entry.acknowledged);
            const status = attention.Status.next(entry.status, entry.listed, now, opening);
            const later = status == entry.status and if (entry.listed) |was| now.after(was) else false;
            self.want(entry, status, later);
            entry.listed = now;
            entry.listed_ms = self.now_ms;
            return;
        }
        const now: attention.Reading = .of(work, null);
        try self.arrivals.append(.{ .key = referenceKey(ref), .listed_ms = self.now_ms, .listed = now, .status = attention.Status.next(null, null, now, opening) });
    }

    fn settleArrivals(self: *State) error{OutOfMemory}!void {
        const arrivals = self.arrivals.items;
        if (arrivals.len == 0) return;
        defer self.arrivals.items.len = 0;
        std.mem.sortUnstable(Seen, arrivals, {}, struct {
            fn less(_: void, a: Seen, b: Seen) bool {
                return a.key < b.key;
            }
        }.less);
        self.forgetSeen(arrivals.len);
        const old = self.seen.items.len;
        try self.seen.ensure(old + arrivals.len);
        for (arrivals) |arrival| self.unsettled += @intFromBool(!arrival.settled());
        self.status_changes +%= 1;
        self.seen.items.len = old + arrivals.len;
        const seen = self.seen.items;
        var from = old;
        var next = arrivals.len;
        var to = seen.len;
        while (next != 0) {
            to -= 1;
            if (from != 0 and seen[from - 1].key > arrivals[next - 1].key) {
                from -= 1;
                seen[to] = seen[from];
            } else {
                next -= 1;
                seen[to] = arrivals[next];
            }
        }
    }

    fn record(self: *State, ref: Reference) error{OutOfMemory}!*Seen {
        if (self.entryOf(ref)) |entry| return entry;
        const key = referenceKey(ref);
        self.forgetSeen(1);
        const at = self.seenAt(key);
        try self.seen.ensure(self.seen.items.len + 1);
        self.seen.insertAssumeCapacity(at, .{ .key = key });
        return &self.seen.items[at];
    }

    fn forgetSeen(self: *State, room: usize) void {
        self.forget(.cleared, (self.seen.items.len + room) -| max_seen);
        self.forget(.unheld, (self.seen.items.len + room) -| self.seen.capacity);
    }

    const Forgettable = enum { cleared, unheld };

    fn forget(self: *State, comptime kind: Forgettable, count: usize) void {
        if (count == 0) return;
        var low: u64 = 0;
        var high: u64 = std.math.maxInt(u64);
        while (low < high) {
            const middle = low + (high - low) / 2 + 1;
            if (self.forgettable(kind, middle) <= count) low = middle else high = middle - 1;
        }
        var at_cutoff = count - self.forgettable(kind, low);
        var kept: usize = 0;
        for (self.seen.items) |entry| {
            const leaves = self.canForget(kind, &entry) and (entry.listed_ms < low or (entry.listed_ms == low and at_cutoff != 0));
            if (leaves) {
                if (entry.listed_ms == low) at_cutoff -= 1;
                self.unsettled -= @intFromBool(!entry.settled());
                continue;
            }
            self.seen.items[kept] = entry;
            kept += 1;
        }
        self.seen.items.len = kept;
    }

    fn forgettable(self: *const State, comptime kind: Forgettable, before: u64) usize {
        var count: usize = 0;
        for (self.seen.items) |*entry| count += @intFromBool(entry.listed_ms < before and self.canForget(kind, entry));
        return count;
    }

    fn canForget(self: *const State, comptime kind: Forgettable, entry: *const Seen) bool {
        if (entry.status != null or lookupKey(self.by_reference.items, entry.key) != null) return false;
        return kind == .unheld or entry.delivered == .none;
    }

    fn entryOf(self: *State, ref: Reference) ?*Seen {
        const key = referenceKey(ref);
        const at = self.seenAt(key);
        return if (at < self.seen.items.len and self.seen.items[at].key == key) &self.seen.items[at] else null;
    }

    fn seenAt(self: *const State, key: u64) usize {
        const seen = self.seen.items;
        var low: usize = 0;
        var high = seen.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (seen[middle].key < key) low = middle + 1 else high = middle;
        }
        return low;
    }

    fn want(self: *State, entry: *Seen, status: ?attention.Status, again: bool) void {
        if (entry.status == status and !again) return;
        const was = entry.settled();
        entry.status = status;
        entry.version +%= 1;
        self.status_changes +%= 1;
        const now = status == null and entry.delivered == .none;
        if (was and !now) self.unsettled += 1;
        if (!was and now) self.unsettled -= 1;
    }

    pub fn statusesSettled(self: *const State) bool {
        return self.unsettled == 0;
    }

    pub fn statusesOwed(self: *const State) bool {
        return self.unsettled != 0 or self.statuses_shown;
    }

    pub fn statusesShown(self: *const State) bool {
        return self.statuses_shown;
    }

    pub fn statusesDue(self: *const State) bool {
        return !self.left and self.statusesOwed();
    }

    pub fn statusWork(self: *const State, notifies: bool) StatusWork {
        if (!self.statusesDue()) return .none;
        if (notifies) return .send;
        return if (self.statuses_shown) .clear else .forget;
    }

    pub const StatusWork = enum { none, clear, forget, send };

    pub fn unsettledStatuses(self: *const State) Unsettled {
        return .{ .state = self, .left = self.unsettled };
    }

    pub const Unsettled = struct {
        state: *const State,
        at: usize = 0,
        left: usize,

        pub fn next(self: *Unsettled) ?StatusRecord {
            if (self.left == 0) return null;
            const seen = self.state.seen.items;
            while (self.at < seen.len) {
                const entry = &seen[self.at];
                self.at += 1;
                if (entry.settled()) continue;
                self.left -= 1;
                var reference: Reference = undefined;
                std.mem.writeInt(u48, &reference, @intCast(entry.key), .big);
                const row = self.state.find(reference);
                return .{ .reference = reference, .name = if (row) |found| title(self.state, found).text else "", .status = entry.status, .version = entry.version };
            }
            unreachable;
        }
    };

    pub fn statusTaken(self: *State, taken: StatusRecord.Taken) void {
        if (taken.delivered != .none) self.statuses_shown = true;
        const entry = self.entryOf(taken.reference) orelse return;
        const was = entry.settled();
        entry.delivered = taken.delivered;
        const now = entry.settled();
        if (was and !now) self.unsettled += 1;
        if (!was and now) self.unsettled -= 1;
    }

    pub fn statusesCleared(self: *State) void {
        self.statuses_shown = false;
        self.recount(.none);
    }

    fn recount(self: *State, cleared: Delivered) void {
        self.unsettled = 0;
        for (self.seen.items) |*entry| {
            if (entry.delivered != .none) entry.delivered = cleared;
            self.unsettled += @intFromBool(!entry.settled());
        }
    }

    fn say(self: *State, colour: Colour, comptime format: []const u8, args: anytype) void {
        var notice: Notice = .{ .colour = colour };
        var writer = std.Io.Writer.fixed(&notice.bytes);
        writer.print(format, args) catch {};
        notice.len = writer.buffered().len;
        self.notice = notice;
    }
};

pub const Counts = session_class.Counts;

pub const Summary = struct { counts: Counts = .{} };

const Keyed = struct { key: u64, index: u32 };

const Seen = struct {
    key: u64,
    listed_ms: u64 = 0,
    acknowledged: ?attention.Attention = null,
    listed: ?attention.Reading = null,
    status: ?attention.Status = null,

    version: u16 = 0,

    delivered: Delivered = .none,

    fn settled(self: *const Seen) bool {
        return switch (self.delivered) {
            .none => self.status == null,
            .unknown => false,
            .version => |version| self.status != null and version == self.version,
        };
    }
};

const Delivered = union(enum) { none, unknown, version: u16 };

pub const StatusRecord = struct {
    reference: Reference,
    name: []const u8,
    status: ?attention.Status,
    version: u16 = 0,

    pub const Taken = struct { reference: Reference, delivered: Delivered };

    pub fn taken(self: StatusRecord) Taken {
        return .{ .reference = self.reference, .delivered = if (self.status != null) .{ .version = self.version } else .none };
    }
};
const Node = struct {
    included: bool = false,
    logical_parent: ?u32 = null,
    parent: ?u32 = null,
    first_child: ?u32 = null,
    next_sibling: ?u32 = null,
    remaining: u32 = 0,
    descendants: u64 = 0,
    attention: u64 = 0,
    depth: u32 = 0,
    hidden: bool = false,
    heading: ?u8 = null,
    old_position: ?usize = null,
    line: ?usize = null,
    representative: ?u32 = null,
};

const SortKey = struct { pin_order: ?u64, key: u128, index: u32 };

const archived_capacity = max_view_rows + 6 * max_screen_rows + 2 * @as(usize, archived_page_rows);
const row_capacity = 2 * max_rows + archived_capacity + 4;

const small_rows = 2 * @as(usize, archived_page_rows);
const ExpandedRows = struct {
    rows: [row_capacity]Row,
    pending: [row_capacity]Row,
};

pub const Storage = struct {
    multi: Multi,
    rows: [small_rows]Row,
    pending: [small_rows]Row,
    expanded: ?*ExpandedRows,
    by_reference: [row_capacity]Keyed,
    order: [row_capacity]u32,
    sort_keys: [row_capacity]SortKey,
    nodes: [row_capacity]Node,
    scratch: [row_capacity]u32,
    ordered_refs: [row_capacity]Reference,
    full_order: [row_capacity]u32,
    seen: [max_seen + row_capacity]Seen,
    arrivals: [row_capacity]Seen,
    folded: [max_rows]Fold,

    pub fn create(gpa: Allocator) error{OutOfMemory}!*Storage {
        const bytes = gpa.rawAlloc(@sizeOf(Storage), .of(Storage), @returnAddress()) orelse return error.OutOfMemory;
        const storage: *Storage = @ptrCast(@alignCast(bytes));
        storage.multi = .{};
        storage.expanded = null;
        return storage;
    }

    pub fn destroy(self: *Storage, gpa: Allocator) void {
        if (self.expanded) |expanded| gpa.destroy(expanded);
        self.multi.deinit(gpa);
        gpa.rawFree(@as([*]u8, @ptrCast(self))[0..@sizeOf(Storage)], .of(Storage), @returnAddress());
    }
};

fn Vec(comptime T: type) type {
    return struct {
        items: []T = &.{},
        capacity: usize = 0,
        const Self = @This();

        fn over(buffer: []T) Self {
            return .{ .items = buffer[0..0], .capacity = buffer.len };
        }

        fn moveTo(self: *Self, buffer: []T) void {
            @memcpy(buffer[0..self.items.len], self.items);
            self.* = .{ .items = buffer[0..self.items.len], .capacity = buffer.len };
        }

        fn ensure(self: *Self, total: usize) error{OutOfMemory}!void {
            if (total > self.capacity) return error.OutOfMemory;
        }

        fn appendAssumeCapacity(self: *Self, value: T) void {
            std.debug.assert(self.items.len < self.capacity);
            self.items.len += 1;
            self.items[self.items.len - 1] = value;
        }

        fn append(self: *Self, value: T) error{OutOfMemory}!void {
            try self.ensure(self.items.len + 1);
            self.appendAssumeCapacity(value);
        }

        fn insertAssumeCapacity(self: *Self, at: usize, value: T) void {
            std.debug.assert(self.items.len < self.capacity);
            self.items.len += 1;
            std.mem.copyBackwards(T, self.items[at + 1 ..], self.items[at .. self.items.len - 1]);
            self.items[at] = value;
        }
    };
}

fn referenceKey(ref: Reference) u64 {
    return std.mem.readInt(u48, &ref, .big);
}

fn lookup(keyed: []const Keyed, ref: Reference) ?u32 {
    return lookupKey(keyed, referenceKey(ref));
}

fn lookupKey(keyed: []const Keyed, key: u64) ?u32 {
    var low: usize = 0;
    var high = keyed.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (keyed[middle].key == key) return keyed[middle].index;
        if (keyed[middle].key < key) low = middle + 1 else high = middle;
    }
    return null;
}

const RowPresentation = struct {
    name: Bounded(@max(max_label_bytes, max_line_bytes)),
    kind: Kind,
    since: u64,
    archive: ArchiveState,
    pin: ?@import("session_pin.zig").PinOrder,
    yours: bool,
    quiet: bool,

    fn of(state: *const State, row: *const Row) RowPresentation {
        const class = classOf(state, row);
        return .{
            .name = Bounded(@max(max_label_bytes, max_line_bytes)).from(title(state, row).text) catch unreachable,
            .kind = class.kind,
            .since = shownSince(state, row),
            .archive = row.archive_state,
            .pin = row.pin_order,
            .yours = class.yours,
            .quiet = class.quiet,
        };
    }

    fn eql(a: *const RowPresentation, b: *const RowPresentation) bool {
        inline for (.{ "kind", "since", "archive", "pin", "yours", "quiet" }) |field| {
            if (!std.meta.eql(@field(a, field), @field(b, field))) return false;
        }
        return a.name.eql(b.name.slice());
    }
};

pub fn step(state: *State, event: Event) error{OutOfMemory}!Effects {
    return stepWithAllocator(std.testing.allocator, state, event);
}

pub fn stepWithAllocator(gpa: Allocator, state: *State, event: Event) error{OutOfMemory}!Effects {
    if (event == .clicked and event.clicked.target == .search_result) {
        const result = state.searchAction(gpa, .{ .choose = event.clicked.target.search_result });
        return .{ .follow_search = result.follow };
    }
    const selected_before = state.cursor.selected;
    const upgrading_before = state.upgrading();
    const archived_before = state.archived.empty();
    var effects = try stepEvent(gpa, state, event);
    if (state.archive == .archived and state.order.items.len == 0 and state.archived.empty() != archived_before) state.presentation_revision +%= 1;
    if (upgrading_before != state.upgrading()) state.linked(.{ .upgrade = if (state.upgrading()) .holds else .released }, &effects);
    const moved = !std.meta.eql(selected_before, state.cursor.selected);
    if (event == .clicked or (event != .viewport and moved and state.restoring_top == null)) state.viewport = null;
    return effects;
}

fn stepEvent(gpa: Allocator, state: *State, event: Event) error{OutOfMemory}!Effects {
    const destination: ?Opening.Destination = switch (event) {
        .open, .follow => |reference| .{ .reference = reference },
        .activate_search => |surface| blk: {
            if (state.hasLeft()) return .{};
            const target = state.searchAction(gpa, .{ .take_target = .{
                .main = surface.layer.onMain(),
                .pasting = surface.layer.inPaste(),
                .upgrading = state.upgrading(),
                .presented = surface.presented,
                .switching = surface.switching,
            } }).target orelse return .{};
            break :blk .{ .reference = target.chat(), .landing = target };
        },
        else => null,
    };
    switch (event) {
        .mutation, .tick, .list, .host, .host_seen, .link, .memory, .observed, .first_line, .archived, .layout, .launch_size, .launch_poll, .presentation_start, .presentation_presented, .presentation_tick, .list_entered, .current_chat, .list_presence => {},
        else => state.presentation_revision +%= 1,
    }
    switch (event) {
        .input, .clicked, .open, .follow, .activate_search, .leave => state.started(.attended),
        else => {},
    }

    var effects: Effects = .{};
    switch (event) {
        .input => |input| {
            if (!input.pasted and input.key != .ignored) {
                const escape = input.key == .action and input.key.action == .clear;
                if (interruptCarry(gpa, state, escape)) return effects;
            }
            if (input.list_origin and !input.pasted and !input.under and input.key != .ignored) {
                state.cancelPendingPosition();
                const was_held = holding(state);
                state.now_ms = @max(state.now_ms, input.at_ms orelse state.now_ms);
                if (was_held and !holding(state)) try releaseOrder(state);
                state.key_until_ms = state.now_ms +| 3000;
            }
            if (input.key != .ignored) state.started(.engaged);
            try listInput(gpa, state, input, &effects);
        },
        .viewport => |scroll| state.viewport = scroll.rows,
        .list_presence => |presence| {
            const was_held = holding(state);
            state.now_ms = @max(state.now_ms, presence.at_ms);
            state.pointer_over = presence.pointer_over;
            if (was_held and !holding(state)) try releaseOrder(state);
        },
        .list_entered, .current_chat => {
            if (event == .current_chat) state.cancelPendingPosition();
            const before = state.cursor.selected;
            selectCursor(state, .{ .entered = if (event == .current_chat) state.conversing else null });
            if (!std.meta.eql(before, state.cursor.selected)) state.presentation_revision +%= 1;
        },
        .tick => |now_ms| try tick(state, now_ms, &effects),
        .list => |reply| {
            switch (reply) {
                .page => |page| try listPage(gpa, state, page, &effects),
                .failed => _ = state.walked(.failed, &effects),
            }
            state.started(.{ .listed = .{ .listed = state.walk.listed, .stale = state.walk.stale } });
        },
        .first_line => |result| try firstLine(state, result),
        .archived => |answer| try archivedAnswer(gpa, state, answer, &effects),
        .pointer => |pointer| try carryPointer(gpa, state, pointer, &effects),
        .clicked => |input| {
            state.cancelPendingPosition();
            state.started(.engaged);
            endCarry(gpa, state);
            switch (input.target) {
                .bulk => |operation| if (state.hasMarks()) {
                    const current = switch (operation) {
                        .pin, .unpin => operation == state.pinOperation(),
                        .archive, .stop => true,
                    };
                    if (current) try runBatch(gpa, state, operation, null, null, &effects);
                },
                .mark => |choice| try markRow(gpa, state, choice.reference, if (choice.range) |drawn| .{ .from = state.cursor.selected, .drawn = drawn } else null),
                .restore => |reference| if (std.meta.eql(restoreTarget(state), @as(?Reference, reference))) restoreSession(state, reference, &effects),
                .open => |reference| {
                    state.carry.pressed = .{ .open = reference };
                    if (state.find(reference)) |row| state.carry.source = row.archive_state;
                },
                .fold => |request| state.carry.pressed = .{ .fold = request },
                .search => {},
                .search_result => unreachable,
                .pin => |request| pinIntent(state, request, &effects),
                .new_session => {
                    selectCursor(state, .new_session);
                    try enterSelected(state, &effects);
                },
                .sessions => try selectView(state, .active, &effects),
                .archived => try selectView(state, .archived, &effects),
                .update => |target| if (std.meta.eql(target, upgrade_status.Target{ .available = state.availableUpgrade(), .run = state.upgrade.run })) {
                    if (input.upgrade) |request| startUpgrade(state, request, &effects);
                },
                .settings => effects.add(.open_settings),
                .next_question => try nextQuestion(state, &effects),
            }
        },
        .unconfirmed => |left| {
            std.debug.assert(canHoldSend(state));
            state.requests[state.request_count] = .{ .kind = .send, .session = left.reference, .status = .unknown, .sent = left.recovery };
            state.request_count += 1;
            state.notice = null;
        },
        .conversed => |input| {
            switch (input.input) {
                .other => state.notice = null,
                .chat_read => |read| state.linked(if (read.read) .{ .read_done = read.ticket } else .{ .read_failed = read.ticket }, &effects),
                .stop => |can_stop| stopKey(state, .{ .reference = input.reference, .work = input.work, .can_stop = can_stop }, &effects),
                .stop_action => |action| stopAction(state, .{ .reference = input.reference, .action = action }, &effects),
                .archive => |archive| effects.intent_admission = archiveSession(state, .{ .reference = input.reference }, archive, &effects),
                .unarchive => restoreSession(state, input.reference, &effects),
                .pin => |pinned| pinIntent(state, .{ .reference = input.reference, .pinned = pinned }, &effects),
                .configure => |configure_event| switch (configure_event) {
                    .reserve => |intent| {
                        if (intent.text.len <= max_configure_intent_bytes and std.unicode.utf8ValidateSlice(intent.text) and requestStatus(state, .configure, input.reference) != .pending) {
                            if (state.request(.configure, input.reference)) |origin| {
                                const request = &state.requests[state.request_count - 1];
                                request.configure_intent.set(intent.text) catch unreachable;
                                request.configure_remember = intent.remember;
                                effects.intent_admission = .{ .reserved = origin };
                            }
                        }
                    },
                    .completed => |result| {
                        const at = state.pendingOrigin(result.origin) orelse return effects;
                        const request = &state.requests[at];
                        if (request.kind != .configure or !std.mem.eql(u8, &request.session.?, &input.reference)) return effects;
                        const completion = result.completion;
                        switch (completion.outcome) {
                            .accepted => |accepted| {
                                if (accepted) |receipt| if (request.configure_remember) |remember| {
                                    effects.remember_chat = remember.confirmed(receipt, completion.default_effort);
                                };
                                state.answer(at, .done, "");
                            },
                            .rejected, .not_sent => state.answer(at, .done, ""),
                            .unconfirmed => |original| {
                                request.configure_default_effort = completion.default_effort;
                                request.configure_store = original.store;
                                state.answer(at, .unknown, &original.key);
                            },
                        }
                    },
                    .observed => |resolved| {
                        const original = resolved.original;
                        for (state.requests[0..state.request_count], 0..) |*request, at| {
                            if (request.kind != .configure or request.status != .unknown or request.session == null or
                                !std.mem.eql(u8, &request.session.?, &input.reference) or !request.text.eql(&original.key) or
                                !request.configure_store.eql(original.store.slice())) continue;
                            if (resolved.accepted) if (resolved.choice) |choice| if (request.configure_remember) |remember| {
                                effects.remember_chat = remember.confirmed(.{ .store = original.store, .choice = choice }, request.configure_default_effort);
                            };
                            state.answer(at, .done, "");
                            break;
                        }
                    },
                },
                .cancel_upgrade => if (state.upgrade.takesEscape()) effects.add(.cancel_upgrade),
                .upgrade_failed => {
                    state.upgrade.block();
                    if (state.upgrade.takesEscape()) effects.add(.cancel_upgrade);
                },
            }
        },
        .mutation => |result| {
            const at = state.pendingOrigin(result.origin) orelse return effects;
            const request = &state.requests[at];
            const kind = request.kind;
            switch (kind) {
                .configure, .send => return effects,
                .archive, .unarchive => if (!state.left and result.origin.visit == state.resident_visit) {
                    effects.archive_answered = .{
                        .request = .{ .reference = request.session.?, .archived = kind == .archive },
                        .outcome = result.outcome,
                    };
                },
                .stop, .stop_action, .pin, .unpin => {},
            }
            state.presentation_revision +%= 1;
            state.answerMutation(at, result.outcome);
            if (kind != .stop_action) state.listSoon(&effects);
        },
        .leave => {
            state.left = true;
            state.models.apply(.release);
            state.linked(.{ .interest = state.interest() }, &effects);
        },
        .layout => |frame| {
            state.size = frame.size;
            state.card = frame.card;
            state.pending_footer = frame.pending_footer;
            state.held_origin = frame.held_origin;
            state.publishing_chat = frame.publishing_chat;
            state.list_focused = frame.list_focused;
            if ((state.sidebar == null) != (frame.sidebar == null)) {
                state.multi.selection.retryable = false;
                state.multi.dragged.retryable = false;
            }
            if (!std.meta.eql(state.sidebar, frame.sidebar)) {
                state.sidebar = frame.sidebar;
                try arrange(state);
            }
            return effects;
        },
        .presentation_start => |now_ms| state.started(.{ .presentation_start = now_ms }),
        .presentation_presented => state.started(.presented),
        .presentation_tick => |frame| state.started(.{ .presentation_tick = .{ .now_ms = frame.now_ms, .list_visible = frame.list_visible, .host_unavailable = frame.host_unavailable } }),
        .launch_start => |intent| switch (intent) {
            .defaults, .named => if (!state.left and state.conversing == null) {
                if (!offerModelChoice(state, state.nextStart(), &effects)) state.started(.{ .start = intent });
            },
            .explicit_session, .restoring => {},
        },
        .relaunched => |restored| if (restored.composer_open) compose(state, null, &effects),
        .prospect => |change| switch (change) {
            .kept => state.prospect_kept = true,
            .taken => state.prospect_kept = false,
            .left => |left| if (state.prospect_kept and left.empty) {
                state.prospect_kept = false;
                effects.add(.drop_prospect);
            },
        },
        .launch_size => |frame| {
            state.size = frame.size;
            state.started(.{ .sized = .{ .width = frame.size.width, .wide = frame.wide } });
            return effects;
        },
        .launch_poll => {
            if (state.startup.waiting() and state.walk.listed and !state.walk.stale) {
                switch (chooseLaunch(state.startup.intent, state.default, state.rows.items)) {
                    .wait => state.started(.{ .polled = .wait }),
                    .reopen => |reference| {
                        selectCursor(state, .{ .row = reference });
                        effects.add(.{ .open = .{ .reference = reference } });
                        state.started(.{ .polled = .reopen });
                    },
                    .compose => {
                        selectCursor(state, .new_session);
                        state.started(.{ .polled = .compose });
                        if (admitHostRequest(state)) startNewSession(state, &effects);
                    },
                }
            }
        },
        .observed => |read| {
            const trouble = band(state);
            try state.observe(gpa, read);
            if (!std.meta.eql(trouble, band(state))) state.presentation_revision +%= 1;
        },
        .conversation, .composer_admitted => {
            const ref: ?Reference = if (event == .conversation) event.conversation else event.composer_admitted;
            if (event == .composer_admitted) {
                if (state.walk.phase == .walking) state.walk.phase.walking.predates_admission = true;
                state.listSoon(&effects);
            }
            const selected_at = if (state.cursor.selected == .session) position(state, state.cursor.selected.session) else null;
            state.conversing = ref;
            state.resident_visit +%= 1;
            state.linked(.{ .interest = state.interest() }, &effects);
            try retainRows(state);
            try arrange(state);
            selectCursor(state, .{ .conversation = selected_at });
        },
        .open, .follow, .activate_search => {
            const selected = destination.?;
            if (event != .follow) selectCursor(state, .{ .row = selected.reference });
            effects.add(.{ .open = selected });
        },
        .host => |facts| {
            if (!std.meta.eql(state.host, facts)) state.presentation_revision +%= 1;
            if (facts == null) state.started(.host_lost);
            state.host = facts;
            if (facts) |host| {
                state.observeInstance(host.instance, &effects);
                state.linked(.{ .refreshed = host.instance }, &effects);
            }
        },
        .host_seen => |read| {
            const start_available = read.start_available and !state.holdsHost();
            state.linked(.{ .host_read = .{ .ticket = read.ticket, .seen = read.seen, .instance = read.instance, .start_available = start_available } }, &effects);
        },
        .link => |link| state.linked(link, &effects),
        .memory => |memory| {
            if (!std.meta.eql(state.memory, @as(?Memory, memory))) state.presentation_revision +%= 1;
            state.memory = memory;
        },
        .upgrade => |run| {
            state.upgrade.stand(run);
            if (run == .ended) state.listSoon(&effects);
        },
        .models => |read| state.models.apply(.{ .answered = .{ .read = read, .left = state.left } }),
        .model_resolved => |selected| state.models.selected = selected,
        .model_refresh => |result| {
            state.models.apply(.{ .refreshed = .{ .work = result.work, .at_ns = result.at_ns, .reply = result.reply, .host = state.read_instance, .left = state.left } });
        },
        .startup_model_picked => |picked| if (!picked.needsModel()) {
            state.started(.engaged);
            if (admitHostRequest(state)) compose(state, picked, &effects);
        },
        .remember_chat_failed => |failure| {
            if (state.left) {
                state.remember_chat_departure_failure = failure;
            } else {
                state.say(.attention, "Chat settings confirmed · Could not {s}", .{failure.text()});
            }
        },
        .defaults_saved => |binding| state.default = binding,
        .defaults_written => |written| state.defaults_written = written,
        .signed_in => |signed| {
            if (signed.binding) |binding| state.default = binding;
            state.login_at = signed.at_s;
            state.listSoon(&effects);
            if (signed.default_failed) state.say(.failure, "Sign-in saved; couldn't save default", .{});
        },
        .release => |release| state.upgrade.release = release,
        .start_upgrade => |request| startUpgrade(state, request, &effects),
    }
    if (state.multi.busy() and !state.multi.current().pending) drainBulk(state, &effects);
    try archivedReads(state, &effects);
    if (event == .viewport) {
        rosterPages(state, &effects, event.viewport.edge);
    } else if (state.viewport == null) rosterPages(state, &effects, null);
    for (effects.slice()) |effect| switch (effect) {
        .focus_chat, .compose, .compose_kept, .new_session, .open_search => state.multi.clear(),
        .open => |selected| {
            if (state.entryOf(selected.reference)) |entry| state.want(entry, attention.Status.opened(entry.status), false);
            state.askModels(&effects, .list);
        },
        .open_settings => state.askModels(&effects, .list),
        else => {},
    };
    return effects;
}

pub fn writeDeparture(state: *const State, _: ?ReasoningEffort, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const batch = state.multi.current();
    var unsent: usize = 0;
    for (batch.targets.items[0 .. batch.remaining - @intFromBool(batch.pending)]) |target| {
        if (batch.retrying and !target.retry) continue;
        if (batch.operation == .stop and !target.member.can_stop) continue;
        unsent += 1;
    }
    if (unsent > 0) try writer.print(unsent_departure, .{ unsent, @tagName(batch.operation) });
    if (state.remember_chat_departure_failure) |failure| try writer.print(remember_chat_departure, .{failure.text()});
    for (state.requests[0..state.request_count]) |*request| {
        const text = request.text.slice();
        switch (request.kind) {
            .archive, .unarchive, .pin, .unpin, .stop, .stop_action => try request.writeMutation(writer),
            .send => try submission.writeGuide(request.sent, writer),
            .configure => switch (request.status) {
                .pending => try writer.print("rui: Configure for {s} did not finish.\n", .{&request.session.?}),
                .unknown => {
                    try writer.print(configure_departure_prefix, .{&request.session.?});
                    var safe: TerminalText = .{ .mode = .line };
                    safe.feed(writer, request.configure_store.slice()) catch return error.WriteFailed;
                    safe.finish(writer) catch return error.WriteFailed;
                    try writer.print(configure_departure_suffix, .{ request.configure_intent.slice(), text, text });
                },
                .done, .failed => {},
                .not_sent, .accepted => unreachable,
            },
        }
    }
}

fn tick(state: *State, now_ms: u64, effects: *Effects) error{OutOfMemory}!void {
    const was_held = holding(state);
    const trouble = band(state);
    state.now_ms = now_ms;
    const released = was_held and !holding(state);
    if (released) try releaseOrder(state);
    var changed = false;
    var redraw = false;
    for (state.rows.items, 0..) |*row, index| {
        if (row.flash_until_ms != 0 and row.flash_until_ms <= now_ms) {
            if (index < state.nodes.items.len and state.nodes.items[index].line != null) redraw = true;
            row.flash_until_ms = 0;
        }
        if (row.archive_state == .archived) continue;
        const was = std.meta.activeTag(row.state);
        if (row.read_version) |version| settleRow(state, row, .{ .read_version = version, .work = row.work() });
        const settled = was != std.meta.activeTag(row.state);
        changed = changed or settled;
        redraw = redraw or (settled and classOf(state, row).visible);
    }
    if (changed and !released) try arrange(state);
    if (redraw or !std.meta.eql(trouble, band(state))) state.presentation_revision +%= 1;
    if (state.archived.retry) |retry| if (now_ms >= retry.at_ms) {
        state.archived.retry = null;
    };
    state.linked(.{ .interest = state.interest() }, effects);
    state.linked(.tick, effects);
    if (!state.left and now_ms >= state.facts_due_ms) {
        state.facts_due_ms = now_ms + list_interval_ms;
        effects.add(.{ .read_host = null });
        state.askModels(effects, .snapshot);
    }
}

pub fn checkConnection(state: *State, name: @import("connection.zig").Name) void {
    if (!state.left) state.models.refresh.move(name);
}

pub fn connectionCheck(state: *const State, name: @import("connection.zig").Name) Refresh.Check {
    return state.models.refresh.check(name);
}

pub fn admitsDefaultsEdit(state: *const State) bool {
    return !state.left and !state.upgrade.held();
}

fn listPage(gpa: Allocator, state: *State, page: Page, effects: *Effects) error{OutOfMemory}!void {
    std.debug.assert(state.walk.phase == .walking);
    if (!state.admitListBatch(effects)) return;
    if (page.answer) |answer| if (!state.accepts(answer.since)) {
        _ = state.walked(.page_rejected, effects);
        return;
    };
    if (page.restarts) {
        state.walk.clear();
        state.multi.staged.clearRetainingCapacity();
    }
    const window = windowOf(state);
    for (page.rows) |listed| {
        if (!state.accepts(listed.read_version)) {
            _ = state.walked(.page_rejected, effects);
            return;
        }
        const row = try pendingRow(state, listed);
        try state.multi.stage(gpa, &row, state.walk.asksChangesOnly());
        if (!row.active() and state.find(row.reference) == null) {
            if (row.hasMembership()) if (row.archive_seq) |key| state.walk.archived.add(key);
            continue;
        }
        try state.stageRow(gpa, row, window);
    }
    const answer = page.answer orelse {
        effects.add(.continue_list);
        if (!state.walk.showingDue()) return;
        if (state.walk.stale) for (state.rows.items) |*row| {
            if (!row.listed or row.archive_state == .archived) continue;
            const version = row.clock_version orelse continue;
            if (!state.accepts(version)) return;
        };
        try showArrived(gpa, state);
        try readFirstLines(state, effects);
        return;
    };
    if (answer.delta == .full and state.walk.asksChangesOnly()) {
        const restart = state.walked(.restart, effects);
        state.full_restarts +%= 1;
        state.archived.restart();
        effects.add(.{ .list = restart.start.? });
        return;
    }
    try commit(gpa, state, answer);
    try commitRoster(gpa, state, answer.delta);
    try readListing(state);
    _ = state.walked(.{ .answered = answer.since }, effects);
    state.releaseRows(gpa);
    const held = state.holdsHost();
    state.upgrade.reobserved();
    if (held != state.holdsHost()) state.presentation_revision +%= 1;
    try readFirstLines(state, effects);
    if (answer.delta == .full) state.archived.restart();
    if (state.archive == .active and (state.restoring_selection != null or state.restoring_top != null)) {
        if (state.band != .head and state.order.items.len == 0 and (state.newer or state.older)) {
            return requestBand(state, effects, .head);
        }
        reconcileView(state, true);
    }
}

fn readListing(state: *State) error{OutOfMemory}!void {
    const baseline = state.walk.from != .since;
    state.arrivals.items.len = 0;
    for (state.walk.pending.items) |*incoming| {
        if (!incoming.hasMembership() or incoming.archive_state == .archived) continue;
        const settled = if (state.find(incoming.reference)) |row| row.work() else incoming.work();
        try state.readListed(incoming.reference, settled, baseline);
    }
    try state.settleArrivals();
}

fn labelOf(text: []const u8) Bounded(max_label_bytes) {
    return Bounded(max_label_bytes).from(text) catch unreachable;
}

fn commit(gpa: Allocator, state: *State, answer: Answer) error{OutOfMemory}!void {
    const selected = state.cursor.selected;
    const trouble = band(state);
    const summary = state.summary;
    const count = state.order.items.len;
    const stale = state.walk.stale;
    const opening = state.walk.from == .initial;
    if (answer.delta == .full) for (state.rows.items) |*row| {
        if (row.archive_state != .archived) row.listed = false;
    };
    if (answer.delta != .not_modified) {
        try appendPending(gpa, state);
        for (state.walk.pending.items) |*incoming| {
            if (incoming.hasMembership() and incoming.archive_state == .archived) try routeArchived(state, incoming);
        }
        refreshArchived(state, state.walk.archived);
        updateFromPending(state);
    }
    const dropped = capListed(state);
    if (answer.delta == .full) {
        state.older = state.walk.seen_below != 0 or dropped.below;
        state.newer = state.walk.seen_above != 0 or dropped.above;
        if (state.band == .above and !state.newer) state.band = .head;
    } else {
        state.older = state.older or dropped.below;
        state.newer = state.newer or dropped.above;
    }
    for (state.rows.items) |row| if (!row.listed) {
        if (state.entryOf(row.reference)) |entry| {
            state.want(entry, null, false);
            entry.listed = null;
        }
    };
    try retainRows(state);
    try arrange(state);
    selectCursor(state, .{ .listed = .{ .opening = opening } });
    if (stale or count != state.order.items.len or !std.meta.eql(selected, state.cursor.selected) or !std.meta.eql(summary, state.summary) or !std.meta.eql(trouble, band(state))) state.presentation_revision +%= 1;
}

fn appendPending(gpa: Allocator, state: *State) error{OutOfMemory}!void {
    const before = state.rows.items.len;
    for (state.walk.pending.items) |incoming| if (incoming.active() and state.find(incoming.reference) == null) {
        var row = incoming;
        row.read_version = null;
        row.born_held = holding(state) and state.walk.listed and state.walk.from != .page;
        try state.appendRow(gpa, .current, row);
        if (classOf(state, &row).visible) state.presentation_revision +%= 1;
    };
    if (before != state.rows.items.len) try reindex(state);
}

fn updateFromPending(state: *State) void {
    for (state.walk.pending.items) |*incoming| {
        if (!incoming.hasMembership()) {
            if (lookup(state.by_reference.items, incoming.reference)) |at| {
                const row = &state.rows.items[at];
                const before = RowPresentation.of(state, row);
                settleRow(state, row, .{ .read_version = incoming.read_version.?, .work = incoming.work() });
                const after = RowPresentation.of(state, row);
                if (classOf(state, row).visible and !before.eql(&after)) state.presentation_revision +%= 1;
            }
            continue;
        }
        if (incoming.archive_state == .archived) continue;
        const at = lookup(state.by_reference.items, incoming.reference).?;
        const row = &state.rows.items[at];
        const was = row.*;
        const before = RowPresentation.of(state, row);
        const was_visible = at < state.nodes.items.len and state.nodes.items[at].line != null;
        const same = if (incoming.first) |first| if (row.first) |known| first.admission == known.admission else false else false;
        row.creator = incoming.creator;
        row.adoptMembership(incoming);
        row.pin_order = incoming.pin_order;
        row.created_at = incoming.created_at;
        if (row.clock_version == null or !std.mem.eql(u8, &row.clock_version.?.instance, &incoming.read_version.?.instance) or incoming.read_version.?.generation > row.clock_version.?.generation) {
            row.state_change_at = incoming.state_change_at;
            row.subtree_state_change_at = incoming.subtree_state_change_at;
            row.descendant_count = incoming.descendant_count;
            row.descendant_needs_you_count = incoming.descendant_needs_you_count;
            row.list_needs_you = incoming.list_needs_you;
            row.clock_version = incoming.read_version;
        }
        row.provider = incoming.provider;
        row.model = incoming.model;
        row.label = incoming.label;
        row.first = incoming.first;
        row.from_person_at = incoming.from_person_at;
        row.unreadable = incoming.unreadable;
        if (!same) row.line = .unread;
        row.listed = true;
        settleRow(state, row, .{ .read_version = incoming.read_version.?, .work = incoming.work() });
        retitle(state, row, title(state, &was).text);
        const after = RowPresentation.of(state, row);
        if (was_visible and classOf(state, row).visible and !before.eql(&after)) state.presentation_revision +%= 1;
    }
}

fn showArrived(gpa: Allocator, state: *State) error{OutOfMemory}!void {
    try appendPending(gpa, state);
    updateFromPending(state);
    _ = capListed(state);
    for (state.rows.items) |*row| row.listed = row.listed and (row.archive_state == .archived or creatorsArrived(state, row));
    try retainRows(state);
    try arrange(state);
    state.walk.shown = state.walk.pending.items.len;
    state.presentation_revision +%= 1;
}

fn creatorsArrived(state: *const State, row: *const Row) bool {
    var creator = row.creator;
    for (0..state.rows.items.len) |_| {
        const at = lookup(state.by_reference.items, creator orelse return true) orelse return false;
        if (!state.rows.items[at].listed) return false;
        creator = state.rows.items[at].creator;
    }
    return false;
}

fn readableLine(first: ?First) FirstLineRead {
    const message = first orelse return .unread;
    if (message.line) |text| return .{ .read = session_line.cut(max_line_bytes, session_line.firstLine(text)) };
    return if (message.content == null) .unavailable else .unread;
}

fn archivedBounds(state: *const State) struct { first: ?u64, last: ?u64 } {
    var first: ?u64 = null;
    var last: ?u64 = null;
    for (state.rows.items) |*row| {
        if (!row.listed or row.archive_state != .archived) continue;
        const key = row.archive_seq orelse continue;
        first = if (first) |known| @max(known, key) else key;
        last = if (last) |known| @min(known, key) else key;
    }
    return .{ .first = first, .last = last };
}

fn archivedCover(state: *const State) ?[2]u64 {
    const bounds = archivedBounds(state);
    const first = bounds.first orelse return if (state.archived.at_head) .{ 0, std.math.maxInt(u64) } else null;
    return .{ if (state.archived.more_below) bounds.last.? else 0, if (state.archived.at_head) std.math.maxInt(u64) else first };
}

const ArchivedKeys = struct {
    count: u32 = 0,
    high: u64 = 0,
    low: u64 = std.math.maxInt(u64),

    fn add(self: *ArchivedKeys, key: u64) void {
        self.count +|= 1;
        self.high = @max(self.high, key);
        self.low = @min(self.low, key);
    }
};

fn refreshArchived(state: *State, keys: ArchivedKeys) void {
    if (keys.count == 0) return;
    const cover = archivedCover(state) orelse return;
    if (keys.high < cover[0] or keys.low > cover[1]) return;
    scheduleRefresh(state, keys);
}

fn selectedAt(state: *const State) usize {
    return switch (state.cursor.selected) {
        .session => |ref| position(state, ref) orelse 0,
        else => 0,
    };
}

fn applyArchived(state: *State, row: *Row, incoming: *const Row) error{OutOfMemory}!void {
    const before = RowPresentation.of(state, row);
    const same = if (incoming.first) |first| if (row.first) |known| first.admission == known.admission else false else false;
    const line = if (same) row.line else readableLine(incoming.first);
    row.adoptArchived(incoming);
    row.listed = true;
    row.line = line;
    retitle(state, row, before.name.slice());
    const after = RowPresentation.of(state, row);
    if (classOf(state, row).visible and !before.eql(&after)) state.presentation_revision +%= 1;
}

fn routeArchived(state: *State, incoming: *const Row) error{OutOfMemory}!void {
    if (lookup(state.by_reference.items, incoming.reference)) |index| state.rows.items[index].listed = false;
    const key = incoming.archive_seq orelse return;
    var keys: ArchivedKeys = .{};
    keys.add(key);
    refreshArchived(state, keys);
}

fn scheduleRefresh(state: *State, keys: ArchivedKeys) void {
    const bounds = archivedBounds(state);
    const from: session_list.ArchivedCursor = if (state.archived.refresh != null or keys.count > 1 or bounds.first == null or keys.high > bounds.first.?) .head else .{ .below = keys.high +| 1 };
    state.archived.refresh = from;
}

fn namesArchived(rows: []const Listed, reference: Reference) bool {
    for (rows) |listed| if (std.mem.eql(u8, &listed.reference, &reference)) return true;
    return false;
}

fn acceptArchivedMembership(state: *State, ref: Reference, version: Token) bool {
    const multi = state.multi;
    if (multi.roster.get(ref)) |current| {
        if (std.meta.eql(multi.roster_instance, state.read_instance) and current.generation >= version.generation) return false;
        _ = multi.roster.remove(ref);
    }
    if (multi.staged.get(ref)) |staged| {
        if (staged.generation < version.generation) _ = multi.staged.remove(ref);
    }
    for (state.walk.pending.items) |*row| {
        if (std.meta.eql(row.reference, ref) and row.read_version.?.generation < version.generation) row.membership_superseded = true;
    }
    return true;
}

fn placeArchived(gpa: Allocator, state: *State, read: ArchivedRead, page: ArchivedPage) error{OutOfMemory}!void {
    const selected_ref = if (state.cursor.selected == .session) state.cursor.selected.session else null;
    const selected_key = if (selected_ref) |reference| if (state.find(reference)) |row| row.archive_seq else null else null;
    const range: [2]u64 = switch (read.from) {
        .head => .{ 0, std.math.maxInt(u64) },
        .below => |key| .{ if (page.more_below) page.last orelse 0 else 0, key - 1 },
        .above => |key| .{ key + 1, if (page.more_above) page.first orelse std.math.maxInt(u64) else std.math.maxInt(u64) },
        .tail => unreachable,
    };
    const authority_range: [2]u64 = if (read.from == .head and page.more_below)
        .{ page.last orelse std.math.maxInt(u64), std.math.maxInt(u64) }
    else
        range;
    const selected_omitted = if (selected_ref) |reference| if (selected_key) |key|
        key >= authority_range[0] and key <= authority_range[1] and !namesArchived(page.rows, reference)
    else
        false else false;
    for (state.rows.items) |*row| {
        if (!row.listed or row.archive_state != .archived) continue;
        const key = row.archive_seq orelse continue;
        if (key < range[0] or key > range[1] or namesArchived(page.rows, row.reference)) continue;
        row.listed = false;
    }
    for (page.rows) |listed| {
        if (!acceptArchivedMembership(state, listed.reference, page.since)) continue;
        var incoming = try pendingRow(state, listed);
        incoming.read_version = null;
        if (lookup(state.by_reference.items, listed.reference)) |index| {
            try applyArchived(state, &state.rows.items[index], &incoming);
        } else {
            incoming.line = readableLine(incoming.first);
            try state.appendRow(gpa, .current, incoming);
            try reindex(state);
        }
        if (state.entryOf(listed.reference)) |entry| {
            state.want(entry, null, false);
            entry.listed = null;
        }
    }
    switch (read.from) {
        .head => {
            state.archived.at_head = true;
            state.archived.more_below = page.more_below;
            state.archived.reanchor = false;
        },
        .below => state.archived.more_below = page.more_below,
        .above => state.archived.at_head = !page.more_above,
        .tail => unreachable,
    }
    try retainRows(state);
    try arrange(state);
    if (selected_omitted) selectCursor(state, .{ .window_trimmed = selected_ref.? });
}

fn archivedAnswer(gpa: Allocator, state: *State, answer: ArchivedAnswer, effects: *Effects) error{OutOfMemory}!void {
    if (!state.archived.settle(answer.read)) return;
    const retry_at = state.now_ms + list_interval_ms;
    const page = answer.page orelse {
        state.archived.deferRead(answer.read, retry_at, true);
        return;
    };
    if (!state.accepts(page.since)) {
        state.archived.deferRead(answer.read, retry_at, false);
        return;
    }
    if (page.rows.len == 0 and answer.read.from != .head) {
        state.archived.restart();
        state.restoring_top = null;
        return;
    }
    try placeArchived(gpa, state, answer.read, page);
    if (state.restoring_selection != null or state.restoring_top != null) {
        reconcileView(state, false);
        try archivedReads(state, effects);
        if (state.archived.inflight == null) reconcileView(state, true);
    }
    state.presentation_revision +%= 1;
    try readFirstLines(state, effects);
}

fn archivedReads(state: *State, effects: *Effects) error{OutOfMemory}!void {
    if (state.archive != .archived or state.archived.inflight != null or state.archived.retry != null) return;
    if (state.restoring_selection != null or state.restoring_top != null) {
        if (!state.walk.listed) return;
        if (state.archived.reanchor) if (state.restoring_top) |top| if (top.archive_seq) |seq| {
            if (seq < std.math.maxInt(i64)) {
                state.archived.reanchor = false;
                return readArchived(state, effects, .{ .below = seq + 1 });
            }
        };
    }
    if (state.archived.reanchor) return readArchived(state, effects, .head);
    if (state.archived.refresh) |from| {
        state.archived.refresh = null;
        return readArchived(state, effects, from);
    }
    const screen = screenRows(state);
    const margin = @max(screen, archived_page_rows);
    var focus = archivedFocus(state);
    if (focus.first > 3 * margin) {
        const cutoff = state.rows.items[state.order.items[focus.first - 2 * margin]].archive_seq orelse return;
        for (state.rows.items) |*row| {
            if (!row.listed or row.archive_state != .archived) continue;
            if ((row.archive_seq orelse 0) > cutoff) row.listed = false;
        }
        state.archived.at_head = false;
        try retainRows(state);
        try arrange(state);
        focus = archivedFocus(state);
    }
    if (state.order.items.len -| focus.end > 3 * margin) {
        const cutoff = state.rows.items[state.order.items[focus.end + 2 * margin]].archive_seq orelse return;
        for (state.rows.items) |*row| {
            if (!row.listed or row.archive_state != .archived) continue;
            if ((row.archive_seq orelse 0) < cutoff) row.listed = false;
        }
        state.archived.more_below = true;
        try retainRows(state);
        try arrange(state);
        focus = archivedFocus(state);
    }
    const bounds = archivedBounds(state);
    const shown = state.order.items.len;
    if (bounds.first == null) {
        if (state.archived.at_head and !state.archived.more_below) return;
        return readArchived(state, effects, .head);
    }
    if (state.archived.more_below and shown -| (focus.end -| 1) <= screen) return readArchived(state, effects, .{ .below = bounds.last.? });
    if (!state.archived.at_head and focus.first < screen) return readArchived(state, effects, .{ .above = bounds.first.? });
}

fn activeFocus(state: *const State, rows: ActiveRows) ?Focus {
    const at = position(state, rows.anchor) orelse return null;
    return .{ .first = at -| rows.before, .end = @min(at + 1 + rows.after, state.order.items.len) };
}

fn archivedFocus(state: *const State) Focus {
    if (state.viewport) |span| if (position(state, span.archived.first)) |top| if (position(state, span.archived.last)) |bottom| {
        return .{ .first = @min(top, bottom), .end = @max(top, bottom) + 1 };
    };
    return selectedFocus(state);
}

fn selectedFocus(state: *const State) Focus {
    if (state.cursor.selected == .session) if (position(state, state.cursor.selected.session)) |at| return .{ .first = at, .end = at + 1 };
    return .{ .first = 0, .end = 0 };
}

fn readArchived(state: *State, effects: *Effects, from: session_list.ArchivedCursor) void {
    const read: ArchivedRead = .{ .from = from, .rows = archived_page_rows, .epoch = state.archived.epoch };
    state.archived.inflight = read;
    effects.add(.{ .read_archived = read });
}

pub fn rememberWheel(state: *State, drawn: Drawn, edge: Edge) void {
    state.pending_wheel = if (state.searchPresentation()) |search|
        .{ .applied = .{ .search = .{ .generation = search.generation, .end = searchRowsBefore(search, drawn.end) } } }
    else if (drawnScroll(state, drawn, edge)) |scroll|
        .{ .applied = .{ .chats = scroll } }
    else
        null;
}

fn drawnScroll(state: *const State, drawn: Drawn, edge: Edge) ?Scroll {
    const rows = viewportRows(state, drawn) orelse return null;
    return .{ .rows = rows, .edge = edge };
}

fn viewportRows(state: *const State, drawn: Drawn) ?Viewport {
    if (state.archive != .archived and !state.older and !state.newer) return null;
    const first = Lines.rowsBefore(state, drawn.first);
    const end = Lines.rowsBefore(state, @min(drawn.end, drawn.first +| max_view_rows));
    if (first >= end) return null;
    const refs = state.ordered_refs.items;
    if (state.showsArchived()) return .{ .archived = .{ .first = refs[first], .last = refs[end - 1] } };
    const window = windowOf(state);
    const anchor = for (state.order.items[first..end], first..) |index, at| {
        const row = &state.rows.items[index];
        if (window.scrolling(row)) break at;
    } else first;
    return .{ .active = .{
        .anchor = refs[anchor],
        .before = @intCast(anchor - first),
        .after = @intCast(end - anchor - 1),
    } };
}

fn workChanged(old: session_work.Work, work: session_work.Work) bool {
    if (std.meta.activeTag(old.state) != std.meta.activeTag(work.state) or old.state.since() != work.state.since()) return true;
    if (!std.meta.eql(old.turn, work.turn) or !std.meta.eql(old.operation, work.operation) or
        !std.meta.eql(old.first_action, work.first_action) or !std.meta.eql(old.actions, work.actions)) return true;
    return switch (old.state) {
        .retrying => |value| value.due_at_ms != work.state.retrying.due_at_ms or value.attempt != work.state.retrying.attempt or !value.cause.eql(work.state.retrying.cause.slice()),
        .tool => |value| changed: {
            const other = work.state.tool;
            const description_changed = if (value.description) |description|
                if (other.description) |text| !description.eql(text.slice()) else true
            else
                other.description != null;
            break :changed value.call != other.call or value.running != other.running or value.approvals != other.approvals or description_changed;
        },
        .failed => |value| value.resets_at != work.state.failed.resets_at or !value.code.eql(work.state.failed.code.slice()),
        .stopped => |value| value.cause != work.state.stopped.cause,
        .idle, .pending, .working, .approval, .stopping, .finished => |value| value.compaction != switch (work.state) {
            .idle, .pending, .working, .approval, .stopping, .finished => |other| other.compaction,
            else => unreachable,
        },
    };
}

fn settleRow(state: *State, row: *Row, read: session_list.Snapshot) void {
    row.state = row.state.asOf(state.now_ms);
    if (!state.accepts(read.read_version)) return;
    if (row.read_version) |known| {
        if (std.mem.eql(u8, &known.instance, &read.read_version.instance) and read.read_version.generation <= known.generation) return;
    }
    var next = read.work;
    next.state = next.state.asOf(state.now_ms);
    for (state.requests[0..state.request_count]) |*held| {
        if (held.kind != .stop or !held.stop_overlay or !std.mem.eql(u8, &held.session.?, &row.reference)) continue;
        const baseline = held.stop_baseline orelse continue;
        const later = !std.mem.eql(u8, &baseline.version.instance, &read.read_version.instance) or read.read_version.generation > baseline.version.generation;
        var original = baseline.work;
        original.state = original.state.asOf(state.now_ms);
        if (later and workChanged(original, next)) held.stop_overlay = false;
    }
    row.read_version = read.read_version;
    row.state = next.state;
    row.turn = read.work.turn;
    row.operation = read.work.operation;
    row.first_action = read.work.first_action;
    row.actions = read.work.actions;
}

pub const max_rows = 1024;
const max_screen_rows = 256;
const max_view_rows = 1024;

fn screenRows(state: *const State) usize {
    return std.math.clamp(@as(usize, state.size.height), 1, max_screen_rows);
}
const max_seen = 4 * max_rows;

pub const Rank = struct {
    pin: u64,
    at: u64,
    reference: u64,

    fn of(row: *const Row) Rank {
        return .{ .pin = if (row.pin_order) |order| order +| 1 else 0, .at = row.subtree_state_change_at, .reference = std.math.maxInt(u64) - referenceKey(row.reference) };
    }

    fn below(self: Rank, other: Rank) bool {
        inline for (.{ "pin", "at", "reference" }) |field| {
            if (@field(self, field) != @field(other, field)) return @field(self, field) < @field(other, field);
        }
        return false;
    }
};

const Kept = struct {
    open: ?Reference,
    selected: ?Reference,
    top: ?Reference,

    const Hold = enum { none, standing, always };

    fn hold(self: Kept, row: *const Row) Hold {
        for ([_]?Reference{ self.open, self.selected, self.top }) |held| if (held) |reference| if (std.mem.eql(u8, &reference, &row.reference)) return .always;
        if (row.pin_order != null or row.list_needs_you or row.descendant_needs_you_count != 0) return .standing;
        return switch (session_work.standing(row.state, row.actions.decide != null)) {
            .needs_you, .working, .queued => .standing,
            .failed, .done => .none,
        };
    }

    fn holds(self: Kept, row: *const Row) bool {
        return self.hold(row) != .none;
    }
};

pub const Slice = union(enum) {
    head,
    below: Rank,
    above: Rank,
};

const Window = struct {
    band: Slice,
    kept: Kept,

    const Side = enum { above, inside, below };

    fn side(self: Window, row: *const Row) Side {
        const rank = Rank.of(row);
        return switch (self.band) {
            .head => .inside,
            .below => |edge| if (rank.below(edge)) .inside else .above,
            .above => |edge| if (edge.below(rank)) .inside else .below,
        };
    }

    fn scrolling(self: Window, row: *const Row) bool {
        return row.pin_order == null and self.droppable(row) and self.side(row) == .inside;
    }

    fn leavesFirst(self: Window, a: *const Row, b: *const Row) bool {
        const hold_a = self.kept.hold(a);
        const hold_b = self.kept.hold(b);
        if (hold_a != hold_b) return @backingInt(hold_a) < @backingInt(hold_b);
        const out_a = self.side(a) != .inside;
        if (out_a != (self.side(b) != .inside)) return out_a;
        if (out_a) return if (self.band == .above) Rank.of(a).below(Rank.of(b)) else Rank.of(b).below(Rank.of(a));
        return if (self.band == .above) Rank.of(b).below(Rank.of(a)) else Rank.of(a).below(Rank.of(b));
    }

    fn droppable(self: Window, row: *const Row) bool {
        return row.active() and self.kept.hold(row) != .always;
    }

    fn dropSide(self: Window, row: *const Row) Side {
        return switch (self.side(row)) {
            .inside => if (self.band == .above) .above else .below,
            else => |outside| outside,
        };
    }
};

fn windowOf(state: *const State) Window {
    const selected = state.restoring_selection orelse state.cursor.selected;
    return .{ .band = state.band, .kept = .{
        .open = state.conversing,
        .selected = if (selected == .session) selected.session else null,
        .top = if (state.restoring_top) |top| top.reference else null,
    } };
}

fn trimActive(rows: *[]Row, window: Window) Dropped {
    var active: usize = 0;
    for (rows.*) |*row| active += @intFromBool(row.active());
    var dropped: Dropped = .{};
    while (active > max_rows) : (active -= 1) {
        var first: ?usize = null;
        for (rows.*, 0..) |*row, i| {
            if (!window.droppable(row)) continue;
            if (first == null or window.leavesFirst(row, &rows.*[first.?])) first = i;
        }
        const at = first orelse break;
        dropped.add(window.dropSide(&rows.*[at]));
        std.mem.copyForwards(Row, rows.*[at..], rows.*[at + 1 ..]);
        rows.len -= 1;
    }
    return dropped;
}

const Dropped = struct {
    above: bool = false,
    below: bool = false,

    fn add(self: *Dropped, side: Window.Side) void {
        switch (side) {
            .above => self.above = true,
            .below => self.below = true,
            .inside => unreachable,
        }
    }
};

fn capListed(state: *State) Dropped {
    const window = windowOf(state);
    var dropped: Dropped = .{};
    var active: usize = 0;
    for (state.rows.items) |*row| {
        if (!row.listed or !row.active()) continue;
        if (!window.kept.holds(row) and window.side(row) != .inside) {
            row.listed = false;
            dropped.add(window.side(row));
            continue;
        }
        active += 1;
    }
    while (active > max_rows) : (active -= 1) {
        var first: ?*Row = null;
        for (state.rows.items) |*row| {
            if (!row.listed or !window.droppable(row)) continue;
            if (first == null or window.leavesFirst(row, first.?)) first = row;
        }
        const row = first orelse break;
        row.listed = false;
        dropped.add(window.dropSide(row));
    }
    return dropped;
}

fn rosterPages(state: *State, effects: *Effects, movement: ?Edge) void {
    if (state.archive != .active or state.walk.phase != .idle or !(state.older or state.newer)) return;
    if (state.pending_wheel != null or state.order.items.len == 0) return;
    const focus = if (state.viewport) |span| activeFocus(state, span.active) orelse return else selectedFocus(state);
    const above = focus.first;
    const below = state.order.items.len -| focus.end;
    const edge: Edge = movement orelse switch (std.math.order(above, below)) {
        .lt => .above,
        .gt => .below,
        .eq => return,
    };
    const screen = screenRows(state);
    switch (edge) {
        .below => if (!state.older or below > screen) return,
        .above => if (!state.newer or above >= screen) return,
    }
    const rank = edgeRank(state, focus, edge) orelse return;
    requestBand(state, effects, switch (edge) {
        .below => .{ .below = rank },
        .above => .{ .above = rank },
    });
}

fn requestBand(state: *State, effects: *Effects, next: Slice) void {
    state.band = next;
    state.presentation_revision +%= 1;
    _ = state.walked(.request_band, effects);
    state.listSoon(effects);
}

fn edgeRank(state: *State, focus: Focus, edge: Edge) ?Rank {
    const window = windowOf(state);
    const rows = state.rows.items;
    const candidates = &state.scratch;
    candidates.items.len = 0;
    var outside: usize = 0;
    if (state.viewport != null) {
        for (state.order.items, 0..) |index, at| {
            if (state.nodes.items[index].parent != null or !window.scrolling(&rows[index])) continue;
            candidates.appendAssumeCapacity(index);
            outside += @intFromBool(switch (edge) {
                .below => at < focus.first,
                .above => at >= focus.end,
            });
        }
    }
    if (candidates.items.len == 0) {
        const selected = if (state.viewport == null and focus.first < focus.end) Rank.of(&rows[state.order.items[focus.first]]) else null;
        for (rows, 0..) |*row, index| {
            if (!row.listed or !window.scrolling(row)) continue;
            candidates.appendAssumeCapacity(@intCast(index));
            outside += @intFromBool(if (selected) |rank| switch (edge) {
                .below => rank.below(Rank.of(row)),
                .above => Rank.of(row).below(rank),
            } else true);
        }
        if (candidates.items.len == 0) return null;
        std.mem.sortUnstable(u32, candidates.items, rows, struct {
            fn earlier(roster: []const Row, a: u32, b: u32) bool {
                return Rank.of(&roster[b]).below(Rank.of(&roster[a]));
            }
        }.earlier);
    }
    const count = candidates.items.len;
    const overlap = if (state.viewport != null)
        (count + 1) / 2
    else
        max_rows / 2 + @as(usize, @intFromBool(edge == .above));
    const skip = outside -| overlap;
    const at = if (edge == .below) skip else count - 1 - skip;
    return Rank.of(&rows[candidates.items[at]]);
}

fn retainRows(state: *State) error{OutOfMemory}!void {
    var kept: usize = 0;
    for (state.rows.items) |row| {
        const open = if (state.conversing) |ref| std.mem.eql(u8, &ref, &row.reference) else false;
        const selected_archive = state.archive == .archived and state.cursor.selected == .session and row.archive_state == .archived and std.mem.eql(u8, &state.cursor.selected.session, &row.reference);
        if (!row.listed and !open and !selected_archive) continue;
        state.rows.items[kept] = row;
        kept += 1;
    }
    if (kept != state.rows.items.len) {
        state.rows.items.len = kept;
        try reindex(state);
    }
}

fn retitle(state: *State, row: *const Row, was: []const u8) void {
    if (std.mem.eql(u8, title(state, row).text, was)) return;
    if (state.entryOf(row.reference)) |entry| state.want(entry, entry.status, true);
}

fn reindex(state: *State) error{OutOfMemory}!void {
    const rows = state.rows.items;
    try state.by_reference.ensure(rows.len);
    state.by_reference.items.len = rows.len;
    for (state.by_reference.items, rows, 0..) |*keyed, *row, at| keyed.* = .{ .key = referenceKey(row.reference), .index = @intCast(at) };
    std.mem.sortUnstable(Keyed, state.by_reference.items, {}, struct {
        fn less(_: void, a: Keyed, b: Keyed) bool {
            return a.key < b.key or (a.key == b.key and a.index < b.index);
        }
    }.less);
    var kept: usize = 0;
    for (state.by_reference.items, 0..) |keyed, at| {
        const next = at + 1;
        if (next < state.by_reference.items.len and state.by_reference.items[next].key == keyed.key) continue;
        state.by_reference.items[kept] = keyed;
        kept += 1;
    }
    if (kept == rows.len) return;
    const survivors = state.by_reference.items[0..kept];
    std.mem.sortUnstable(Keyed, survivors, {}, struct {
        fn less(_: void, a: Keyed, b: Keyed) bool {
            return a.index < b.index;
        }
    }.less);
    for (survivors, 0..) |*keyed, at| {
        rows[at] = rows[keyed.index];
        keyed.index = @intCast(at);
    }
    std.mem.sortUnstable(Keyed, survivors, {}, struct {
        fn less(_: void, a: Keyed, b: Keyed) bool {
            return a.key < b.key;
        }
    }.less);
    state.rows.items.len = kept;
    state.by_reference.items.len = kept;
}

fn pendingRow(state: *State, input: Listed) error{OutOfMemory}!Row {
    const listed = input;
    const shown = listed.state.asOf(state.now_ms);
    var row: Row = .{
        .reference = listed.reference,
        .creator = listed.creator,
        .read_version = listed.read_version,
        .operation = listed.operation,
        .archive_state = listed.archive_state,
        .archive_seq = listed.archive_seq,
        .pin_order = listed.pin_order,
        .created_at = listed.created_at,
        .state_change_at = listed.state_change_at,
        .subtree_state_change_at = listed.subtree_state_change_at,
        .descendant_count = listed.descendant_count,
        .descendant_needs_you_count = listed.descendant_needs_you_count,
        .list_needs_you = session_work.standing(listed.state, listed.actions.decide != null) == .needs_you,
        .provider = listed.provider,
        .model = bounded(model_capability.max_model_bytes, listed.model),
        .label = if (listed.label) |text| labelOf(text) else null,
        .state = shown,
        .turn = listed.turn,
        .first_action = listed.first_action,
        .actions = listed.actions,
        .first = listed.first,
        .from_person_at = listed.from_person_at,
        .unreadable = listed.unreadable,
    };
    row.setArchivedSince(listed.state.since());
    return row;
}

fn factsOf(state: *const State, row: *const Row) session_class.Facts {
    return .{
        .state = &row.state,
        .archive = row.archive_state,
        .in_list = row.listed,
        .creator = row.creator != null,
        .pinned = row.pin_order != null,
        .first_message = row.first != null,
        .unreadable = row.unreadable,
        .from_person = row.from_person_at != null,
        .decidable = row.actions.decide != null,
        .open = if (state.conversing) |open| std.mem.eql(u8, &open, &row.reference) else false,
        .stop_pending = state.stopOverlays(row.reference),
        .provider = row.provider,
        .model = row.model.slice(),
    };
}

fn viewerOf(state: *const State) session_class.Viewer {
    return .{ .filter = state.archive, .now_ms = state.now_ms, .login_at = state.login_at };
}

fn classOf(state: *const State, row: *const Row) session_class.Class {
    return session_class.classify(factsOf(state, row), viewerOf(state));
}

fn arrange(state: *State) error{OutOfMemory}!void {
    const rows = state.rows.items;
    try state.nodes.ensure(rows.len);
    try state.scratch.ensure(rows.len);
    try state.sort_keys.ensure(rows.len);
    try state.order.ensure(rows.len);
    state.nodes.items.len = rows.len;
    try state.ordered_refs.ensure(rows.len);
    try state.full_order.ensure(rows.len);
    const nodes = state.nodes.items;
    for (rows, 0..) |*row, i| {
        nodes[i] = .{
            .included = classOf(state, row).visible,
            .descendants = if (row.archive_state == .archived) 0 else row.descendant_count,
            .attention = if (row.archive_state == .archived) 0 else row.descendant_needs_you_count,
        };
        if (!row.listed or row.archive_state == .archived) continue;
        if (row.creator) |creator| if (lookup(state.by_reference.items, creator)) |parent| {
            if (parent != i and rows[parent].listed and rows[parent].archive_state != .archived and state.archive.includes(rows[parent].archive_state)) nodes[i].logical_parent = parent;
        };
    }
    for (state.ordered_refs.items, 0..) |reference, old_position| {
        if (lookup(state.by_reference.items, reference)) |index| nodes[index].old_position = old_position;
    }
    for (nodes, 0..) |*node, i| if (node.included) {
        var parent = nodes[i].logical_parent;
        while (parent) |index| {
            if (nodes[index].included) break;
            nodes[index].included = true;
            parent = nodes[index].logical_parent;
        }
    };
    for (nodes) |node| if (node.included) if (node.logical_parent) |parent| {
        if (nodes[parent].included) nodes[parent].remaining += 1;
    };
    state.scratch.items.len = 0;
    for (nodes, 0..) |node, i| if (node.included and node.remaining == 0) state.scratch.appendAssumeCapacity(@intCast(i));
    var cursor: usize = 0;
    while (cursor < state.scratch.items.len) : (cursor += 1) {
        const index = state.scratch.items[cursor];
        if (nodes[index].logical_parent) |parent| if (nodes[parent].included) {
            nodes[parent].remaining -= 1;
            if (nodes[parent].remaining == 0) state.scratch.appendAssumeCapacity(parent);
        };
    }
    for (nodes) |*node| if (node.remaining != 0) {
        node.logical_parent = null;
        node.remaining = 0;
    };
    state.sort_keys.items.len = 0;
    const held = holding(state);
    for (rows, 0..) |*row, i| {
        if (!nodes[i].included) continue;
        nodes[i].parent = if (row.pin_order == null) nodes[i].logical_parent else null;
        if (!held or row.ranked_at == null) row.ranked_at = row.updatedAt(state.now_ms);
        const key: u128 = if (row.archive_state == .archived)
            archived_sort_bit | (std.math.maxInt(i64) -| (row.archive_seq orelse 0))
        else if (held and row.born_held)
            arrival_sort_bit | i
        else
            @as(u128, std.math.maxInt(u64) - row.ranked_at.?) << 48 | referenceKey(row.reference);
        state.sort_keys.appendAssumeCapacity(.{ .pin_order = row.pin_order, .key = key, .index = @intCast(i) });
    }
    std.mem.sortUnstable(SortKey, state.sort_keys.items, {}, struct {
        fn less(_: void, a: SortKey, b: SortKey) bool {
            if (a.pin_order) |rank| return if (b.pin_order) |other| rank > other else true;
            if (b.pin_order != null) return false;
            return a.key < b.key;
        }
    }.less);
    for (state.sort_keys.items) |key| if (nodes[key.index].parent) |parent| {
        nodes[key.index].next_sibling = nodes[parent].first_child;
        nodes[parent].first_child = key.index;
    };
    state.order.items.len = 0;
    for (0..2) |phase| {
        state.scratch.items.len = 0;
        var at = state.sort_keys.items.len;
        while (at != 0) {
            at -= 1;
            const index = state.sort_keys.items[at].index;
            if (nodes[index].parent == null and (rows[index].pin_order != null) == (phase == 0)) state.scratch.appendAssumeCapacity(index);
        }
        while (state.scratch.items.len != 0) {
            state.scratch.items.len -= 1;
            const index = state.scratch.items.ptr[state.scratch.items.len];
            state.order.appendAssumeCapacity(index);
            var child = nodes[index].first_child;
            while (child) |next| {
                nodes[next].depth = nodes[index].depth + 1;
                state.scratch.appendAssumeCapacity(next);
                child = nodes[next].next_sibling;
            }
        }
        if (phase == 0) state.pin_end = state.order.items.len;
    }
    state.full_order.items.len = state.order.items.len;
    @memcpy(state.full_order.items, state.order.items);
    for (state.sort_keys.items) |key| {
        const index = key.index;
        if (rows[index].pin_order == null) continue;
        const hidden_count = rows[index].descendant_count +| 1;
        const question_count = rows[index].descendant_needs_you_count +| @as(u64, @intFromBool(rows[index].list_needs_you));
        var ancestor = nodes[index].logical_parent;
        while (ancestor) |parent| {
            nodes[parent].descendants -|= hidden_count;
            nodes[parent].attention -|= question_count;
            if (rows[parent].pin_order != null) break;
            ancestor = nodes[parent].logical_parent;
        }
    }
    var kept: usize = 0;
    var pin_kept: usize = 0;
    for (state.order.items, 0..) |index, index_in_full| {
        if (nodes[index].parent) |parent| {
            nodes[index].hidden = nodes[parent].hidden or isFolded(state, rows[parent].reference);
            if (nodes[index].hidden) nodes[index].representative = nodes[parent].representative orelse parent;
        }
        if (nodes[index].hidden) {
            if (state.marked(rows[index].reference)) state.multi.selection.retryable = false;
            state.multi.remove(rows[index].reference);
            continue;
        }
        state.order.items[kept] = index;
        kept += 1;
        if (index_in_full < state.pin_end) pin_kept += 1;
    }
    state.order.items.len = kept;
    state.pin_end = pin_kept;
    var previous_group: ?u8 = null;
    var next_line: usize = 0;
    state.ordered_refs.items.len = 0;
    for (state.order.items, 0..) |index, position_| {
        if (state.sidebar) |days| {
            if (position_ >= state.pin_end and nodes[index].depth == 0) {
                const group = Headings.group(days, rows[index].ranked_at.?);
                if (previous_group != group) {
                    nodes[index].heading = group;
                    next_line += 1;
                }
                previous_group = group;
            }
        } else if (state.pin_end != 0 and position_ == state.pin_end) next_line += 1;
        nodes[index].line = next_line;
        next_line += 1;
        if (state.releasing and !rows[index].born_held) if (nodes[index].old_position) |old| {
            if (old != position_) rows[index].flash_until_ms = state.now_ms +| 700;
        };
        state.ordered_refs.appendAssumeCapacity(rows[index].reference);
    }
    if (state.releasing) for (rows) |*row| {
        row.born_held = false;
    };
    state.summary.counts = counts(state);
    var hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&state.pin_end));
    for (state.order.items) |index| {
        const node = nodes[index];
        hash = std.hash.Wyhash.hash(hash, &rows[index].reference);
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&node.depth));
        if (node.heading) |group| hash = std.hash.Wyhash.hash(hash, &.{group});
        const folded = isFolded(state, rows[index].reference) and node.descendants != 0;
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&folded));
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&node.descendants));
        if (folded) hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&node.attention));
    }
    const tree = hash;
    if (state.tree_presentation == null or state.tree_presentation.? != tree) state.presentation_revision +%= 1;
    state.tree_presentation = tree;
    if (state.cursor.selected != .session) return;
    const index = lookup(state.by_reference.items, state.cursor.selected.session) orelse return;
    const representative = state.nodes.items[index].representative orelse return;
    state.cursor.apply(.{ .row = rows[representative].reference }, .{ .rows = rows, .order = state.order.items, .archive = state.archive });
}

fn holding(state: *const State) bool {
    return state.pointer_over or state.now_ms < state.key_until_ms;
}

fn releaseOrder(state: *State) error{OutOfMemory}!void {
    state.releasing = true;
    defer state.releasing = false;
    try arrange(state);
}

fn isFolded(state: *const State, reference: Reference) bool {
    for (state.folded.items) |choice| if (std.mem.eql(u8, &choice.reference, &reference)) return choice.folded;
    return state.sidebar != null;
}

fn foldable(state: *const State, reference: Reference) bool {
    const index = lookup(state.by_reference.items, reference) orelse return false;
    return index < state.nodes.items.len and state.nodes.items[index].descendants != 0;
}

fn foldSelected(gpa: Allocator, state: *State, folded: bool) error{OutOfMemory}!void {
    if (state.cursor.selected != .session) return;
    const reference = state.cursor.selected.session;
    try foldRow(gpa, state, .{ .reference = reference, .folded = folded });
}

fn foldRow(gpa: Allocator, state: *State, request: Fold) error{OutOfMemory}!void {
    const reference = request.reference;
    const folded = request.folded;
    if (!foldable(state, reference)) return;
    if (isFolded(state, reference) != folded) {
        state.multi.selection.retryable = false;
        if (std.meta.eql(state.multi.dragged.root, @as(?Reference, reference))) state.multi.dragged.retryable = false;
    }
    for (state.folded.items) |*known| {
        if (!std.mem.eql(u8, &known.reference, &reference)) continue;
        if (known.folded == folded) return;
        known.* = request;
        break;
    } else {
        if (state.folded.items.len == max_rows and !forgetFold(state)) return;
        try state.folded.append(request);
    }
    if (folded) try pruneMarks(gpa, state, .{ .descendants = reference });
    try arrange(state);
}

fn forgetFold(state: *State) bool {
    const folds = state.folded.items;
    for (folds, 0..) |choice, at| if (lookup(state.by_reference.items, choice.reference) == null) {
        std.mem.copyForwards(Fold, folds[at .. folds.len - 1], folds[at + 1 ..]);
        state.folded.items.len -= 1;
        return true;
    };
    return false;
}

fn counts(state: *const State) Counts {
    var result: Counts = .{};
    for (state.rows.items) |*row| result.add(classOf(state, row));
    return result;
}

fn position(state: *const State, ref: Reference) ?usize {
    for (state.order.items, 0..) |row, at| if (std.mem.eql(u8, &state.rows.items[row].reference, &ref)) return at;
    const index = lookup(state.by_reference.items, ref) orelse return null;
    if (index >= state.nodes.items.len) return null;
    const representative = state.nodes.items[index].representative orelse return null;
    for (state.order.items, 0..) |row, at| if (row == representative) return at;
    return null;
}

fn cursorFacts(state: *const State) Shown {
    const selected = if (state.cursor.selected == .session) state.cursor.selected.session else null;
    return .{
        .rows = state.rows.items,
        .order = state.order.items,
        .archive = state.archive,
        .selected_at = if (selected) |reference| position(state, reference) else null,
        .selected_included = state.selectedRow() != null,
        .selected_held = if (selected) |reference| state.archive == .archived and if (state.find(reference)) |row| row.archive_state == .archived else false else false,
        .viewport_top = if (state.viewport) |span| switch (span) {
            .archived => |rows| position(state, rows.first),
            .active => |rows| if (activeFocus(state, rows)) |focus| focus.first else null,
        } else null,
    };
}

pub fn publishChat(state: *State, ref: Reference) void {
    state.multi.clear();
    selectCursor(state, .{ .row = ref });
}

fn selectCursor(state: *State, event: Cursor.Transition) void {
    const before = state.cursor.selected;
    state.cursor.apply(event, cursorFacts(state));
    switch (event) {
        .entered => |current| {
            state.cursor.pending_entry = null;
            const ref = current orelse return;
            if (state.archive == .active and position(state, ref) == null and
                (!state.walk.listed or state.walk.phase == .walking or state.walk.stale))
            {
                state.cursor.pending_entry = ref;
            }
        },
        .listed => {
            const ref = state.cursor.pending_entry orelse return;
            if (state.walk.phase.walking.predates_admission and position(state, ref) == null) return;
            state.cursor.pending_entry = null;
            state.cursor.apply(.{ .entered = ref }, cursorFacts(state));
        },
        .tab_left, .tab_right => if (!std.meta.eql(before, state.cursor.selected)) {
            state.cursor.pending_entry = null;
        },
        else => state.cursor.pending_entry = null,
    }
}

fn readFirstLines(state: *State, effects: *Effects) error{OutOfMemory}!void {
    var reads: Reads = .{};
    for (state.order.items) |at| {
        if (reads.len == reads.items.len) break;
        const row = &state.rows.items[at];
        const first = row.first orelse continue;
        const content = first.content orelse continue;
        if (row.label != null or row.line != .unread) continue;
        row.line = .requested;
        reads.items[reads.len] = .{ .reference = row.reference, .position = first.position, .admission = first.admission, .content = content };
        reads.len += 1;
    }
    if (reads.len != 0) effects.add(.{ .read_first_lines = reads });
}

fn firstLine(state: *State, result: FirstLine) error{OutOfMemory}!void {
    const at = lookup(state.by_reference.items, result.reference) orelse return;
    const row = &state.rows.items[at];
    if (row.line != .requested) return;
    const first = row.first orelse return;
    if (first.admission != result.admission) return;
    if (result.unanswered) {
        row.line = .unread;
        return;
    }
    const bytes = result.line orelse {
        row.line = .unavailable;
        return;
    };
    const before = RowPresentation.of(state, row);
    row.line = .{ .read = session_line.cut(max_line_bytes, session_line.firstLine(bytes)) };
    retitle(state, row, before.name.slice());
    const after = RowPresentation.of(state, row);
    if (classOf(state, row).visible and !before.eql(&after)) state.presentation_revision +%= 1;
}

fn stopAction(state: *State, stop: ActionStop, effects: *Effects) void {
    if (state.pendingAction(stop) != null) return;
    const origin = state.request(.stop_action, stop.reference) orelse return;
    state.requests[state.request_count - 1].action = stop.action;
    effects.add(.{ .stop_action = .{ .origin = origin, .target = stop } });
    effects.intent_admission = .admitted;
}

const StopTarget = struct { reference: Reference, work: Kind, can_stop: bool };

fn stopKey(state: *State, exact: ?StopTarget, effects: *Effects) void {
    if (!admitHostRequest(state)) return;
    state.notice = null;
    const target = exact orelse selected: {
        const row = state.selectedRow() orelse return state.say(.attention, no_selection, .{});
        break :selected StopTarget{ .reference = row.reference, .work = if (row.archive_state == .archived) .stopped else (&row.state).asOf(state.now_ms), .can_stop = row.archive_state != .archived and row.actions.stop };
    };
    const ref = target.reference;
    const kind = session_class.withStop(target.work, state.stopOverlays(ref));
    if (!target.can_stop or state.openStop(ref) != null) return refuseStop(state, ref, kind);
    if (state.request(.stop, ref)) |origin| {
        if (state.find(ref)) |row| if (row.read_version) |version| {
            if (state.accepts(version)) state.requests[state.request_count - 1].stop_baseline = .{ .version = version, .work = row.work() };
        };
        effects.add(.{ .stop = .{ .origin = origin, .target = ref } });
    }
}

fn refuseStop(state: *State, ref: Reference, kind: Kind) void {
    if (state.openStop(ref)) |held| if (held.status != .pending) return state.reportHold(held);
    if (rules.get(kind).word) |word_| return state.say(.quiet, "{s} is already {s}.", .{ &ref, word_ });
    if (kind == .stopping) return state.say(.quiet, "{s}: {s}", .{ &ref, work_line.stopping.words });
    state.say(.quiet, "{s} cannot be stopped now.", .{&ref});
}

fn shownSince(state: *const State, row: *const Row) u64 {
    return row.sinceAsOf(state.now_ms);
}

fn workLine(words: *[work_line.max_words_bytes]u8, state: *const State, row: *const Row) ?work_line.Line {
    if (row.archive_state == .archived) return null;
    return if (state.stopOverlays(row.reference)) work_line.stopping else work_line.of(words, (&row.state), null, state.now_ms);
}

fn clickOpen(state: *State, reference: Reference, opening: @FieldType(Pointer, "opening"), effects: *Effects) error{OutOfMemory}!void {
    _ = position(state, reference) orelse return;
    if (opening == .select or (opening == .defer_selection and state.conversingWith(reference))) {
        selectCursor(state, .{ .row = reference });
        return enterSelected(state, effects);
    }
    if (admitHostRequest(state)) effects.add(.{ .open = .{ .reference = reference } });
}

fn select(state: *State, action: Action) void {
    move(state, action);
}

pub const upgrade_recovery = session_upgrade.recovery_words;

fn admitHostRequest(state: *State) bool {
    if (!state.holdsHost()) return true;
    state.say(.attention, upgrade_recovery, .{});
    return false;
}

fn startUpgrade(state: *State, request: UpgradeRequest, effects: *Effects) void {
    if (state.left or request.switching or !request.busy.admits()) return;
    if (!state.upgrade.start()) return;
    effects.intent_admission = .admitted;
    state.notice = null;
}

fn listInput(gpa: Allocator, state: *State, delivery: InputDelivery, effects: *Effects) error{OutOfMemory}!void {
    const input = delivery.key;
    if (delivery.pasted or input == .ignored) return;
    if (input == .action and input.action == .exit) {
        effects.add(.exit);
        return;
    }
    if (input == .action and input.action == .clear and state.upgrade.takesEscape()) {
        effects.add(.cancel_upgrade);
        return;
    }
    if (delivery.under) return;
    if (input == .action and input.action == .search) {
        effects.add(.open_search);
        return;
    }
    switch (input) {
        .ignored => unreachable,
        .enter => try activateList(state, .enter, effects),
        .left => selectCursor(state, .tab_left),
        .action => |action| switch (action) {
            .exit, .search => unreachable,
            .open_session => {
                switch (state.cursor.selected) {
                    .session => try activateList(state, .open_session, effects),
                    .sessions => selectCursor(state, .tab_right),
                    .none, .new_session, .archived, .settings => {},
                }
            },
            .collapse_tree => try foldSelected(gpa, state, true),
            .expand_tree => try foldSelected(gpa, state, false),
            .clear => {
                state.multi.clear();
                state.notice = null;
                if (state.archive == .archived) try changeArchiveView(state, .active, effects);
            },
            .stop => if (!state.opening.visible()) stopKey(state, null, effects),
            .next_question => try nextQuestion(state, effects),
            .toggle_row => if (delivery.list_origin and state.cursor.selected == .session) try markRow(gpa, state, state.cursor.selected.session, null),
            .restore => if (delivery.list_origin) {
                if (restoreTarget(state)) |ref| restoreSession(state, ref, effects);
            },
            .bulk_archive, .bulk_pin, .bulk_stop => if (delivery.list_origin and state.hasMarks()) {
                const operation: Multi.Operation = switch (action) {
                    .bulk_archive => .archive,
                    .bulk_pin => state.pinOperation(),
                    .bulk_stop => .stop,
                    else => unreachable,
                };
                try runBatch(gpa, state, operation, null, null, effects);
            },
            .select_previous, .select_next => {
                const before = state.cursor.selected;
                select(state, if (action == .select_previous) .previous else .next);
                if (delivery.list_origin and state.cursor.selected == .session) try markRow(gpa, state, state.cursor.selected.session, .{ .from = before });
            },
            .previous_session => try adjacentSession(state, .previous, effects),
            .next_session => try adjacentSession(state, .next, effects),
            .new_session => {
                selectCursor(state, .new_session);
                try enterSelected(state, effects);
            },
            else => {
                state.notice = null;
                select(state, action);
            },
        },
    }
}

fn nextQuestion(state: *State, effects: *Effects) error{OutOfMemory}!void {
    const order = state.full_order.items;
    if (order.len == 0) return;
    const anchor = state.last_question orelse state.conversing;
    var start: usize = 0;
    if (anchor) |reference| for (order, 0..) |index, at| {
        if (std.mem.eql(u8, &state.rows.items[index].reference, &reference)) {
            start = (at + 1) % order.len;
            break;
        }
    };
    for (0..order.len) |offset| {
        const row = &state.rows.items[order[(start + offset) % order.len]];
        if (!row.listed or classOf(state, row).standing != .needs_you) continue;
        selectCursor(state, .{ .row = row.reference });
        state.last_question = row.reference;
        try enterSelected(state, effects);
        return;
    }
}

fn adjacentSession(state: *State, direction: Action, effects: *Effects) error{OutOfMemory}!void {
    if (state.order.items.len == 0) return;
    const conversation_at = if (state.conversing) |open| position(state, open) orelse return else null;
    selectCursor(state, .{ .adjacent = .{ .next = direction == .next, .conversation_at = conversation_at } });
    try enterSelected(state, effects);
}

fn enterSelected(state: *State, effects: *Effects) error{OutOfMemory}!void {
    try activateList(state, .enter, effects);
}

const ListIntent = enum { enter, open_session };
fn activateList(state: *State, intent: ListIntent, effects: *Effects) error{OutOfMemory}!void {
    if (state.cursor.selected == .none) return;
    if (intent != .enter and state.cursor.selected != .session) return;
    if (state.cursor.selected == .settings) {
        effects.add(.open_settings);
        return;
    }
    if (state.cursor.selected == .sessions) return selectView(state, .active, effects);
    if (state.cursor.selected == .archived) return selectView(state, .archived, effects);
    if (state.cursor.selected == .session and state.conversingWith(state.cursor.selected.session)) {
        effects.add(.focus_chat);
        return;
    }
    if (!admitHostRequest(state)) return;
    if (state.cursor.selected == .new_session and state.conversing != null) {
        effects.add(.new_session);
        return;
    }
    switch (state.cursor.selected) {
        .none => {},
        .settings, .sessions, .archived => unreachable,
        .session => if (state.selectedRow()) |row| {
            effects.add(.{ .open = .{ .reference = row.reference } });
        },
        .new_session => startNewSession(state, effects),
    }
}

fn startNewSession(state: *State, effects: *Effects) void {
    const binding = state.nextStart();
    if (offerModelChoice(state, binding, effects)) return;
    state.started(.engaged);
    compose(state, binding, effects);
}

fn offerModelChoice(state: *const State, binding: ?Default, effects: *Effects) bool {
    const selected = binding orelse return false;
    if (!selected.needsModel()) return false;
    if (state.prospect_kept) effects.add(.compose_kept) else effects.add(.{ .choose_startup_model = selected.provider });
    return true;
}

fn compose(state: *const State, binding: ?Default, effects: *Effects) void {
    effects.add(if (state.prospect_kept) .compose_kept else .{ .compose = binding });
}

pub fn restoreTarget(state: *const State) ?Reference {
    if (state.archive != .archived or state.searchPresentation() != null or state.publishing_chat) return null;
    const row = state.selectedRow() orelse return null;
    return if (archiveBlock(state, row.reference, row.archive_state, false) == null) row.reference else null;
}

pub fn showsBottom(state: *const State) bool {
    return showsActions(state) or state.upgrade.relaunch_held != null;
}

pub fn showsActions(state: *const State) bool {
    return state.showsMarks() or restoreTarget(state) != null;
}

fn restoreSession(state: *State, ref: Reference, effects: *Effects) void {
    effects.intent_admission = archiveSession(state, .{ .reference = ref, .archived = false }, .archived, effects);
}

fn dragRoot(state: *const State, ref: Reference) ?Reference {
    return if (state.marked(ref)) null else ref;
}

fn carryPointer(gpa: Allocator, state: *State, pointer: Pointer, effects: *Effects) error{OutOfMemory}!void {
    const pressed = state.carry.pressed orelse return;
    const pressed_target: Click = switch (pressed) {
        .open => |reference| .{ .open = reference },
        .fold => |request| .{ .fold = request },
    };
    const matches = std.meta.eql(pointer.over, @as(?Click, pressed_target));
    if (pointer.phase == .held) {
        if (!state.carry.dragging() and matches) return;
        if (pressed == .fold) {
            endCarry(gpa, state);
            return;
        }
        const before = state.carry;
        if (!state.carry.dragging() and pointer.over != null and pointer.over.? == .fold and
            std.meta.eql(pointer.over.?.fold.reference, pressed.open))
        {
            state.carry.motion = .crossed;
        } else {
            if (!state.carry.dragging() and state.carry.source == .active) {
                state.multi.preview = try resolveBatch(gpa, state, .archive, dragRoot(state, pressed.open));
            }
            state.carry.motion = .dragging;
            state.carry.over = pointer.over;
        }
        if (!std.meta.eql(before, state.carry)) state.presentation_revision +%= 1;
        return;
    }
    const activate = matches and state.carry.motion == .still;
    const drop = dropTarget(state);
    defer endCarry(gpa, state);
    if (activate) {
        switch (pressed) {
            .open => |reference| try clickOpen(state, reference, pointer.opening, effects),
            .fold => |request| {
                const index = lookup(state.by_reference.items, request.reference) orelse return;
                if (state.nodes.items[index].line != null) try foldRow(gpa, state, request);
            },
        }
    }
    if (drop == null or !std.meta.eql(drop, pointer.over)) return;
    switch (drop.?) {
        .archived => try runBatch(gpa, state, .archive, dragRoot(state, pressed.open), &state.multi.preview, effects),
        .sessions => restoreSession(state, pressed.open, effects),
        else => unreachable,
    }
}

pub fn interruptCarry(gpa: Allocator, state: *State, escape: bool) bool {
    if (!state.carrying()) return false;
    endCarry(gpa, state);
    return escape;
}

fn endCarry(gpa: Allocator, state: *State) void {
    state.multi.preview.targets.deinit(gpa);
    state.multi.preview = .{};
    if (state.carry.dragging()) state.presentation_revision +%= 1;
    state.carry = .{};
}

fn organizationHold(state: *const State, reference: Reference) ?*const Request {
    for (state.requests[0..state.request_count]) |*held| {
        if (held.kind != .archive and held.kind != .unarchive and held.kind != .pin and held.kind != .unpin) continue;
        if (!held.status.held()) continue;
        if (std.mem.eql(u8, &held.session.?, &reference)) return held;
    }
    return null;
}

const ArchiveBlock = union(enum) {
    changed,
    upgrade,
    busy,
    held: *const Request,

    fn report(self: ArchiveBlock, state: *State) void {
        switch (self) {
            .changed => state.say(.attention, "Chat no longer available for this action.", .{}),
            .upgrade => state.say(.attention, upgrade_recovery, .{}),
            .busy => state.say(.attention, "Busy; try again shortly.", .{}),
            .held => |held| state.reportHold(held),
        }
    }
};

fn archiveBlock(state: *const State, ref: Reference, source: ArchiveState, archive: bool) ?ArchiveBlock {
    if (state.holdsHost()) return .upgrade;
    if (source != (if (archive) ArchiveState.active else .archived)) return .changed;
    if (organizationHold(state, ref)) |held| return .{ .held = held };
    if (state.request_count == max_requests) return .busy;
    return null;
}

fn pinIntent(state: *State, request: PinRequest, effects: *Effects) void {
    if (!admitHostRequest(state)) return;
    if (organizationHold(state, request.reference)) |held| return state.reportHold(held);
    if (state.request(if (request.pinned) .pin else .unpin, request.reference)) |origin| {
        effects.add(.{ .pin = .{ .origin = origin, .target = request } });
        effects.intent_admission = .admitted;
    }
}

fn archiveSession(state: *State, request: ArchiveRequest, source: ArchiveState, effects: *Effects) IntentAdmission {
    state.notice = null;
    if (archiveBlock(state, request.reference, source, request.archived)) |reason| {
        if (reason != .changed) reason.report(state);
        return .refused;
    }
    if (state.request(if (request.archived) .archive else .unarchive, request.reference)) |origin| {
        effects.add(.{ .archive = .{ .origin = origin, .target = request } });
        return .admitted;
    }
    return .refused;
}

fn selectView(state: *State, filter: ArchiveFilter, effects: *Effects) error{OutOfMemory}!void {
    std.debug.assert(filter != .all);
    try changeArchiveView(state, filter, effects);
    selectCursor(state, .{ .view = filter });
}

fn changeArchiveView(state: *State, filter: ArchiveFilter, effects: *Effects) error{OutOfMemory}!void {
    if (state.archive == filter) return;
    if (state.archive == .archived) state.archived.leave();
    state.multi.clear();
    state.archive = filter;
    state.pending_wheel = null;
    state.drawn_top = null;
    state.viewport = null;
    selectCursor(state, .view_changed);
    try arrange(state);
    state.presentation_revision +%= 1;
    try archivedReads(state, effects);
}

const no_selection = "Select a chat first.";

fn move(state: *State, action: Action) void {
    selectCursor(state, .{ .move = switch (action) {
        .first => .first,
        .last => .last,
        .next => .next,
        .previous => .previous,
        else => unreachable,
    } });
}

pub const Band = session_class.Band;

pub fn band(state: *const State) ?Band {
    if (state.search) |search| if (search.presentation() != null) return null;
    const Reader = struct {
        fn at(context: *const anyopaque, index: usize) session_class.Facts {
            const owner: *const State = @ptrCast(@alignCast(context));
            return factsOf(owner, &owner.rows.items[index]);
        }
    };
    const rows: session_class.Rows = .{ .context = state, .count = state.rows.items.len, .at = Reader.at };
    return session_class.trouble(rows, viewerOf(state));
}

pub const Rgb = @import("theme.zig").Rgb;

pub const Style = overview_style.Style;
pub const Segment = overview_style.Segment;

pub const Span = struct {
    column: u16,

    cells: u16,
    text: []const u8,
    style: Style,
};

const Glyphs = struct { prompt: []const u8, dot: []const u8, arrows: []const u8, sides: []const u8, up: []const u8, down: []const u8, newline: []const u8 };
const unicode_glyphs: Glyphs = .{ .prompt = "›", .dot = glyph_set.get(.unicode).dot, .arrows = "↑↓", .sides = "←→", .up = "↑", .down = "↓", .newline = "↵" };
const ascii_glyphs: Glyphs = .{ .prompt = ">", .dot = glyph_set.get(.ascii).dot, .arrows = "^v", .sides = "<>", .up = "^", .down = "v", .newline = "|" };

const Spans = struct {
    arena: Allocator,
    caps: Caps,
    glyphs: Glyphs,
    width: u16,
    spans: [24]Span = undefined,
    count: usize = 0,
    column: usize = 0,

    fn of(arena: Allocator, caps: Caps, width: u16) Spans {
        return .{ .arena = arena, .caps = caps, .glyphs = if (caps.unicode) unicode_glyphs else ascii_glyphs, .width = width };
    }

    fn script(self: *const Spans) work_line.Script {
        return if (self.caps.unicode) .unicode else .ascii;
    }

    fn begin(self: *Spans) void {
        self.count = 0;
        self.column = 0;
    }

    fn finish(self: *Spans) error{OutOfMemory}![]const Span {
        return self.arena.dupe(Span, self.spans[0..self.count]);
    }

    fn pad(self: *Spans, column: usize, wanted: Style) error{OutOfMemory}!void {
        const to = @min(column, self.width);
        if (to <= self.column) return;
        if (wanted.reverse or wanted.background != .ground) {
            const blank = try self.arena.alloc(u8, to - self.column);
            @memset(blank, ' ');
            self.push(blank, to - self.column, wanted);
        }
        self.column = to;
    }

    fn push(self: *Spans, bytes: []const u8, cells: usize, wanted: Style) void {
        if (self.count == self.spans.len or cells == 0) return;
        self.spans[self.count] = .{ .column = @intCast(self.column), .cells = @intCast(cells), .text = bytes, .style = wanted };
        self.count += 1;
        self.column += cells;
    }

    fn put(self: *Spans, column: usize, bytes: []const u8, limit: usize, wanted: Style) error{OutOfMemory}!usize {
        return self.putKept(column, bytes, limit, wanted, .head);
    }

    fn putTail(self: *Spans, column: usize, bytes: []const u8, limit: usize, wanted: Style) error{OutOfMemory}!usize {
        return self.putKept(column, bytes, limit, wanted, .tail);
    }

    fn putKept(self: *Spans, column: usize, bytes: []const u8, limit: usize, wanted: Style, keep: Keep) error{OutOfMemory}!usize {
        try self.pad(column, wanted);
        const room = @min(limit, self.width -| self.column);
        if (room == 0) return 0;
        const shown = try fitted(self.arena, self.caps, bytes, room, keep);
        self.push(shown.bytes, shown.cells, wanted);
        return shown.cells;
    }

    fn putRight(self: *Spans, end: usize, bytes: []const u8, wanted: Style) error{OutOfMemory}!void {
        const cells = self.measure(bytes);
        if (cells > end or end - cells < self.column) return;
        _ = try self.put(end - cells, bytes, cells, wanted);
    }

    fn measure(self: *const Spans, bytes: []const u8) usize {
        return measured(self.caps, self.glyphs, bytes);
    }
};

pub const Keep = text_cut.Keep;

pub fn fitted(arena: Allocator, caps: Caps, bytes: []const u8, room: usize, keep: Keep) error{OutOfMemory}!Piece {
    return (try fittedMarked(arena, caps, bytes, room, keep, null)).piece;
}

pub const ByteSpan = struct { start: usize, len: usize };

pub const MarkedPiece = struct {
    piece: Piece,
    span: ?ByteSpan = null,
};

pub fn fittedMarked(arena: Allocator, caps: Caps, bytes: []const u8, room: usize, keep: Keep, source_span: ?ByteSpan) error{OutOfMemory}!MarkedPiece {
    if (room == 0) return .{ .piece = .{ .bytes = "", .cells = 0 } };
    const glyphs = if (caps.unicode) unicode_glyphs else ascii_glyphs;
    const total = measured(caps, glyphs, bytes);
    const shown = text_cut.plan(total, room, .of(caps.unicode), .unicode);
    return fitWindow(arena, caps, bytes, .{
        .skip = if (keep == .tail) total - shown.budget else 0,
        .budget = shown.budget,
        .before = if (keep == .tail) shown.mark else "",
        .after = if (keep == .head) shown.mark else "",
    }, source_span);
}

const TextWindow = struct {
    skip: usize,
    budget: usize,
    before: []const u8,
    after: []const u8,
};

fn fitWindow(arena: Allocator, caps: Caps, bytes: []const u8, window: TextWindow, source_span: ?ByteSpan) error{OutOfMemory}!MarkedPiece {
    const glyphs = if (caps.unicode) unicode_glyphs else ascii_glyphs;
    var out = try arena.alloc(u8, bytes.len * 3 + window.before.len + window.after.len);
    @memcpy(out[0..window.before.len], window.before);
    var used = window.before.len;
    var cells: usize = 0;
    var skip = window.skip;
    var pieces: Pieces = .{ .bytes = bytes, .caps = caps, .glyphs = glyphs };
    var displayed: ?ByteSpan = null;
    while (true) {
        const source_start = pieces.at;
        const piece = pieces.next() orelse break;
        if (skip > 0) {
            skip -|= piece.cells;
            continue;
        }
        if (cells + piece.cells > window.budget) break;
        const display_start = used;
        @memcpy(out[used..][0..piece.bytes.len], piece.bytes);
        used += piece.bytes.len;
        cells += piece.cells;
        if (source_span) |mark| {
            if (mark.len != 0 and mark.start < pieces.at and source_start < mark.start +| mark.len) {
                if (displayed) |*mapped| mapped.len = used - mapped.start else displayed = .{ .start = display_start, .len = used - display_start };
            }
        }
    }
    @memcpy(out[used..][0..window.after.len], window.after);
    used += window.after.len;
    cells += text_cut.cells(window.before, .unicode) + text_cut.cells(window.after, .unicode);
    return .{ .piece = .{ .bytes = out[0..used], .cells = cells }, .span = displayed };
}

fn measured(caps: Caps, glyphs: Glyphs, bytes: []const u8) usize {
    var total: usize = 0;
    var pieces: Pieces = .{ .bytes = bytes, .caps = caps, .glyphs = glyphs };
    while (pieces.next()) |piece| total += piece.cells;
    return total;
}

fn standIn(caps: Caps, glyphs: Glyphs, codepoint: u21) ?[]const u8 {
    if (codepoint == '\n') return glyphs.newline;
    if (codepoint == '\t') return " ";
    if (TerminalText.isControl(codepoint) or codepoint == replacement) return "?";
    if (!caps.unicode and codepoint > 0x7e) {
        var encoded: [4]u8 = undefined;
        const glyph = encoded[0 .. std.unicode.utf8Encode(codepoint, &encoded) catch return "?"];
        return glyph_set.spell(glyph, .ascii) orelse "?";
    }
    return null;
}

pub const Piece = struct { bytes: []const u8, cells: usize };

const Pieces = struct {
    bytes: []const u8,
    caps: Caps,
    glyphs: Glyphs,
    at: usize = 0,

    fn next(self: *Pieces) ?Piece {
        if (self.at == self.bytes.len) return null;
        const rest = self.bytes[self.at..];
        const first = decode(rest);
        if (standIn(self.caps, self.glyphs, first.codepoint)) |glyph| {
            self.at += first.len;
            return .{ .bytes = glyph, .cells = if (self.caps.unicode) 1 else glyph.len };
        }
        if (!self.caps.unicode or (first.codepoint < 0x80 and (rest.len == 1 or rest[1] < 0x80))) {
            self.at += 1;
            return .{ .bytes = rest[0..1], .cells = 1 };
        }
        var clusters = unicode.graphemeIterator(rest);
        const cluster = clusters.next().?.len;
        var end = first.len;
        while (end < cluster) {
            const decoded = decode(rest[end..]);
            if (standIn(self.caps, self.glyphs, decoded.codepoint) != null) break;
            end += decoded.len;
        }
        self.at += end;
        return .{ .bytes = rest[0..end], .cells = gwidth.gwidth(rest[0..end], self.caps.width) };
    }
};

const replacement = 0xfffd;

fn decode(bytes: []const u8) struct { codepoint: u21, len: usize } {
    const first = bytes[0];
    const len: usize = switch (first) {
        0x00...0x7f => return .{ .codepoint = first, .len = 1 },
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => return .{ .codepoint = replacement, .len = 1 },
    };
    if (bytes.len < len or !std.unicode.utf8ValidateSlice(bytes[0..len])) return .{ .codepoint = replacement, .len = 1 };
    var codepoint: u21 = first & (@as(u8, 0x7f) >> @intCast(len));
    for (bytes[1..len]) |byte| codepoint = codepoint << 6 | (byte & 0x3f);
    return .{ .codepoint = codepoint, .len = len };
}

fn emptyLine(built: *Spans, state: *const State) error{OutOfMemory}![]const Span {
    built.begin();
    const empty: ArchivedWindow.Empty = if (state.archive == .archived) state.archived.empty() else if (state.walk.listed) .confirmed else .loading;
    const text = switch (empty) {
        .loading => glyph_set.text(built.caps.unicode, "Loading…"),
        .failed => "Couldn't load archived chats.",
        .confirmed => if (state.archive == .archived) "No archived chats." else "No chats yet.",
    };
    _ = try built.put(1, text, built.width -| 2, .{ .colour = if (empty == .failed) .failure else .quiet });
    return built.finish();
}

fn bandLine(built: *Spans, text: []const u8) error{OutOfMemory}![]const Span {
    built.begin();
    const style: Style = .{ .colour = .on_band, .background = .band, .bold = true };
    try built.pad(1, style);
    _ = try built.put(1, text, built.width -| 2, style);
    try built.pad(built.width, style);
    return built.finish();
}

fn providerBand(built: *Spans, trouble: Band, now_ms: u64) error{OutOfMemory}![]const Span {
    var buffer: [8]u8 = undefined;
    return bandLine(built, switch (trouble.trouble) {
        .sign_in => sign_in: {
            if (loginOf(trouble.provider.?)) |command| {
                const run = try std.fmt.allocPrint(built.arena, "Sign-in expired. Run {s}.", .{command});
                if (run.len <= built.width -| 2) break :sign_in run;
            }
            break :sign_in try std.fmt.allocPrint(built.arena, "{s} sign-in expired.", .{shownOf(trouble.provider.?)});
        },
        .api_key => if (loginOf(trouble.provider.?)) |command|
            try std.fmt.allocPrint(built.arena, "{s} API key rejected. Run {s}, then rui host pause.", .{ shownOf(trouble.provider.?), command })
        else
            try std.fmt.allocPrint(built.arena, "{s} API key rejected. Save a new key, then rui host pause.", .{shownOf(trouble.provider.?)}),
        .quota => quota: {
            const used = if (trouble.resets_at) |at|
                try std.fmt.allocPrint(built.arena, "Quota used up. Resets in {s}.", .{(Age{ .remaining = at }).text(&buffer, now_ms)})
            else
                "Quota used up.";
            if (usageOf(trouble.provider.?)) |usage| {
                const managed = try std.fmt.allocPrint(built.arena, "{s} {s}", .{ used, usage });
                if (managed.len <= built.width -| 2) break :quota managed;
            }
            break :quota used;
        },
        .rate_limit => try std.fmt.allocPrint(built.arena, "Rate limited. {d} chat{s} will retry.", .{ trouble.sessions, if (trouble.sessions == 1) "" else "s" }),
    });
}

pub fn grouped(buffer: *[32]u8, count: u64) []const u8 {
    var digits: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{count}) catch unreachable;
    var used: usize = 0;
    const head = text.len -| 3;
    for (text, 0..) |digit, at| {
        if (at != 0 and at <= head and (head - at) % 2 == 0) {
            buffer[used] = ',';
            used += 1;
        }
        buffer[used] = digit;
        used += 1;
    }
    return buffer[0..used];
}

pub const Drawn = struct {
    first: usize = 0,
    end: usize = 0,
    header: bool = false,
};

pub fn nextRedrawAt(state: *const State, drawn: Drawn, caps: Caps, awake_ms: u64) ?u64 {
    var next: ?u64 = null;
    if (!state.pointer_over and state.key_until_ms > state.now_ms) {
        next = awake_ms +| (state.key_until_ms - state.now_ms);
    }
    if (state.sidebar) |days| {
        const midnight = awake_ms +| (days[0] *| 1000 -| state.now_ms);
        next = @min(next orelse midnight, midnight);
    }
    if (!searchOpen(state)) for (drawn.first..drawn.end) |at| {
        const kind = Lines.kind(state, at) orelse break;
        if (kind != .row) continue;
        const row = &state.rows.items[state.order.items[kind.row]];
        if (row.flash_until_ms > state.now_ms) {
            const deadline = awake_ms +| (row.flash_until_ms - state.now_ms);
            next = @min(next orelse deadline, deadline);
        }
        const activity = rowActivity(state, kind.row, caps);
        if (activity == .spin) {
            const deadline = awake_ms +| (spin_interval_ms - awake_ms % spin_interval_ms);
            next = @min(next orelse deadline, deadline);
        }
        if (rowAge(state, row, activity)) |elapsed| {
            if (elapsed.nextAt(state.now_ms)) |epoch_ms| {
                const deadline = awake_ms +| (epoch_ms -| state.now_ms);
                next = @min(next orelse deadline, deadline);
            }
        }
    };
    if (drawn.header) if (band(state)) |trouble| if (trouble.trouble == .quota) {
        if (trouble.resets_at) |at| if ((Age{ .remaining = at }).nextAt(state.now_ms)) |epoch_ms| {
            const deadline = awake_ms +| (epoch_ms -| state.now_ms);
            next = @min(next orelse deadline, deadline);
        };
    };
    return next;
}

const new_session_name = "New chat";

pub const Target = Click;

pub const Line = struct {
    segments: []const Segment,
    excerpt: ?[]const Segment = null,
    heading: bool = false,
    date: bool = false,
    target: ?Target = null,
    alternate: ?Target = null,
    regions: []const Region = &.{},
    spins: bool = false,
};

pub const Region = struct { start: u16, end: u16, target: Target };

pub fn searchOpen(state: *const State) bool {
    return state.searchPresentation() != null;
}

fn searchNotice(search: @import("overview_search.zig").Presentation) ?[]const u8 {
    if (search.limited) return "Limit: 1024 sessions";
    if (search.catching_up) return "Indexing · ctrl+r refresh";
    return null;
}

fn searchNoticeLines(search: @import("overview_search.zig").Presentation) usize {
    return @intFromBool(search.rows.len != 0 and searchNotice(search) != null);
}

fn searchRowsBefore(search: @import("overview_search.zig").Presentation, line: usize) usize {
    return @min(search.rows.len, line -| searchNoticeLines(search));
}

fn searchCount(search: @import("overview_search.zig").Presentation) usize {
    return @max(1, search.rows.len + searchNoticeLines(search));
}

const Headings = struct {
    const labels = [_][]const u8{ "Today", "Yesterday", "Previous 7 days", "Earlier" };

    fn group(days: [4]u64, updated: u64) u8 {
        for (days[1..], 0..) |start, i| {
            if (updated >= start) return @intCast(i);
        }
        return labels.len - 1;
    }
};

pub const Lines = struct {
    const Entry = union(enum) { gap, heading: usize, row: usize, empty, loading_older };

    fn loadingOlder(state: *const State) bool {
        const under_arrivals = state.walk.shown != 0 and state.archive == .active and state.order.items.len != 0;
        return state.walk.phase == .walking and state.walk.from != .since and (state.band == .below or under_arrivals);
    }

    fn gapAt(state: *const State) ?usize {
        return if (state.sidebar == null and state.pin_end != 0 and state.pin_end < state.order.items.len) state.pin_end else null;
    }

    pub fn count(state: *const State) usize {
        if (state.searchPresentation()) |search| return searchCount(search);
        const rows = state.order.items.len;
        const lines = if (rows == 0) 0 else lineOf(state, rows - 1) + 1;
        return @max(1, lines + @intFromBool(loadingOlder(state)));
    }

    fn lineOf(state: *const State, row: usize) usize {
        return state.nodes.items[state.order.items[row]].line.?;
    }

    fn rowsBefore(state: *const State, line: usize) usize {
        var first: usize = 0;
        var end = state.order.items.len;
        while (first < end) {
            const mid = first + (end - first) / 2;
            if (lineOf(state, mid) < line) first = mid + 1 else end = mid;
        }
        return first;
    }

    pub fn searchTarget(state: *const State, choice: @import("overview_search.zig").Choice) ?usize {
        const search = state.searchPresentation() orelse return null;
        if (search.generation != choice.generation) return null;
        for (search.rows, 0..) |row, index| {
            if (std.meta.eql(row.target, choice.target)) return index + searchNoticeLines(search);
        }
        return null;
    }

    pub fn sessionsFrom(state: *const State, line: usize) usize {
        if (state.searchPresentation()) |search| return search.rows.len - searchRowsBefore(search, line);
        return state.order.items.len -| rowsBefore(state, line);
    }

    pub fn named(state: *const State) ?usize {
        const ref = namedSession(state) orelse return null;
        return if (position(state, ref)) |row| lineOf(state, row) else null;
    }

    pub fn highlighted(state: *const State, focused: bool) ?usize {
        if (state.searchPresentation()) |search| return if (search.selected) |index| index + searchNoticeLines(search) else null;
        if (!focused) return named(state);
        return switch (state.cursor.selected) {
            .session => |ref| if (position(state, ref)) |row| lineOf(state, row) else null,
            .none, .new_session, .sessions, .archived, .settings => null,
        };
    }

    fn namedSession(state: *const State) ?Reference {
        if (state.held_origin != null) return state.displayedChat();
        return state.conversing orelse switch (state.cursor.selected) {
            .session => |ref| ref,
            .none, .new_session, .sessions, .archived, .settings => null,
        };
    }

    fn kind(state: *const State, line: usize) ?Entry {
        if (line >= count(state)) return null;
        if (loadingOlder(state) and line + 1 == count(state)) return .loading_older;
        if (state.order.items.len == 0) return .empty;
        if (gapAt(state) == line) return .gap;
        const row = rowsBefore(state, line);
        const node = state.nodes.items[state.order.items[row]];
        if (node.line.? != line) return .{ .heading = node.heading.? };
        return .{ .row = row };
    }

    pub fn spins(state: *const State, line: usize, caps: Caps) bool {
        if (state.searchPresentation() != null) return false;
        const entry = kind(state, line) orelse return false;
        return entry == .row and rowActivity(state, entry.row, caps) == .spin;
    }

    pub fn at(arena: Allocator, state: *const State, line: usize, width: u16, caps: Caps, frame: u64) error{OutOfMemory}!?Line {
        if (state.searchPresentation()) |search| return searchLine(arena, search, line, width, caps);
        const entry = kind(state, line) orelse return null;
        if (entry == .row) return try rowLine(arena, state, entry.row, width, caps, frame);
        var built: Spans = .of(arena, caps, width);
        built.begin();
        if (entry == .heading) {
            _ = try built.put(1, Headings.labels[entry.heading], width -| 2, .{ .colour = .quiet });
            return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .heading = true, .date = true };
        }
        if (entry == .loading_older) {
            _ = try built.put(1, "Loading older chats…", width -| 2, .{ .colour = .quiet });
            return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .heading = true };
        }
        const spans = if (entry == .empty) try emptyLine(&built, state) else &.{};
        return .{ .segments = try segmentsOf(arena, spans, width, .{}), .heading = entry == .empty };
    }
};

fn searchLine(arena: Allocator, search: @import("overview_search.zig").Presentation, line: usize, width: u16, caps: Caps) error{OutOfMemory}!?Line {
    if (line >= searchCount(search)) return null;
    var built: Spans = .of(arena, caps, width);
    built.begin();
    if (search.rows.len == 0) {
        const message: []const u8 = switch (search.status) {
            .idle => "",
            .loading => "Searching…",
            .ready => if (search.catching_up) "Indexing · ctrl+r refresh" else "No matching chats",
            .building => "Search index is building",
            .failed => "Search failed",
            .unsupported => "Search is unavailable",
        };
        _ = try built.put(1, message, width -| 2, .{ .colour = .quiet });
        return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .heading = true };
    }
    const notice = searchNoticeLines(search);
    if (line < notice) {
        _ = try built.put(1, searchNotice(search).?, width -| 2, .{ .colour = .quiet });
        return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .heading = true };
    }
    const row = &search.rows[line - notice];
    _ = try built.put(1, if (caps.unicode) "▪" else "*", 1, .{ .colour = .quiet });
    const name = if (row.label) |*label| label.slice() else &row.target.session;
    const badge = if (row.archived) " Archived" else "";
    const badge_width = built.measure(badge);
    const available = width -| 4;
    const show_badge = badge_width + 3 <= available;
    const room = available -| (if (show_badge) badge_width else 0);
    const used = if (row.kind == .label)
        try putMarked(&built, 3, row.snippet.slice(), room, &row.highlights, .strong)
    else
        try built.put(3, name, room, .{ .colour = .strong });
    if (show_badge) _ = try built.put(3 + used, badge, badge_width, .{ .colour = .quiet });
    var result: Line = .{
        .segments = try segmentsOf(arena, try built.finish(), width, .{}),
        .target = .{ .search_result = .{ .generation = search.generation, .target = row.target } },
    };
    if (row.kind != .label) {
        built.begin();
        var column: usize = 3;
        if (row.kind == .call) column += try built.put(column, "Tool · ", width -| column -| 1, .{ .colour = .quiet });
        _ = try putMarked(&built, column, row.snippet.slice(), width -| column -| 1, &row.highlights, .quiet);
        result.excerpt = try segmentsOf(arena, try built.finish(), width, .{});
    }
    return result;
}

fn searchWindow(built: *const Spans, text: []const u8, room: usize, highlights: []const @import("session_search.zig").Highlight) TextWindow {
    var pieces: Pieces = .{ .bytes = text, .caps = built.caps, .glyphs = built.glyphs };
    var total: usize = 0;
    var first: usize = 0;
    var end: usize = 0;
    var next: usize = 0;
    while (pieces.next()) |piece| {
        if (pieces.at <= highlights[0].offset) first += piece.cells;
        total += piece.cells;
        while (next < highlights.len and pieces.at >= highlights[next].offset + highlights[next].length) : (next += 1) {
            if (next == 0 or total - first <= room) end = total;
        }
    }
    const matched = end - first;
    const spare = room -| matched;
    const left = @min(first, @max(spare / 2, spare -| (total - end)));
    const before = text_cut.plan(first, left, built.script(), .unicode);
    const after = text_cut.plan(total - end, spare - left, built.script(), .unicode);
    return .{
        .skip = first - before.budget,
        .budget = before.budget + @min(room, matched) + after.budget,
        .before = before.mark,
        .after = after.mark,
    };
}

fn putMarked(built: *Spans, column: usize, text: []const u8, room: usize, highlights: *const @import("session_search.zig").Highlights, colour: @FieldType(Style, "colour")) error{OutOfMemory}!usize {
    if (room == 0 or highlights.count == 0) return built.put(column, text, room, .{ .colour = colour });
    const window = searchWindow(built, text, room, highlights.slice());
    const piece = (try fitWindow(built.arena, built.caps, text, window, null)).piece;
    var used: usize = 0;
    var at: usize = 0;
    for (highlights.slice()) |highlight| {
        const span = (try fitWindow(built.arena, built.caps, text, window, .{ .start = highlight.offset, .len = highlight.length })).span orelse continue;
        if (span.start < at) continue;
        const before = piece.bytes[at..span.start];
        const matched = piece.bytes[span.start..][0..span.len];
        used += try built.put(column + used, before, built.measure(before), .{ .colour = colour });
        used += try built.put(column + used, matched, built.measure(matched), .{ .colour = .strong, .bold = true });
        at = span.start + span.len;
    }
    const after = piece.bytes[at..];
    used += try built.put(column + used, after, built.measure(after), .{ .colour = colour });
    return used;
}

pub const SearchField = struct { query: []const u8, cursor: usize };

pub fn searchField(state: *const State) ?SearchField {
    const search = state.searchPresentation() orelse return null;
    return .{ .query = search.query, .cursor = search.cursor };
}

pub fn searchFieldSegments(arena: Allocator, shown: []const u8, empty: bool, width: u16, caps: Caps) error{OutOfMemory}![]const Segment {
    var built: Spans = .of(arena, caps, width);
    built.begin();
    if (empty)
        _ = try built.put(1, @import("overview_search.zig").placeholder, width -| 2, .{ .colour = .quiet })
    else
        _ = try built.put(1, shown, width -| 2, .{ .colour = .strong });
    return segmentsOf(arena, try built.finish(), width, .{});
}

pub const Edge = enum { above, below };

pub const Overflow = enum { none, counted, directional };

const Continuation = struct {
    above: bool = false,
    below: bool = false,
    partial: bool = false,

    fn of(state: *const State) Continuation {
        if (state.searchPresentation()) |search| return .{
            .below = search.more_below,
            .partial = search.limited or search.status != .ready or search.catching_up,
        };
        if (state.order.items.len == 0) return .{};
        if (state.showsArchived()) return .{
            .above = !state.archived.at_head,
            .below = state.archived.more_below,
            .partial = state.order.items.len > archived_page_rows,
        };
        return .{ .above = state.newer, .below = state.older };
    }
};

pub fn edgeOverflow(state: *const State, side: Edge, hidden: u32) Overflow {
    const more = Continuation.of(state);
    if (hidden == 0 and !(if (side == .above) more.above else more.below)) return .none;
    if (more.above or more.below or more.partial) return .directional;
    return .counted;
}

pub fn edgeAttention(state: *const State, edge: Edge, first: usize, end: usize) usize {
    if (state.searchPresentation() != null) return 0;
    var result: usize = 0;
    for (state.order.items) |index| {
        const row = &state.rows.items[index];
        const node = state.nodes.items[index];
        if (classOf(state, row).standing != .needs_you and !(row.archive_state != .archived and isFolded(state, row.reference) and node.attention != 0)) continue;
        const line = node.line orelse continue;
        if (switch (edge) {
            .above => line < first,
            .below => line >= end,
        }) result += 1;
    }
    return result;
}
pub fn sessionsFrom(state: *const State, line: usize) usize {
    return Lines.sessionsFrom(state, line);
}
pub fn lineOfReference(state: *const State, reference: Reference) ?usize {
    if (state.searchPresentation()) |search| {
        for (search.rows, 0..) |row, index| {
            if (std.mem.eql(u8, &row.target.session, &reference)) return index + searchNoticeLines(search);
        }
        return null;
    }
    return if (position(state, reference)) |at| Lines.lineOf(state, at) else null;
}
pub fn selectedLine(state: *const State) ?usize {
    return Lines.highlighted(state, true);
}
pub fn listLength(state: *const State) usize {
    return Lines.count(state);
}

fn rowOpen(state: *const State, row: *const Row) bool {
    const ref = state.displayedChat() orelse return false;
    return std.mem.eql(u8, &ref, &row.reference);
}

pub const Activity = union(enum) { none, spin, held: []const u8 };

const no_work_rule: Rule = .{ .colour = .normal };

fn rowMark(state: *const State, row: *const Row) Mark {
    if (row.archive_state == .archived) return .none;
    return classOf(state, row).kind.sign();
}

fn markRule(state: *const State, row: *const Row) Rule {
    if (row.archive_state == .archived) return no_work_rule;
    return rules.get(classOf(state, row).kind);
}

fn rowActivity(state: *const State, at: usize, caps: Caps) Activity {
    const row = &state.rows.items[state.order.items[at]];
    const rule = markRule(state, row);
    if (rowMark(state, row) != .active) return .none;
    if (rule.spins and !state.walk.stale and caps.unicode and caps.depth != .none) return .spin;
    return .{ .held = rule.held.? };
}

fn rowAge(state: *const State, row: *const Row, activity: Activity) ?Age {
    if (state.sidebar == null) return if (activity == .none) .{ .elapsed = shownSince(state, row) } else null;
    if (!state.list_focused or state.cursor.selected != .session or activity == .held) return null;
    if (!std.mem.eql(u8, &state.cursor.selected.session, &row.reference)) return null;
    return .{ .elapsed = row.updatedAt(state.now_ms) };
}

fn sidebarName(built: *Spans, column: usize, name: []const u8, room: usize, style: Style) !usize {
    const plan = text_cut.plan(built.measure(name), room, .of(built.caps.unicode), .unicode);
    if (plan.whole or plan.budget < 6) return built.put(column, name, room, style);
    if (std.mem.lastIndexOf(u8, name, " · ")) |sep| {
        const suffix = name[sep + " · ".len ..];
        if (suffix.len != 0 and built.measure(suffix) <= 10) {
            var start = name.len;
            var budget = room;
            while (std.mem.lastIndexOfScalar(u8, name[0..start], ' ')) |space| {
                const cells = built.measure(name[space + 1 ..]);
                if (cells > plan.budget) break;
                budget = cells + (room - plan.budget);
                start = space;
            }
            return built.putTail(column, name, budget, style);
        }
    }
    if (wrapAt(built.caps, built.glyphs, name, plan.budget)) |space| {
        const cells = built.measure(name[0..space]);
        if (plan.budget - cells <= 5) return built.put(column, name, cells + (room - plan.budget), style);
    }
    return built.put(column, name, room, style);
}

fn rowLine(arena: Allocator, state: *const State, at: usize, width: u16, caps: Caps, frame: u64) error{OutOfMemory}!Line {
    var built: Spans = .of(arena, caps, width);
    const index = state.order.items[at];
    const row = &state.rows.items[index];
    const node = state.nodes.items[index];
    const quiet = classOf(state, row).quiet;
    const rule = markRule(state, row);
    const flash = row.flash_until_ms > state.now_ms;
    const background: Background = if (flash) .hover else .ground;
    built.begin();
    const activity = rowActivity(state, at, caps);
    var age_buffer: [8]u8 = undefined;
    const age: []const u8 = if (rowAge(state, row, activity)) |elapsed| elapsed.text(&age_buffer, state.now_ms) else switch (activity) {
        .none, .spin => "",
        .held => |word| word,
    };
    const title_floor: usize = 24;
    const min_title_with_suffix: usize = 3;
    const mark_and_gap: usize = 2;
    const inset: usize = 1;
    const row_width: usize = width;
    const parent = node.descendants != 0;
    const folded = parent and isFolded(state, row.reference);
    const arrow = if (!parent) "" else if (folded)
        (if (caps.unicode) "▸" else ">")
    else
        (if (caps.unicode) "▾" else "v");
    const counted = if (parent) try std.fmt.allocPrint(arena, "{s} {d}", .{ arrow, node.descendants }) else "";
    const attention_badge = if (folded and node.attention != 0) try std.fmt.allocPrint(arena, " {s} {d} ?", .{ glyph_set.of(caps.unicode).dot, node.attention }) else "";
    const archived = if (row.archive_state == .archived and state.archive != .archived)
        try std.fmt.allocPrint(arena, " {s} archived", .{glyph_set.of(caps.unicode).dot})
    else
        "";
    const counted_cells = built.measure(counted);
    const attention_cells = built.measure(attention_badge);
    const archived_cells = built.measure(archived);
    const sidebar = state.sidebar != null;
    const count_slot: usize = "> 999".len;
    const age_slot: usize = 1 + duration_text.max_one_bytes;
    const compact_width = 2 * inset + mark_and_gap + title_floor + 1 + count_slot;
    const reserved = if (sidebar) @min(age_slot, row_width -| compact_width) else 0;
    const count_width = if (sidebar and parent) @max(count_slot, counted_cells) else counted_cells;
    const badge_cells = archived_cells + count_width + @intFromBool(parent) + attention_cells;
    const minimum = 2 * inset + mark_and_gap + (if (sidebar) min_title_with_suffix else title_floor) + badge_cells;
    const depth_budget = (row_width -| reserved -| minimum) / 2;
    const depth: usize = @min(node.depth, depth_budget);

    const tight = parent and row_width < (if (sidebar) 2 * inset + mark_and_gap + count_slot + 2 else minimum + age_slot);
    const end = row_width -| (if (tight) @as(usize, 0) else inset);
    const origin = if (tight and end < inset + mark_and_gap + title_floor + badge_cells) 0 else inset;
    const mark_at = origin + depth * 2;
    const mark = marks.get(rowMark(state, row));
    const glyph = switch (activity) {
        .spin => spinner[frame % spinner.len],
        .held, .none => if (caps.unicode) mark.unicode else mark.ascii,
    };
    var words: [work_line.max_words_bytes]u8 = undefined;
    const progress = workLine(&words, state, row);
    const colour = if (progress) |line| switch (line.tone) {
        .normal => rule.colour,
        .quiet => Colour.quiet,
        .attention => Colour.attention,
    } else rule.colour;
    const disclosure = if (counted_cells <= end -| mark_at -| mark_and_gap -| 2) counted else arrow;
    const disclosure_cells = built.measure(disclosure);
    const show_mark = !parent or end > mark_at + mark_and_gap + disclosure_cells;
    if (show_mark) _ = try built.put(mark_at, glyph, 1, .{ .colour = colour, .background = background, .dim = quiet });
    const start_name = if (show_mark) mark_at + mark_and_gap else 0;
    const room = end -| start_name;
    const disclosure_gap: usize = @intFromBool(parent and room >= disclosure_cells + 3);
    const slot = if (sidebar and room >= count_width + disclosure_gap + 1) count_width else disclosure_cells;
    const disclosure_room = slot + disclosure_gap;
    const unsuffixed = room -| disclosure_room -| reserved;
    const keep_archived = archived_cells <= unsuffixed -| min_title_with_suffix;
    const remaining = unsuffixed - if (keep_archived) archived_cells else 0;
    const keep_attention = attention_cells <= remaining -| min_title_with_suffix;
    const title_room = remaining - if (keep_attention) attention_cells else 0;
    const named = title(state, row).text;
    const name = if (row.archive_state == .archiving) try std.fmt.allocPrint(arena, "[Archiving] {s}", .{named}) else named;
    const required_title = @min(title_room, if (sidebar) min_title_with_suffix else title_floor, built.measure(name));
    const age_cells = built.measure(age);
    const age_room = if (parent and activity != .held) age_slot else age_cells + 1;
    const held_before_count = sidebar and parent and activity == .held;
    const available = if (held_before_count) title_room else title_room + reserved;
    const show_age = age_cells != 0 and available >= required_title + age_room and
        (!sidebar or activity == .held or reserved == age_slot);
    const name_room = if (show_age) @min(title_room, available - age_room) else title_room;
    const name_style: Style = .{ .session_title = true, .colour = if (rowOpen(state, row)) .strong else .normal, .background = background, .dim = quiet };
    const used = if (state.sidebar != null and row.archive_state != .archiving)
        try sidebarName(&built, start_name, name, name_room, name_style)
    else
        try built.put(start_name, name, name_room, name_style);
    var suffix_at = start_name + used;
    const suffix_style: Style = .{ .colour = .quiet, .background = background, .dim = quiet };
    if (keep_archived and archived_cells != 0) suffix_at += try built.put(suffix_at, archived, archived_cells, suffix_style);
    const show_attention = keep_attention and attention_cells != 0;
    const attention_style: Style = .{ .colour = .attention, .background = background };
    if (sidebar and show_attention) _ = try built.put(suffix_at, attention_badge, attention_cells, attention_style);

    const disclosure_at = if (sidebar and parent)
        end -| reserved -| slot
    else
        suffix_at + disclosure_gap;
    if (show_age and held_before_count) try built.putRight(disclosure_at - 1, age, suffix_style);
    const disclosure_used = try built.put(disclosure_at, disclosure, disclosure_cells, suffix_style);
    var regions: []const Region = &.{};
    if (disclosure_used != 0) regions = try arena.dupe(Region, &.{.{
        .start = @intCast(disclosure_at),
        .end = @intCast(disclosure_at + disclosure_used),
        .target = .{ .fold = .{ .reference = row.reference, .folded = !folded } },
    }});
    if (!sidebar and show_attention) _ = try built.put(disclosure_at + disclosure_used, attention_badge, attention_cells, attention_style);
    if (show_age and !held_before_count) _ = try built.put(end - age_cells, age, age_cells, suffix_style);
    return .{
        .segments = try segmentsOf(arena, try built.finish(), width, .{ .background = background, .dim = quiet }),
        .target = .{ .open = row.reference },
        .alternate = .{ .pin = .{ .reference = row.reference, .pinned = row.pin_order == null } },
        .regions = regions,
        .spins = activity == .spin,
    };
}

pub fn headerSegments(arena: Allocator, state: *const State, width: u16, caps: Caps) error{OutOfMemory}![]const Segment {
    const trouble = band(state) orelse return &.{};
    var built: Spans = .of(arena, caps, width);
    return segmentsOf(arena, try providerBand(&built, trouble, state.now_ms), width, .{});
}

pub fn controls(arena: Allocator, state: *const State, keys_in_list: bool, width: u16, caps: Caps) error{OutOfMemory}!Line {
    var built: Spans = .of(arena, caps, width);
    built.begin();
    var regions: [4]Region = undefined;
    var region_count: usize = 0;
    const drop = dropTarget(state);
    const dropping = drop != null and std.meta.eql(drop, state.carry.over);
    inline for (.{ .{ "Chats", Selection.sessions, ArchiveFilter.active, Click.sessions }, .{ "Archived", Selection.archived, ArchiveFilter.archived, Click.archived } }, 0..) |tab, index| {
        const start = text_column + index * ("Chats".len + 2);
        const active = state.archive == tab[2];
        const target = drop != null and std.meta.eql(drop.?, tab[3]);
        const look = lit.control(.{ .cursor = lit.cursor(state.cursor.selected == tab[1], keys_in_list), .active = active, .drop = if (!target) .none else if (dropping) .armed else .near });
        const cue = target and width > start + 1;
        const hit_start = start - @as(usize, @intFromBool(cue));
        try built.pad(hit_start, .{});
        if (cue) _ = try built.put(hit_start, ">", 1, .{ .colour = if (dropping) .strong else .quiet, .bold = dropping });
        const cells = try built.put(start, tab[0], width -| 1 -| start, .{
            .colour = if (look.emphasis) .strong else .quiet,
            .bold = look.emphasis,
            .underline = look.underline,
            .background = switch (look.tint) {
                .none => .ground,
                .hover => .hover,
                .selection => .selection,
            },
        });
        if (cells > 0) {
            regions[region_count] = .{ .start = @intCast(hit_start), .end = @intCast(start + cells), .target = tab[3] };
            region_count += 1;
        }
    }
    const gap = 2;
    const taken = text_column + "Chats".len + gap + "Archived".len;
    const open = state.searchPresentation() != null;
    const search: Button = .{ .icon = if (open) (if (caps.unicode) "✕" else "x") else if (caps.unicode) "⌕" else "S", .word = if (open) "Close" else "Search", .room = "Search".len };
    const new: Button = .{ .icon = if (caps.unicode) new_icon else "+", .word = "New", .room = "New".len };
    const worded = state.sidebar == null and width -| 1 -| new.cells(true) -| 3 -| search.cells(true) >= taken + gap;
    const new_at = width -| 1 -| new.cells(worded);
    const search_at = new_at -| @as(usize, if (worded) 3 else 2) -| search.cells(worded);
    const plus = lit.control(.{ .cursor = lit.cursor(state.cursor.selected == .new_session, keys_in_list) });
    if (search_at >= taken + gap and search_at + search.cells(worded) < new_at) {
        regions[region_count] = try search.put(&built, search_at, worded, false, .search);
        region_count += 1;
    }
    if (new_at >= taken + gap) {
        regions[region_count] = try new.put(&built, new_at, worded, plus.underline, .new_session);
        region_count += 1;
    }
    return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .regions = try arena.dupe(Region, regions[0..region_count]) };
}

pub fn selectionControls(arena: Allocator, state: *const State, width: u16, caps: Caps) error{OutOfMemory}!Line {
    var built: Spans = .of(arena, caps, width);
    built.begin();
    if (restoreTarget(state)) |ref| {
        const button: Button = .{ .icon = "R", .word = "Restore", .room = "Restore".len };
        const worded = width >= button.cells(true);
        const at = @min(text_column, width -| button.cells(worded));
        if (width == 0) return .{ .segments = &.{} };
        const region = try button.put(&built, at, worded, false, .{ .restore = ref });
        return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .regions = try arena.dupe(Region, &.{region}) };
    }
    const operation = state.pinOperation();
    const pin: []const u8 = if (operation == .unpin) "Unpin" else "Pin";
    const buttons = [_]Button{
        .{ .icon = "A", .word = "Archive", .room = "Archive".len },
        .{ .icon = "P", .word = pin, .room = pin.len },
        .{ .icon = "X", .word = "Stop", .room = "Stop".len },
    };
    const operations = [_]Multi.Operation{ .archive, operation, .stop };
    var regions: [buttons.len]Region = undefined;
    const words = buttons[0].cells(true) + buttons[1].cells(true) + buttons[2].cells(true);
    const worded = width >= words + 2;
    const cells = if (worded) words else buttons.len;
    const gap: usize = @min(3, (width -| cells) / 2);
    var at: usize = @min(text_column, width -| (cells + gap * 2));
    var count: usize = 0;
    for (buttons, operations) |button, op| {
        if (at >= width) break;
        regions[count] = try button.put(&built, at, worded, false, .{ .bulk = op });
        count += 1;
        at += button.cells(worded) + gap;
    }
    return .{ .segments = try segmentsOf(arena, try built.finish(), width, .{}), .regions = try arena.dupe(Region, regions[0..count]) };
}

const Button = struct {
    icon: []const u8,
    word: []const u8,
    room: usize,

    fn cells(self: Button, worded: bool) usize {
        return if (worded) 2 + self.room else 1;
    }

    fn put(self: Button, built: *Spans, at: usize, worded: bool, underline: bool, target: Target) error{OutOfMemory}!Region {
        try built.pad(at, .{});
        _ = try built.put(at, self.icon, 1, .{ .colour = .ink, .bold = true, .underline = underline });
        if (worded) _ = try built.put(at + 2, self.word, self.word.len, .{ .colour = .ink, .underline = underline });
        return .{ .start = @intCast(at), .end = @intCast(at + self.cells(worded)), .target = target };
    }
};

pub const LaunchChoice = union(enum) { reopen: Reference, compose, wait };

pub fn chooseLaunch(intent: LaunchIntent, default: ?Default, rows: []const Row) LaunchChoice {
    const reference = switch (intent) {
        .defaults => newestEmpty(rows, null),
        .named => if (default != null) null else return .wait,
        .explicit_session, .restoring => unreachable,
    };
    return if (reference) |found| .{ .reopen = found } else .compose;
}

pub fn newestEmpty(rows: []const Row, binding: ?Default) ?Reference {
    var newest: ?*const Row = null;
    for (rows) |*row| {
        if (!row.listed or row.archive_state == .archived or row.first != null) continue;
        if (binding) |want| if (!Provider.eqlOptional(row.provider, want.provider) or !row.model.eql(want.model.slice())) continue;
        if (newest == null or row.created_at > newest.?.created_at or
            (row.created_at == newest.?.created_at and std.mem.order(u8, &row.reference, &newest.?.reference) == .gt)) newest = row;
    }
    return if (newest) |row| row.reference else null;
}

pub fn footerShown(state: *const State) bool {
    return state.pending_footer or footerRight(state).len > 0 or footerNotice(state) != null;
}

pub fn footerRight(state: *const State) []const u8 {
    if (state.upgrade.takesEscape()) return "esc cancels";
    return "";
}

pub fn footerNotice(state: *const State) ?state_marks.Say {
    if (state.notice) |*notice| return notice.said();
    if (state.opening.visible() and state.held_origin == null) return .quiet(@import("session_notice.zig").opening_not_ready.words);
    return null;
}

fn segmentsOf(arena: Allocator, spans: []const Span, width: u16, fill: Style) error{OutOfMemory}![]const Segment {
    const segments = try arena.alloc(Segment, spans.len * 2 + 1);
    var count: usize = 0;
    var column: usize = 0;
    for (spans) |span| {
        if (span.column > column) {
            segments[count] = .{ .text = try blankCells(arena, span.column - column), .style = fill };
            count += 1;
        }
        segments[count] = .{ .text = span.text, .style = span.style };
        count += 1;
        column = @as(usize, span.column) + span.cells;
    }
    if (width > column) {
        segments[count] = .{ .text = try blankCells(arena, width - column), .style = fill };
        count += 1;
    }
    return segments[0..count];
}

fn blankCells(arena: Allocator, cells: usize) error{OutOfMemory}![]const u8 {
    const bytes = try arena.alloc(u8, cells);
    @memset(bytes, ' ');
    return bytes;
}

fn title(state: *const State, row: *const Row) session_line.Name {
    if (row.first == null and !row.unreadable) return .{ .text = new_session_name, .hint = false };
    return session_line.name(if (row.label) |*text| text.slice() else null, state.lineOf(row), &row.reference);
}

const Age = union(enum) {
    elapsed: u64,
    remaining: u64,

    fn seconds(self: Age, now_ms: u64) u64 {
        return switch (self) {
            .elapsed => |since| now_ms / 1000 -| since,
            .remaining => |until| until -| now_ms / 1000,
        };
    }

    fn text(self: Age, buffer: *[8]u8, now_ms: u64) []const u8 {
        const duration = self.seconds(now_ms);
        if (duration < 60) return switch (self) {
            .elapsed => "now",
            .remaining => "under a minute",
        };
        return duration_text.one(buffer[0..duration_text.max_one_bytes], duration);
    }

    fn nextAt(self: Age, now_ms: u64) ?u64 {
        const duration = self.seconds(now_ms);
        if (duration < 60) return switch (self) {
            .elapsed => |since| (since +| 60) *| 1000,
            .remaining => |until| until *| 1000,
        };
        return switch (self) {
            .elapsed => |since| duration_text.nextElapsedMs(since, duration, .single),
            .remaining => |until| duration_text.nextCountdownMs(until *| 1000, duration, .single),
        };
    }
};

const test_now_s = 1_792_937_000;

fn testInit(state: *State, options: State.Options) error{OutOfMemory}!void {
    state.init(try .create(std.testing.allocator), options);
}

fn testRelease(state: *State) void {
    state.rowStorage().destroy(std.testing.allocator);
}

fn testState() error{OutOfMemory}!State {
    var state: State = undefined;
    try testInit(&state, .{ .home = "/home/d" });
    errdefer testRelease(&state);
    try testPolling(&state, test_now_s * 1000, .{ .instance = testToken(0).instance, .started_at = test_now_s, .slots = 2, .slots_in_use = 0 });
    return state;
}

pub fn testPolling(state: *State, now_ms: u64, facts: Host) error{OutOfMemory}!void {
    _ = try step(state, .{ .host = facts });
    const dial = dialOf(try step(state, .{ .tick = now_ms })).?;
    const asked = probeOf(try step(state, .{ .link = .{ .dialed = .{ .ticket = dial, .outcome = .{ .refused = .no_line_route } } } })).?;
    _ = try step(state, .{ .host_seen = .{ .ticket = asked, .seen = .up, .instance = facts.instance, .start_available = false } });
    std.debug.assert(state.walk.phase == .walking);
}

fn dialOf(effects: Effects) ?host_link.Ticket {
    for (effects.slice()) |effect| if (effect == .link and effect.link == .dial) return effect.link.dial.ticket;
    return null;
}

fn probeOf(effects: Effects) ?host_link.Ticket {
    for (effects.slice()) |effect| if (effect == .read_host) if (effect.read_host) |ticket| return ticket;
    return null;
}

pub fn testLinkDue(state: *const State) u64 {
    return host_link.deadline(&state.link).?;
}

pub fn testWalk(state: *State) error{OutOfMemory}!Effects {
    var last: Effects = .{};
    if (state.walk.phase == .walking) return last;
    state.listSoon(&last);
    for (0..8) |_| {
        if (state.walk.phase == .walking) return last;
        if (probeOf(last) orelse host_link.testProbe(&state.link)) |asked| {
            last = try step(state, .{ .host_seen = .{ .ticket = asked, .seen = .up, .instance = state.read_instance.?, .start_available = false } });
        } else if (state.link.link == .idle) {
            last = try step(state, .{ .tick = state.now_ms });
        } else if (dialOf(last)) |dial| {
            last = try step(state, .{ .link = .{ .dialed = .{ .ticket = dial, .outcome = .{ .refused = .no_line_route } } } });
        } else if (host_link.deadline(&state.link)) |due| {
            last = try step(state, .{ .tick = @max(due, state.now_ms) });
        } else break;
    }
    std.debug.assert(state.walk.phase == .walking);
    return last;
}

fn testToken(generation: u64) Token {
    return .{ .instance = @splat(0xab), .generation = generation };
}

fn bounded(comptime capacity: usize, text: []const u8) Bounded(capacity) {
    return Bounded(capacity).from(text) catch unreachable;
}

const test_first: content_value.Value = .{ .text = .{ .length = 5, .digest = @splat(0xa1) } };

const TestSession = struct {
    read_version: Token = testToken(0),
    creator: ?Reference = null,
    archive_state: ArchiveState = .active,
    archive_seq: ?u64 = null,
    pin_order: ?@import("session_pin.zig").PinOrder = null,
    label: ?[]const u8 = null,
    provider: Provider = pn(.codex),
    model: []const u8 = "gpt-6-luna",
    first: ?First = .{ .position = 1, .admission = 4, .sender = null, .content = test_first },
    yours: bool = false,
    turn: ?u64 = null,
    first_action: ?u64 = null,
    state_change_at: ?u64 = null,
    subtree_state_change_at: ?u64 = null,
    descendant_count: u64 = 0,
    descendant_needs_you_count: u64 = 0,
};

fn session(ref: *const [6]u8, state: WorkState, options: TestSession) Listed {
    const standing = session_work.standing(state.asOf(test_now_s * 1000), false);
    return .{
        .reference = ref.*,
        .creator = options.creator,
        .read_version = options.read_version,
        .archive_state = options.archive_state,
        .archive_seq = options.archive_seq,
        .pin_order = options.pin_order,
        .provider = options.provider,
        .model = options.model,
        .label = options.label,
        .state = state,
        .state_change_at = options.state_change_at orelse state.since(),
        .subtree_state_change_at = options.subtree_state_change_at orelse options.state_change_at orelse state.since(),
        .descendant_count = options.descendant_count,
        .descendant_needs_you_count = options.descendant_needs_you_count,
        .turn = options.turn,
        .first_action = options.first_action,
        .actions = .{ .stop = switch (std.meta.activeTag(state)) {
            .pending, .working, .retrying, .tool, .approval => true,
            else => false,
        }, .decide = if (standing == .needs_you) options.first_action orelse 1 else null },
        .first = options.first,
        .from_person_at = if (options.yours) test_now_s - 3600 else null,
    };
}

fn fixtureWork(value: session_work.Work) session_work.Work {
    var work = value;
    work.actions.stop = switch (std.meta.activeTag(work.state)) {
        .pending, .working, .retrying, .tool, .approval => true,
        else => false,
    };
    work.actions.decide = if (session_work.standing(work.state, false) == .needs_you) work.first_action orelse 1 else null;
    return work;
}

fn ago(seconds: u64) WorkState.Since {
    return .{ .since = test_now_s - seconds };
}

fn opened(rows: []const Listed) !State {
    var state = try testState();
    errdefer testRelease(&state);
    _ = try respond(&state, .full, testToken(1), rows);
    return state;
}

fn respond(state: *State, delta: Delta, since: Token, rows: []const Listed) !Effects {
    const restarts = state.full_restarts;
    const effects = try answerWalk(state, delta, since, rows);
    if (state.full_restarts == restarts) return effects;
    return answerWalk(state, delta, since, rows);
}

fn answerWalk(state: *State, delta: Delta, since: Token, rows: []const Listed) !Effects {
    var at: usize = 0;
    while (true) {
        const end = @min(at + max_page_rows, rows.len);
        const last: ?Answer = if (end == rows.len) .{ .delta = delta, .since = since } else null;
        var stamped: [max_page_rows]Listed = undefined;
        for (rows[at..end], stamped[0 .. end - at]) |row, *copy| {
            copy.* = row;
            if (copy.read_version.generation == 0) copy.read_version = since;
        }
        const effects = try step(state, .{ .list = .{ .page = .{ .rows = stamped[0 .. end - at], .answer = last } } });
        if (end == rows.len) return effects;
        try std.testing.expect(effects.slice()[0] == .continue_list);
        for (effects.slice()[1..]) |effect| try std.testing.expect(effect == .read_first_lines);
        at = end;
    }
}

pub fn testWalkTo(state: *State, stale: bool) !void {
    if (state.walk.stale == stale) return;
    const now_ms = state.now_ms;
    _ = try testWalk(state);
    state.now_ms = now_ms;
    if (stale) _ = try step(state, .{ .list = .failed }) else _ = try respond(state, .not_modified, state.walk.token().?, &.{});
}

fn refresh(state: *State, delta: Delta, since: Token, rows: []const Listed) !Effects {
    if (state.walk.phase != .walking) {
        const asked = if (host_link.reads(&state.link)) try step(state, .{ .tick = state.now_ms + list_interval_ms }) else try testWalk(state);
        try std.testing.expect(hasEffect(asked, .list));
    }
    return respond(state, delta, since, rows);
}

fn clickRow(state: *State, reference: Reference) !Effects {
    const selected = state.cursor.selected;
    const target: Click = .{ .open = reference };
    try expectEffects(&.{}, try step(state, .{ .clicked = .{ .target = target } }));
    try std.testing.expectEqual(selected, state.cursor.selected);
    return step(state, .{ .pointer = .{ .over = target, .phase = .released } });
}

fn press(state: *State, action: Action) !Effects {
    return step(state, .{ .input = .{ .key = .{ .action = action } } });
}
fn submit(state: *State) !Effects {
    return step(state, .{ .input = .{ .key = .enter } });
}

fn tickPast(state: *State, now_ms: u64) !Effects {
    const facts_due = !state.left and now_ms >= state.facts_due_ms;
    const all = try step(state, .{ .tick = now_ms });
    var rest: Effects = .{};
    var facts = false;
    for (all.slice()) |effect| {
        if (effect == .read_host and effect.read_host == null and facts_due and !facts) facts = true else rest.add(effect);
    }
    try std.testing.expectEqual(facts_due, facts);
    return rest;
}

const some_ticket: host_link.Ticket = .{ .slot = .host_read, .epoch = 0 };

fn expectCommand(comptime kind: Mutation, expected: @FieldType(@FieldType(Effect, @tagName(kind)), "target"), actual: Effects) !RequestOrigin {
    try std.testing.expectEqual(@as(usize, 1), actual.len);
    const effect = actual.slice()[0];
    try std.testing.expectEqualStrings(@tagName(kind), @tagName(effect));
    const issued = switch (kind) {
        .stop => effect.stop,
        .stop_action => effect.stop_action,
        .pin => effect.pin,
        .archive => effect.archive,
    };
    try std.testing.expectEqual(expected, issued.target);
    return issued.origin;
}

fn expectEffects(expected: []const Effect, actual: Effects) !void {
    const effects = actual.slice();
    try std.testing.expectEqual(expected.len, effects.len);
    for (expected, effects) |want, got| {
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .list => |request| {
                try std.testing.expectEqual(request.since, got.list.since);
                try std.testing.expectEqual(request.archive, got.list.archive);
            },
            .read_first_lines => |reads| {
                try std.testing.expectEqual(reads.len, got.read_first_lines.len);
                for (reads.slice(), got.read_first_lines.slice()) |a, b| {
                    try std.testing.expectEqualStrings(&a.reference, &b.reference);
                    try std.testing.expectEqual(a.position, b.position);
                    try std.testing.expectEqual(a.admission, b.admission);
                }
            },
            .read_archived => |read| try std.testing.expect(std.meta.eql(read, got.read_archived)),
            .open => |selected| try std.testing.expect(std.meta.eql(selected, got.open)),
            .stop, .stop_action, .pin, .archive => try std.testing.expect(std.meta.eql(want, got)),
            .read_host => |ticket| try std.testing.expectEqual(ticket == null, got.read_host == null),
            .choose_startup_model => |provider| try std.testing.expect(provider.eql(got.choose_startup_model)),
            .list_models => |mode| try std.testing.expectEqual(mode, got.list_models),
            .continue_list, .cancel_upgrade, .open_settings, .open_search, .focus_chat, .new_session, .exit, .link, .compose_kept, .drop_prospect => {},
            .compose => |binding| {
                const actual_binding = got.compose;
                try std.testing.expectEqual(binding == null, actual_binding == null);
                if (binding) |expected_binding| try std.testing.expect(expected_binding.eql(&actual_binding.?));
            },
        }
    }
}

test "SUI-172 an attention notice starts with the sign and the other tones carry none" {
    var state = try opened(&.{session("aaaaaa", .{ .idle = ago(1) }, .{})});
    defer testRelease(&state);
    for (std.enums.values(Colour)) |colour| {
        state.say(colour, "Select {s}.", .{"a chat"});
        var expected: [32]u8 = undefined;
        const sign = if (colour == .attention) state_marks.attention_sign else "";
        try say_text.expect(try std.fmt.bufPrint(&expected, "{s}Select a chat.", .{sign}), state.notice.?.said());
        try std.testing.expectEqual(colour, state.notice.?.colour);
    }
}

fn expectNotice(state: *State, expected: ?[]const u8) !void {
    if (expected) |text| {
        const notice = state.notice orelse return error.TestExpectedNotice;
        try say_text.expect(text, notice.said());
    } else if (state.notice) |*notice| try std.testing.expectEqualStrings("", notice.text());
}

fn expectSelected(state: *const State, expected: *const [6]u8) !void {
    try std.testing.expectEqualStrings(expected, &(if (state.cursor.selected == .session) state.cursor.selected.session else return error.TestExpectedSelection));
}

fn screenText(state: *State, width: u16, height: u16, caps: Caps) ![]u8 {
    return frameText(state, width, height, caps, 0);
}

const Frame = struct {
    arena: std.heap.ArenaAllocator,
    lines: []const []const Segment,

    list: []const []const Segment,
    caps: Caps,
    fn of(state: *State, width: u16, height: u16, caps: Caps, frame: u64) !Frame {
        try expectEffects(&.{}, try step(state, .{ .layout = .{ .size = .{ .width = width, .height = height } } }));
        var self: Frame = .{ .arena = .init(std.testing.allocator), .lines = &.{}, .list = &.{}, .caps = caps };
        errdefer self.arena.deinit();
        const gpa = self.arena.allocator();
        const top = try headerSegments(gpa, state, width, caps);
        const list_count = Lines.count(state);
        const lines = try gpa.alloc([]const Segment, top.len + list_count + max_notice_rows + 2);
        var count: usize = 0;
        var start: usize = 0;
        for (top, 0..) |segment, at| if (std.mem.eql(u8, segment.text, "\n")) {
            lines[count] = top[start..at];
            count += 1;
            start = at + 1;
        };
        if (top.len != 0) {
            lines[count] = top[start..];
            count += 1;
        }
        const first = count;
        lines[count] = (try controls(gpa, state, true, width, caps)).segments;
        count += 1;
        var list_at: usize = 0;
        while (list_at < Lines.count(state)) : (list_at += 1) {
            lines[count] = ((try Lines.at(gpa, state, list_at, width, caps, frame)).?).segments;
            count += 1;
        }
        const last = count;
        if (try noticeSegments(gpa, state, width, caps)) |notice| {
            var start_: usize = 0;
            for (notice, 0..) |segment, at| if (std.mem.eql(u8, segment.text, "\n")) {
                lines[count] = notice[start_..at];
                count += 1;
                start_ = at + 1;
            };
            lines[count] = notice[start_..];
            count += 1;
        }
        self.lines = lines[0..count];
        self.list = lines[first..last];
        return self;
    }

    fn deinit(self: *Frame) void {
        self.arena.deinit();
    }

    fn text(self: *const Frame) ![]u8 {
        return textOf(self.lines);
    }

    fn textOf(lines: []const []const Segment) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        errdefer out.deinit();
        for (lines, 0..) |line, at| {
            if (at != 0) try out.writer.writeByte('\n');
            for (line) |segment| try out.writer.writeAll(segment.text);
        }
        const all = try out.toOwnedSlice();
        defer std.testing.allocator.free(all);
        var trimmed: std.Io.Writer.Allocating = .init(std.testing.allocator);
        errdefer trimmed.deinit();
        var rows = std.mem.splitScalar(u8, all, '\n');
        var first = true;
        while (rows.next()) |row| : (first = false) {
            if (!first) try trimmed.writer.writeByte('\n');
            try trimmed.writer.writeAll(std.mem.trimEnd(u8, row, " "));
        }
        return trimmed.toOwnedSlice();
    }

    fn styleAt(self: *Frame, row: usize, column: usize) ?Style {
        if (row >= self.lines.len) return null;
        var at: usize = 0;
        for (self.lines[row]) |segment| {
            at += gwidth.gwidth(segment.text, self.caps.width);
            if (column >= at) continue;
            const blank = std.mem.trim(u8, segment.text, " ").len == 0;
            return if (blank and std.meta.eql(segment.style, Style{})) null else segment.style;
        }
        return null;
    }
};

fn frameText(state: *State, width: u16, height: u16, caps: Caps, frame: u64) ![]u8 {
    var shown: Frame = try .of(state, width, height, caps, frame);
    defer shown.deinit();
    return shown.text();
}

const mixed = [_]Listed{
    session("k7m2qx", .{ .working = ago(40) }, .{ .label = "Fix the flaky resize test", .yours = true }),
    session("h8q2mz", .{ .finished = ago(12 * 60) }, .{ .yours = true }),
    session("r4t9vw", .{ .approval = ago(3 * 60) }, .{ .label = "Review PR 412", .yours = true }),
    session("a1b2c3", .{ .tool = .{ .since = test_now_s - 60, .call = 0, .description = bounded(session_work.max_description_bytes, "Run the logic tests"), .running = 1, .approvals = 0 } }, .{ .label = "Find why store tests fail" }),
    session("b2c3d4", .{ .working = ago(2 * 60) }, .{ .label = "Profile the curl send queue" }),
    session("c3d4e5", .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = (test_now_s + 12) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_error"), .attempt = 2 } }, .{ .label = "Audit permission paths" }),
    session("d4e5f6", .{ .pending = ago(5) }, .{ .label = "Trace Host shutdown order" }),
    session("e5f6g7", .{ .stopping = ago(8) }, .{ .label = "List unused build steps" }),
    session("f6g7h8", .{ .working = ago(90) }, .{ .first = .{ .position = 1, .admission = 9, .sender = "k7m2qx".*, .content = test_first } }),
    session("g7h8j9", .{ .idle = ago(2 * 3600) }, .{ .label = "Check macOS socket cleanup" }),
    session("m1n2p3", .{ .finished = ago(20 * 60) }, .{ .label = "Explain provider output parsing" }),
    session("n2p3q4", .{ .finished = ago(45 * 60) }, .{ .label = "Find the commit that broke WAL" }),
    session("p3q4r5", .{ .finished = ago(3600) }, .{}),
    session("q4r5s6", .{ .finished = ago(3 * 3600) }, .{ .label = "Summarize the build cache study" }),
    session("s6t7v8", .{ .finished = ago(2 * 86400) }, .{ .label = "Check the release notes" }),
    session("v8w9x0", .{ .finished = ago(3 * 86400) }, .{ .label = "Count flaky tests" }),
    session("w9x0y1", .{ .finished = ago(4 * 86400) }, .{ .label = "Map the CI shards" }),
    session("t7v8w9", .{ .failed = .{ .since = test_now_s - 15 * 60, .code = bounded(session_work.max_code_bytes, "provider_output_invalid"), .resets_at = null } }, .{ .label = "Bisect the WAL regression", .first = .{ .position = 1, .admission = 2, .sender = "k7m2qx".*, .content = test_first } }),
    session("x0y1z2", .{ .stopped = .{ .since = test_now_s - 30 * 60, .cause = .stop } }, .{ .label = "Rename the session tables", .first = .{ .position = 1, .admission = 3, .sender = "zzzzzz".*, .content = test_first } }),
    session("y1z2a3", .{ .failed = .{ .since = test_now_s - 50 * 60, .code = bounded(session_work.max_code_bytes, "provider_http_500"), .resets_at = null } }, .{ .label = "Retry the flaky upload" }),
};

const kind_cases = [_]struct { state: WorkState, unicode: []const u8, ascii: []const u8, colour: Colour, stoppable: bool }{
    .{ .state = .{ .idle = ago(7200) }, .unicode = " ○ Write the notes                                                           2h", .ascii = " o Write the notes                                                           2h", .colour = .normal, .stoppable = false },
    .{ .state = .{ .pending = ago(5) }, .unicode = " ◌ Write the notes                                                          now", .ascii = " : Write the notes                                                          now", .colour = .quiet, .stoppable = true },
    .{ .state = .{ .working = ago(40) }, .unicode = " ◜ Write the notes", .ascii = " * Write the notes                                                      working", .colour = .ink, .stoppable = true },
    .{ .state = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = test_now_s * 1000 + 11_500, .cause = bounded(session_work.max_code_bytes, "provider_temporary_error"), .attempt = 2 } }, .unicode = " ◝ Write the notes                                                     retrying", .ascii = " * Write the notes                                                     retrying", .colour = .attention, .stoppable = true },
    .{ .state = .{ .tool = .{ .since = test_now_s - 75, .call = 0, .description = bounded(session_work.max_description_bytes, "Run the logic tests"), .running = 1, .approvals = 0 } }, .unicode = " ◜ Write the notes", .ascii = " * Write the notes                                                      working", .colour = .ink, .stoppable = true },
    .{ .state = .{ .approval = ago(3 * 60) }, .unicode = " ● Write the notes                                                           3m", .ascii = " ? Write the notes                                                           3m", .colour = .attention, .stoppable = true },
    .{ .state = .{ .stopping = ago(8) }, .unicode = " ◝ Write the notes                                                     stopping", .ascii = " * Write the notes                                                     stopping", .colour = .quiet, .stoppable = false },
    .{ .state = .{ .finished = ago(12 * 60) }, .unicode = "   Write the notes                                                          12m", .ascii = "   Write the notes                                                          12m", .colour = .mark, .stoppable = false },
    .{ .state = .{ .failed = .{ .since = test_now_s - 3 * 3600, .code = bounded(session_work.max_code_bytes, "provider_output_invalid"), .resets_at = null } }, .unicode = " × Write the notes                                                           3h", .ascii = " x Write the notes                                                           3h", .colour = .failure, .stoppable = false },
    .{ .state = .{ .stopped = .{ .since = test_now_s - 2 * 86400, .cause = .interruption } }, .unicode = " ▪ Write the notes                                                           2d", .ascii = " # Write the notes                                                           2d", .colour = .normal, .stoppable = false },
};

fn projectionCase4() !void {
    const due: WorkState = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = test_now_s * 1000 - 2_000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 2 } };
    var state = try opened(&.{session("k7m2qx", due, .{ .label = "Write the notes" })});
    defer testRelease(&state);
    state.cursor.selected = .new_session;
    const text = try screenText(&state, 80, 24, .{ .depth = .none });
    defer std.testing.allocator.free(text);
    const at = std.mem.indexOf(u8, text, "Write the notes").?;
    const start = std.mem.lastIndexOfScalar(u8, text[0..at], '\n').? + 1;
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
    try std.testing.expectEqualStrings(" ◌ Write the notes                                                          now", text[start..end]);
    try std.testing.expect(std.mem.indexOf(u8, text, " Active ·") == null);
    var screen = try Frame.of(&state, 80, 24, .{ .depth = .none }, 0);
    defer screen.deinit();
    try std.testing.expectEqual(Style{ .colour = .quiet, .dim = true }, screen.styleAt(1, 1).?);
}

fn projectionCase5() !void {
    var state = try opened(&mixed);
    defer testRelease(&state);
    const text = try screenText(&state, 80, 40, .{});
    defer std.testing.allocator.free(text);
    inline for (.{ " Needs you ·", " Yours ·", " Active ·", " Idle ·", " Finished ·", " Stopped or failed ·", " more" }) |heading| try std.testing.expect(std.mem.indexOf(u8, text, heading) == null);
    try std.testing.expect(std.mem.startsWith(u8, text, tab_row_80));
    try std.testing.expectEqual(mixed.len, Lines.count(&state));
}

fn expectOrder(state: *const State, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, state.order.items.len);
    for (expected, state.order.items) |label, index| try std.testing.expectEqualStrings(label, state.rows.items[index].label.?.slice());
}

test "SUI-100 creator tree uses served subtree facts and disjoint nested pins" {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(80) }, .{ .label = "Root", .subtree_state_change_at = test_now_s - 1, .descendant_count = 4294967300, .descendant_needs_you_count = 4 }),
        session("b4n8wd", .{ .approval = ago(20) }, .{ .label = "Pinned", .creator = "a1b2c3".*, .pin_order = 9, .descendant_count = 3, .descendant_needs_you_count = 2 }),
        session("c3d4e5", .{ .approval = ago(10) }, .{ .label = "Nested pin", .creator = "b4n8wd".*, .pin_order = 8, .descendant_count = 1, .descendant_needs_you_count = 1 }),
        session("d4e5f6", .{ .finished = ago(2) }, .{ .label = "Other root" }),
    });
    defer testRelease(&state);
    _ = try clickRow(&state, "b4n8wd".*);
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    _ = try clickRow(&state, "a1b2c3".*);
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    const text = try screenText(&state, 140, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Pinned ▸ 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 4294967296 · 1 ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Root").? < std.mem.indexOf(u8, text, "Other root").?);
    try creatorSnapshotCase();
    try creatorPagesCase();
    try creatorFilteredCase();
    try creatorEmptyCase();
    try creatorEdgesCase();
    try creatorClockCase();
    try creatorPinsCase();
    try creatorRootOrderCase();
    try creatorSenderOrderCase();
    try creatorQueuedOrderCase();
}

const stale_confirmations = [_]Opening.Result{
    .confirmed,
    .{ .failed = error.SessionNotConfigured },
    .{ .transport = error.ConnectionRefused },
    .{ .failed = error.Cancelled },
};

test "Session confirmation preserves fatal Store failures before discarding or replacing a read" {
    for ([_]Opening{ .idle, .{ .checking = .{ .reference = "aaaaaa".* } }, .{ .queued = "bbbbbb".* }, .draining }) |initial| {
        for ([_]bool{ false, true }) |transport| {
            var opening = initial;
            const result = Opening.Result.from(error.CanonicalStoreFailure, transport);
            const decision = opening.step(.{ .completed = result }, .{ .return_to = "cccccc".* });
            try std.testing.expectEqualDeep(Opening.Decision{ .clear_return = true, .search = .abandon, .action = .store_failure }, decision);
            try std.testing.expect(opening == .idle);
        }
    }
}

test "Session confirmation cancellation discards checking and queued choices until the single worker drains" {
    const first: Opening.Change = .{ .request = .{ .reference = "aaaaaa".* } };
    const next: Opening.Change = .{ .request = .{ .reference = "bbbbbb".* } };
    const link: Opening.Facts = .{ .return_to = "cccccc".* };
    for (stale_confirmations) |result| for ([_]bool{ false, true }) |queued| {
        var opening: Opening = .idle;
        try std.testing.expectEqualDeep(Opening.Decision{ .search = .abandon }, opening.step(.cancel, link));
        try std.testing.expectEqualDeep(Opening.Decision{}, opening.step(.{ .completed = result }, link));
        try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .start = "aaaaaa".* } }, opening.step(first, link));
        if (queued) try std.testing.expectEqualDeep(Opening.Decision{
            .cancel = true,
            .clear_return = true,
            .search = .abandon,
        }, opening.step(next, link));
        try std.testing.expectEqualDeep(Opening.Decision{ .cancel = !queued, .clear_return = true, .search = .abandon }, opening.step(.cancel, link));
        try std.testing.expectEqualDeep(Opening.Decision{ .search = .abandon }, opening.step(.cancel, .{}));
        try std.testing.expectEqualDeep(Opening.Decision{}, opening.step(.{ .completed = result }, link));
        try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .start = "bbbbbb".* } }, opening.step(next, .{}));
    };
}

test "Session confirmation replaces checking, queued and cancelled choices without losing a new search match" {
    const latest: Reference = "cccccc".*;
    const match: Opening.SearchTarget = .{ .match = .{ .session = latest, .position = 7, .ordinal = 3 } };
    const request: Opening.Change = .{ .request = .{ .reference = latest, .landing = match } };
    const Case = struct { before: ?Opening.Change, cancel: bool, clear_return: bool };
    for (stale_confirmations) |result| for ([_]Case{
        .{ .before = null, .cancel = true, .clear_return = true },
        .{ .before = .{ .request = .{ .reference = "bbbbbb".* } }, .cancel = false, .clear_return = true },
        .{ .before = .cancel, .cancel = false, .clear_return = false },
    }) |case| {
        var opening: Opening = .idle;
        _ = opening.step(.{ .request = .{ .reference = "aaaaaa".* } }, .{});
        if (case.before) |before| _ = opening.step(before, .{});
        try std.testing.expectEqualDeep(Opening.Decision{
            .cancel = case.cancel,
            .clear_return = case.clear_return,
            .search = .{ .land = match },
        }, opening.step(request, .{}));
        try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .start = latest } }, opening.step(.{ .completed = result }, .{}));
        try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .attach = .{ .reference = latest } } }, opening.step(.{ .completed = .confirmed }, .{}));
    };
}

test "Session confirmation keeps the search landing only when the outgoing Session accepts the switch" {
    const target: Opening.SearchTarget = .{ .session = "bbbbbb".* };
    const request: Opening.Change = .{ .request = .{ .reference = target.chat(), .landing = target } };
    const attached: Opening.Facts = .{ .attached = true };
    var opening: Opening = .idle;
    try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .open_peer = target.chat() }, .search = .{ .land = target } }, opening.step(request, attached));
    try std.testing.expectEqualDeep(Opening.Decision{ .search = .abandon }, opening.step(.peer_returned, attached));
    _ = opening.step(request, attached);
    try std.testing.expectEqualDeep(Opening.Decision{}, opening.step(.peer_returned, .{ .attached = true, .peer_pending = true }));
    try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .start = target.chat() } }, opening.step(.{ .request = .{ .reference = target.chat() } }, .{}));
    const link: Opening.Facts = .{ .return_to = "aaaaaa".* };
    try std.testing.expectEqualDeep(Opening.Decision{}, opening.step(.peer_returned, link));
    try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .attach = .{ .reference = target.chat() } } }, opening.step(.{ .completed = .confirmed }, link));
    try std.testing.expectEqualDeep(Opening.Decision{ .clear_return = true }, opening.step(.search_landed, link));
}

test "Session confirmation recovers a missing link once and reports other failures for the current destination" {
    const target = "bbbbbb".*;
    const back = "aaaaaa".*;
    const link: Opening.Facts = .{ .return_to = back };
    const request: Opening.Change = .{ .request = .{ .reference = target } };
    for ([_]Opening.Change{
        .{ .completed = .{ .failed = error.SessionNotFound } },
        .{ .completed = .{ .transport = error.SessionNotConfigured } },
        .{ .failed = .{ .reference = target, .err = error.SessionNotFound } },
    }) |missing| for ([_]bool{ false, true }) |reopened| {
        var opening: Opening = .idle;
        _ = opening.step(request, link);
        if (missing == .failed) _ = opening.step(.{ .completed = .confirmed }, link);
        try std.testing.expectEqualDeep(Opening.Decision{ .clear_return = true, .search = .abandon, .action = .{ .recover = back } }, opening.step(missing, link));
        if (reopened) {
            try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .attach = .{ .reference = back, .notice = Opening.missing_notice } } }, opening.step(.{ .completed = .confirmed }, .{}));
        } else {
            const failed: Opening.Change = .{ .completed = .{ .failed = error.SessionNotFound } };
            try std.testing.expectEqualDeep(Opening.Decision{ .search = .abandon, .action = .{ .fail = .{ .reference = back, .err = error.SessionNotFound } } }, opening.step(failed, .{}));
        }
    };
    var opening: Opening = .idle;
    try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .confirm_initial = target } }, opening.step(.{ .initial = target }, .{}));
    const unconfigured: Opening.Change = .{ .completed = .{ .failed = error.SessionNotConfigured } };
    try std.testing.expectEqualDeep(Opening.Decision{ .search = .abandon, .action = .{ .fail = .{ .reference = target, .err = error.SessionNotFound } } }, opening.step(unconfigured, .{}));
    _ = opening.step(request, link);
    const refused: Opening.Change = .{ .completed = .{ .transport = error.ConnectionRefused } };
    try std.testing.expectEqualDeep(Opening.Decision{ .action = .{ .diagnose_transport = .{ .reference = target, .err = error.ConnectionRefused } } }, opening.step(refused, link));
    const diagnosed: Opening.Change = .{ .failed = .{ .reference = target, .err = error.HostStopping } };
    try std.testing.expectEqualDeep(Opening.Decision{ .search = .abandon, .action = .{ .fail = diagnosed.failed } }, opening.step(diagnosed, link));
}

test "Session confirmation replaces the same Session without binding a stale visit or its Activity" {
    const ref = "aaaaaa".*;
    for (stale_confirmations) |late| for ([_]u64{ 3, 4 }) |ordinal| {
        var state = try testState();
        defer testRelease(&state);
        const first: Opening.SearchTarget = .{ .match = .{ .session = ref, .position = 9, .ordinal = 3 } };
        const next: Opening.SearchTarget = .{ .match = .{ .session = ref, .position = 9, .ordinal = ordinal } };
        const started = state.stepOpening(.{ .request = .{ .reference = ref, .landing = first } }, .{ .presented = .list });
        try std.testing.expectEqualDeep(Opening.Operation{ .start = ref }, started.action);
        try std.testing.expect(started.selection.?.hold == .list);
        var held = visits.Handoff.start(.list, true, null, 0).?;
        held.update(.{ .select = started.selection.?.visit });
        const pending: Opening.Facts = .{ .switching = true, .return_to = "bbbbbb".* };
        const reselected = state.stepOpening(.{ .request = .{ .reference = ref, .landing = next } }, pending);
        try std.testing.expect(reselected.cancel and !reselected.clear_return and reselected.action == .none);
        try std.testing.expect(state.attachedVisit(ref, held.view()) == null);
        held.update(.{ .select = reselected.selection.?.visit });
        const drained = state.stepOpening(.{ .completed = late }, pending);
        try std.testing.expectEqualDeep(Opening.Operation{ .start = ref }, drained.action);
        const confirmed = state.stepOpening(.{ .completed = .confirmed }, pending);
        const installed = state.attachedVisit(confirmed.action.attach.reference, held.view()).?;
        try std.testing.expectEqualDeep(next.activity(), installed.reveal);
        try std.testing.expect(installed.clear_return and installed.focus == null);
        try std.testing.expect(installed.binding.identity() != started.selection.?.visit.identity());
    };
}

test "overview visits bind the resident directly, reveal each selected hit, and retry with restored focus" {
    var state = try testState();
    defer testRelease(&state);
    const ref = "aaaaaa".*;
    const current: Opening.Facts = .{ .attached = true, .current = ref, .presented = .chat };
    const named = state.stepOpening(.{ .request = .{ .reference = ref, .landing = .{ .session = ref } } }, current);
    try std.testing.expect(named.action == .none and named.selection.?.bind and named.selection.?.hold == .none);
    const immediate = state.bindVisit(named.selection.?.visit, &ref, false).?;
    try std.testing.expect(immediate.focus == .chat and immediate.reveal == null);
    var held = visits.Handoff.start(.chat, false, ref, 0).?;
    try std.testing.expect(state.retryVisit(held.view()) == null);
    for ([_]u64{ 5, 5, 8 }) |at_position| {
        const goal: Opening.SearchTarget = .{ .match = .{ .session = ref, .position = at_position, .ordinal = 2 } };
        const picked = state.stepOpening(.{ .request = .{ .reference = ref, .landing = goal } }, current);
        try std.testing.expect(picked.action == .none and picked.selection.?.hold == .chat and picked.selection.?.bind);
        const visit = picked.selection.?.visit;
        if (held.view().visit) |old| try std.testing.expect(state.bindVisit(old, &ref, true) == null);
        held.update(.{ .select = visit });
        try std.testing.expect(state.bindVisit(visit, "bbbbbb", true) == null);
        const bound = state.bindVisit(visit, &ref, true).?;
        try std.testing.expectEqualDeep(goal.activity(), bound.reveal);
        try std.testing.expect(bound.focus == null);
    }
    const before = held.view().visit.?;
    held.update(.{ .restoring = true });
    const retry = state.retryVisit(held.view()).?;
    try std.testing.expect(state.bindVisit(before, &ref, true) == null);
    const retried = state.bindVisit(retry.visit, &ref, true).?;
    try std.testing.expectEqualDeep(before.activity(), retried.reveal);
    try std.testing.expect(retried.focus == .search);
    _ = state.stepOpening(.cancel, current);
    try std.testing.expect(state.bindVisit(retry.visit, &ref, true) == null);
    const peer = state.stepOpening(.{ .request = .{ .reference = "bbbbbb".* } }, current);
    try std.testing.expectEqualDeep(Opening.Operation{ .open_peer = "bbbbbb".* }, peer.action);
    try std.testing.expect(peer.selection == null);
}

test "overview cancellation chooses the resident, the committed chat, the list or the retained draft" {
    const ref = "aaaaaa".*;
    const chat = visits.Handoff.start(.chat, false, ref, 0).?.view();
    try std.testing.expect(Opening.cancelDestination(chat, ref, false).resident == .chat);
    try std.testing.expect(Opening.cancelDestination(chat, ref, true).resident == .search);
    const cold = Opening.cancelDestination(chat, null, false).restore;
    try std.testing.expect(cold.operation == .follow and !cold.composer);
    try std.testing.expectEqual(ref, cold.return_to.?);
    const attached = Opening.cancelDestination(chat, "bbbbbb".*, false).restore;
    try std.testing.expect(attached.operation == .detach and !attached.focus_search);
    try std.testing.expectEqual(ref, attached.return_to.?);
    const list = visits.Handoff.start(.list, false, null, 0).?.view();
    const browse = Opening.cancelDestination(list, null, false).restore;
    try std.testing.expect(browse.operation == .close and browse.focus_search and !browse.composer);
    const draft = visits.Handoff.start(.chat, false, null, 0).?.view();
    const back = Opening.cancelDestination(draft, "bbbbbb".*, false).restore;
    try std.testing.expect(back.operation == .detach and back.composer and back.return_to == null);
}

test "Session confirmation shows a notice and withholds stop only for a visible destination" {
    const listed = session("k7m2qx", .{ .working = ago(1) }, .{ .label = "Work" });
    var state = try opened(&.{listed});
    defer testRelease(&state);
    for ([_]Reference{ "aaaaaa".*, "bbbbbb".* }) |reference| {
        _ = state.stepOpening(.{ .request = .{ .reference = reference } }, .{});
        try std.testing.expectEqualStrings(@import("session_notice.zig").opening_not_ready.words, footerNotice(&state).?.words);
        try expectEffects(&.{}, try press(&state, .stop));
    }
    _ = state.stepOpening(.cancel, .{});
    try std.testing.expect(footerNotice(&state) == null);
    _ = try expectCommand(.stop, listed.reference, try press(&state, .stop));
}

test "SUI-21 opening a Session records its outcome as seen from the work state alone" {
    var state = try opened(&.{session("b4n8wd", .{ .idle = ago(20) }, .{ .label = "Pinned" })});
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = "b4n8wd".* });
    const work: session_work.Work = .{ .state = .{ .finished = ago(1) }, .turn = 2 };
    _ = try step(&state, .{ .observed = .{ .reference = "b4n8wd".*, .read_version = testToken(3), .work = work, .opening = true } });
    const seen = (try state.record("b4n8wd".*)).acknowledged.?;
    try std.testing.expectEqual(session_work.attention(work).?, seen);
    var quiet = try opened(&.{session("c5d9xe", .{ .idle = ago(20) }, .{ .label = "Quiet" })});
    defer testRelease(&quiet);
    _ = try step(&quiet, .{ .conversation = "c5d9xe".* });
    _ = try step(&quiet, .{ .observed = .{ .reference = "c5d9xe".*, .read_version = testToken(3), .work = fixtureWork(.{ .state = .{ .working = ago(1) } }), .opening = true } });
    try std.testing.expectEqual(@as(?attention.Attention, null), (try quiet.record("c5d9xe".*)).acknowledged);
}

fn creatorSnapshotCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(20) }, .{ .label = "Root", .subtree_state_change_at = test_now_s - 1, .descendant_count = 3, .descendant_needs_you_count = 2 }),
        session("b4n8wd", .{ .approval = ago(10) }, .{ .label = "Pinned", .creator = "a1b2c3".*, .pin_order = 7, .descendant_count = 1, .descendant_needs_you_count = 1 }),
    });
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = "b4n8wd".* });
    _ = try step(&state, .{ .observed = .{ .reference = "b4n8wd".*, .read_version = testToken(3), .work = fixtureWork(.{ .state = .{ .working = ago(1) } }), .opening = false } });
    _ = try clickRow(&state, "a1b2c3".*);
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    const text = try screenText(&state, 140, 24, .{ .depth = .none });
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 1 ·") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "◝ Pinned") != null);
}

fn creatorPagesCase() !void {
    var root = session("a1b2c3", .{ .working = ago(10) }, .{ .label = "Root", .descendant_count = 1 });
    var state = try opened(&.{root});
    defer testRelease(&state);
    _ = try clickRow(&state, root.reference);
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    root.read_version = testToken(2);
    root.descendant_count = 2;
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{root}, .answer = null } } });
    var text = try screenText(&state, 140, 24, .{});
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 1") != null);
    std.testing.allocator.free(text);
    root.descendant_count = 3;
    root.descendant_needs_you_count = 1;
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{root}, .restarts = true, .answer = null } } });
    text = try screenText(&state, 140, 24, .{});
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 1") != null);
    std.testing.allocator.free(text);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .changed, .since = testToken(2) } } } });
    text = try screenText(&state, 140, 24, .{});
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 3 · 1 ?") != null);
    std.testing.allocator.free(text);
    root.read_version = testToken(1);
    root.descendant_count = 7;
    _ = try refresh(&state, .changed, testToken(3), &.{root});
    text = try screenText(&state, 140, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Root ▸ 3 · 1 ?") != null);
}

test "SUI-101 creator tree folding and expansion" {
    try creatorFoldCase();
    try creatorHiddenOpenCase();
}

test "a defaults save moves the start once its file is saved, reports writing only a clean write, and fails a departure with its error" {
    const Case = struct { outcome: anyerror!void, left: bool, want: DefaultsWrite };
    const cases = [_]Case{
        .{ .outcome = {}, .left = false, .want = .{ .saved = true, .written = true, .departure = null } },
        .{ .outcome = {}, .left = true, .want = .{ .saved = true, .written = true, .departure = null } },
        .{ .outcome = error.PreferenceDirectorySyncFailed, .left = false, .want = .{ .saved = true, .written = false, .departure = null } },
        .{ .outcome = error.PreferenceDirectorySyncFailed, .left = true, .want = .{ .saved = true, .written = false, .departure = error.PreferenceDirectorySyncFailed } },
        .{ .outcome = error.AccessDenied, .left = false, .want = .{ .saved = false, .written = false, .departure = null } },
        .{ .outcome = error.AccessDenied, .left = true, .want = .{ .saved = false, .written = false, .departure = error.AccessDenied } },
        .{ .outcome = error.UnsupportedPreferenceProvider, .left = true, .want = .{ .saved = false, .written = false, .departure = error.UnsupportedPreferenceProvider } },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, DefaultsWrite.of(case.outcome, case.left));
}

test "an overview scene draws bare ground for a first-run sign-in or a hidden whole overview, and lights the list, settings row and search only when no chat covers them" {
    const list: Scene.Facts = .{ .whole = true, .first_run_sign_in = false, .hides_overview = false, .chat_open = false, .list_focused = false, .on_settings_row = false, .settings_chosen = false, .search_shown = false };
    const Case = struct { facts: Scene.Facts, want: Scene };
    const cases = [_]Case{
        .{ .facts = list, .want = .{ .ground = false, .chat_in_front = false, .keys_here = true, .settings_selected = false, .search_lit = false } },
        .{ .facts = .{ .whole = true, .first_run_sign_in = true, .hides_overview = false, .chat_open = false, .list_focused = false, .on_settings_row = false, .settings_chosen = false, .search_shown = false }, .want = .{ .ground = true, .chat_in_front = false, .keys_here = true, .settings_selected = false, .search_lit = false } },
        .{ .facts = .{ .whole = false, .first_run_sign_in = true, .hides_overview = false, .chat_open = true, .list_focused = false, .on_settings_row = false, .settings_chosen = false, .search_shown = false }, .want = .{ .ground = true, .chat_in_front = true, .keys_here = false, .settings_selected = false, .search_lit = false } },
        .{ .facts = .{ .whole = true, .first_run_sign_in = false, .hides_overview = true, .chat_open = false, .list_focused = false, .on_settings_row = false, .settings_chosen = false, .search_shown = false }, .want = .{ .ground = true, .chat_in_front = false, .keys_here = true, .settings_selected = false, .search_lit = false } },
        .{ .facts = .{ .whole = false, .first_run_sign_in = false, .hides_overview = true, .chat_open = false, .list_focused = false, .on_settings_row = false, .settings_chosen = false, .search_shown = false }, .want = .{ .ground = false, .chat_in_front = false, .keys_here = true, .settings_selected = false, .search_lit = false } },
        .{ .facts = .{ .whole = true, .first_run_sign_in = false, .hides_overview = false, .chat_open = true, .list_focused = false, .on_settings_row = false, .settings_chosen = true, .search_shown = true }, .want = .{ .ground = false, .chat_in_front = true, .keys_here = false, .settings_selected = false, .search_lit = false } },
        .{ .facts = .{ .whole = true, .first_run_sign_in = false, .hides_overview = false, .chat_open = true, .list_focused = true, .on_settings_row = false, .settings_chosen = false, .search_shown = true }, .want = .{ .ground = false, .chat_in_front = false, .keys_here = true, .settings_selected = false, .search_lit = true } },
        .{ .facts = .{ .whole = true, .first_run_sign_in = false, .hides_overview = false, .chat_open = true, .list_focused = true, .on_settings_row = false, .settings_chosen = true, .search_shown = false }, .want = .{ .ground = false, .chat_in_front = false, .keys_here = true, .settings_selected = true, .search_lit = false } },
        .{ .facts = .{ .whole = true, .first_run_sign_in = false, .hides_overview = false, .chat_open = true, .list_focused = false, .on_settings_row = true, .settings_chosen = false, .search_shown = true }, .want = .{ .ground = false, .chat_in_front = true, .keys_here = true, .settings_selected = true, .search_lit = false } },
        .{ .facts = .{ .whole = false, .first_run_sign_in = false, .hides_overview = false, .chat_open = false, .list_focused = false, .on_settings_row = false, .settings_chosen = true, .search_shown = true }, .want = .{ .ground = false, .chat_in_front = false, .keys_here = true, .settings_selected = false, .search_lit = true } },
        .{ .facts = .{ .whole = false, .first_run_sign_in = false, .hides_overview = false, .chat_open = false, .list_focused = true, .on_settings_row = false, .settings_chosen = true, .search_shown = false }, .want = .{ .ground = false, .chat_in_front = false, .keys_here = true, .settings_selected = true, .search_lit = false } },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, Scene.of(case.facts));
}

test "the pointer leaves the list once the list is hidden or the main view is covered" {
    var state = try opened(&.{session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A" })});
    defer testRelease(&state);
    for ([_]bool{ false, true }) |over| for ([_]bool{ false, true }) |visible| for ([_]bool{ false, true }) |on_main| {
        _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = over } });
        try std.testing.expectEqual(over and !(visible and on_main), state.pointerLeft(visible, on_main));
    };
}

test "a tree key folds or expands only the list in front and unpasted, and never opens, replaces or reselects a chat" {
    for ([_]bool{ false, true }) |under| for ([_]bool{ false, true }) |pasted| for ([_]bool{ false, true }) |folded| for ([_]Action{ .collapse_tree, .expand_tree }) |action| {
        var state = try opened(&.{
            session("a1b2c3", .{ .working = ago(10) }, .{ .label = "A", .descendant_count = 1 }),
            session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = "a1b2c3".* }),
        });
        defer testRelease(&state);
        selectCursor(&state, .{ .row = "a1b2c3".* });
        if (folded) _ = try press(&state, .collapse_tree);
        const selected = state.cursor.selected;
        try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .{ .action = action }, .under = under, .pasted = pasted } }));
        const now_folded = if (under or pasted) folded else action == .collapse_tree;
        try expectOrder(&state, if (now_folded) &.{"A"} else &.{ "A", "Child" });
        try std.testing.expectEqual(selected, state.cursor.selected);
    };
}

test "the person folds at most as many chats as the overview holds, forgetting the oldest fold of a chat it no longer holds" {
    const root = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Root", .subtree_state_change_at = test_now_s - 1, .descendant_count = 1 });
    const leaf = session("c3d4e5", .{ .finished = ago(1) }, .{ .label = "Leaf", .creator = "a1b2c3".* });
    var state = try opened(&.{ root, leaf });
    defer testRelease(&state);
    try state.folded.append(.{ .reference = leaf.reference, .folded = true });
    var gone: Reference = undefined;
    for (1..max_rows) |i| {
        _ = std.fmt.bufPrint(&gone, "g{d:0>5}", .{i}) catch unreachable;
        try state.folded.append(.{ .reference = gone, .folded = true });
    }
    state.cursor.selected = .{ .session = root.reference };
    try foldSelected(std.testing.allocator, &state, true);
    try std.testing.expectEqual(@as(usize, max_rows), state.folded.items.len);
    try std.testing.expect(std.mem.eql(u8, &state.folded.items[0].reference, &leaf.reference));
    try std.testing.expect(std.mem.eql(u8, &state.folded.items[1].reference, "g00002"));
    try std.testing.expect(std.mem.eql(u8, &state.folded.items[max_rows - 1].reference, &root.reference));

    var held = try opened(&.{ root, leaf });
    defer testRelease(&held);
    for (0..max_rows) |_| try held.folded.append(.{ .reference = leaf.reference, .folded = true });
    held.cursor.selected = .{ .session = root.reference };
    try foldSelected(std.testing.allocator, &held, true);
    try std.testing.expectEqual(@as(usize, max_rows), held.folded.items.len);
    for (held.folded.items) |choice| try std.testing.expect(std.mem.eql(u8, &choice.reference, &leaf.reference));
}

test "SUI-102 creator tree order hold and release" {
    try creatorPointerHoldCase();
    try creatorKeyHoldCase();
    try creatorKeyOriginCase();
    try creatorPresentationCase();
    try creatorFlashDeadlineCase();
}

test "SUI-103 creator tree attention representatives" {
    try creatorAttentionCase();
    try creatorEdgeCase();
}

test "SUI-104 creator tree width and badges" {
    try creatorSidebarCase();
    try creatorWidthCase();
    try creatorActivityWidthCase();
}

fn creatorFilteredCase() !void {
    const root = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Root" });
    const middle = session("b4n8wd", .{ .finished = ago(5) }, .{ .label = "Archived middle", .creator = "a1b2c3".*, .archive_state = .archived, .archive_seq = 5 });
    const leaf = session("c3d4e5", .{ .finished = ago(1) }, .{ .label = "Leaf", .creator = "b4n8wd".* });
    var state = try opened(&.{ root, middle, leaf });
    defer testRelease(&state);
    var text = try screenText(&state, 140, 24, .{});
    try std.testing.expect(std.mem.indexOf(u8, text, "Leaf").? < std.mem.indexOf(u8, text, "Root").?);
    try std.testing.expect(std.mem.indexOf(u8, text, "Archived middle") == null);
    std.testing.allocator.free(text);
    const switched = try step(&state, .{ .clicked = .{ .target = .archived } });
    try serveWindow(&state, &.{middle}, switched);
    text = try screenText(&state, 140, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Archived middle") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Leaf") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Root") == null);
}

fn creatorEmptyCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .idle = ago(10) }, .{ .first = null, .label = "Human root", .subtree_state_change_at = test_now_s - 1, .descendant_count = 1 }),
        session("b4n8wd", .{ .idle = ago(1) }, .{ .first = null, .label = "Agent", .creator = "a1b2c3".* }),
        session("c3d4e5", .{ .idle = ago(5) }, .{ .first = null, .label = "Other empty" }),
    });
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 2), Lines.count(&state));
    const first = (try Lines.at(arena.allocator(), &state, 0, 140, .{}, 0)).?;
    const second = (try Lines.at(arena.allocator(), &state, 1, 140, .{}, 0)).?;
    try std.testing.expect(first.target.? == .open);
    try std.testing.expectEqualStrings("a1b2c3", &first.target.?.open);
    try std.testing.expect(second.target.? == .open);
    try std.testing.expectEqualStrings("b4n8wd", &second.target.?.open);
}

fn creatorEdgesCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .finished = ago(80) }, .{ .label = "A", .subtree_state_change_at = test_now_s - 1, .descendant_count = 1 }),
        session("b4n8wd", .{ .finished = ago(20) }, .{ .label = "B", .subtree_state_change_at = test_now_s - 10, .descendant_count = 1 }),
        session("c3d4e5", .{ .working = ago(1) }, .{ .label = "A child", .creator = "a1b2c3".* }),
        session("d4e5f6", .{ .finished = ago(10) }, .{ .label = "B child", .creator = "b4n8wd".* }),
    });
    defer testRelease(&state);
    try expectOrder(&state, &.{ "A", "A child", "B", "B child" });
}

test "chats that name each other as creator are drawn as roots of their own" {
    var state = try opened(&.{
        session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "A", .creator = "b4n8wd".*, .descendant_count = 1 }),
        session("b4n8wd", .{ .finished = ago(20) }, .{ .label = "B", .creator = "a1b2c3".*, .descendant_count = 1 }),
    });
    defer testRelease(&state);
    state.sidebar = test_sidebar_days;
    try arrange(&state);
    try expectOrder(&state, &.{ "A", "B" });
}

test "a bulk stop or archive of a chat leaves alone the chat it shares a creator cycle with" {
    const a = session("a1b2c3", .{ .working = ago(10) }, .{ .label = "A", .creator = "b4n8wd".*, .descendant_count = 2 });
    const b = session("b4n8wd", .{ .working = ago(20) }, .{ .label = "B", .creator = "a1b2c3".*, .descendant_count = 2 });
    const child = session("c3d4e5", .{ .working = ago(1) }, .{ .label = "Child of A", .creator = a.reference });
    for ([_]Listed{ a, b }, [_]usize{ 2, 1 }) |chosen, want| for ([_]Action{ .bulk_stop, .bulk_archive }) |action| {
        var state = try opened(&.{ a, b, child });
        defer testRelease(&state);
        state.cursor.selected = .{ .session = chosen.reference };
        _ = try press(&state, .collapse_tree);
        _ = try press(&state, .toggle_row);
        _ = try press(&state, action);
        const targets = state.multi.current().targets.items;
        try std.testing.expectEqual(want, targets.len);
        try std.testing.expectEqual(chosen.reference, targets[0].ref);
        if (want == 2) try std.testing.expectEqual(child.reference, targets[1].ref);
    };
}

const test_sidebar_days = [4]u64{ test_now_s + 82800, test_now_s - 3600, test_now_s - 90000, test_now_s - 608400 };

test "sidebar calendar reuses today's boundaries and refreshes across either midnight" {
    const Calendar = struct {
        fn days(second: u64) [4]u64 {
            return @splat(second);
        }
    };
    var state = try opened(&.{});
    defer testRelease(&state);
    state.now_ms = test_now_s * 1000;
    try std.testing.expectEqual(Calendar.days(test_now_s), state.sidebarDays(Calendar.days));
    state.sidebar = test_sidebar_days;
    for ([_]u64{ test_sidebar_days[1], test_sidebar_days[0] - 1 }) |second| {
        state.now_ms = second * 1000;
        try std.testing.expectEqual(test_sidebar_days, state.sidebarDays(Calendar.days));
    }
    for ([_]u64{ test_sidebar_days[1] - 1, test_sidebar_days[0] }) |second| {
        state.now_ms = second * 1000;
        try std.testing.expectEqual(Calendar.days(second), state.sidebarDays(Calendar.days));
    }
}

test "sidebar layout keeps creator tree actions on the visible ancestor" {
    const refs = [_]Reference{ "a1b2c3".*, "b4n8wd".*, "c3d4e5".* };
    for (refs, 0..) |selected, depth| for (0..3) |expanded| {
        var state = try opened(&.{
            session(&refs[0], .{ .working = ago(10) }, .{ .label = "Root", .descendant_count = 2 }),
            session(&refs[1], .{ .working = ago(5) }, .{ .label = "Child", .creator = refs[0], .descendant_count = 1 }),
            session(&refs[2], .{ .finished = ago(1) }, .{ .label = "Leaf", .creator = refs[1] }),
        });
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = refs[2] });
        for (refs[0..expanded]) |ref| try foldRow(std.testing.allocator, &state, .{ .reference = ref, .folded = false });
        selectCursor(&state, .{ .row = selected });
        var frame: Laid = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days };
        const visible = refs[@min(depth, expanded)];
        _ = try step(&state, .{ .layout = frame });
        try std.testing.expectEqual(visible, state.selectedRow().?.reference);
        frame.sidebar = null;
        _ = try step(&state, .{ .layout = frame });
        try std.testing.expectEqual(visible, state.selectedRow().?.reference);
        try foldRow(std.testing.allocator, &state, .{ .reference = refs[0], .folded = true });
        try std.testing.expectEqual(refs[0], state.selectedRow().?.reference);
        try std.testing.expectEqual(refs[2], state.conversing.?);
    };
}

test "sidebar membership keeps actions on visible rows after unpinning and ancestor arrivals" {
    const root = session("a1b2c3", .{ .working = ago(10) }, .{ .label = "Root", .descendant_count = 2 });
    const leaf = session("c3d4e5", .{ .working = ago(1) }, .{ .label = "Leaf", .creator = "b4n8wd".* });
    for ([_]bool{ false, true }) |unpin| for ([_]bool{ false, true }) |explicit| for ([_]Reference{ "b4n8wd".*, leaf.reference }) |selected| {
        var child = session("b4n8wd", .{ .working = ago(5) }, .{ .label = "Child", .creator = root.reference, .descendant_count = 1 });
        if (unpin) child.pin_order = 1;
        var state = try opened(&.{ root, child, leaf });
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = leaf.reference });
        if (explicit) try foldRow(std.testing.allocator, &state, .{ .reference = root.reference, .folded = true });
        if (!unpin) _ = try refresh(&state, .full, testToken(2), &.{ child, leaf });
        try foldRow(std.testing.allocator, &state, .{ .reference = child.reference, .folded = false });
        _ = try step(&state, .{ .layout = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days } });
        selectCursor(&state, .{ .row = selected });
        try std.testing.expectEqual(selected, state.selectedRow().?.reference);
        child.pin_order = null;
        _ = try refresh(&state, .changed, testToken(3), &.{ root, child });
        try std.testing.expectEqual(root.reference, state.selectedRow().?.reference);
        try std.testing.expectEqual(leaf.reference, state.conversing.?);
        try foldSelected(std.testing.allocator, &state, false);
        try expectOrder(&state, &.{ "Root", "Child", "Leaf" });
    };
}

fn creatorFoldCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(10) }, .{ .label = "A", .descendant_count = 1, .descendant_needs_you_count = 1 }),
        session("b4n8wd", .{ .approval = ago(1) }, .{ .label = "Child", .creator = "a1b2c3".* }),
    });
    defer testRelease(&state);
    selectCursor(&state, .{ .row = "a1b2c3".* });
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    try expectOrder(&state, &.{"A"});
    const right_effects = try press(&state, .open_session);
    try expectEffects(&.{ .{ .open = .{ .reference = "a1b2c3".* } }, .{ .list_models = .list } }, right_effects);
    try expectOrder(&state, &.{"A"});
    try expectEffects(&.{}, try press(&state, .expand_tree));
    try expectOrder(&state, &.{ "A", "Child" });
}

test "a creator tree row exposes exactly its drawn disclosure cells, even when only the arrow fits" {
    const parent = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Parent", .descendant_count = 12 });
    const child = session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = parent.reference });
    for ([_]bool{ false, true }) |use_unicode| {
        var state = try opened(&.{ parent, child });
        defer testRelease(&state);
        const caps: Caps = .{ .unicode = use_unicode };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const leaf = (try Lines.at(a, &state, lineOfReference(&state, child.reference).?, 46, caps, 0)).?;
        try std.testing.expectEqual(@as(usize, 0), leaf.regions.len);
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = .{ .fold = .{ .reference = parent.reference, .folded = true } } } }));
        for ([_]bool{ false, true }) |folded| {
            const arrow = if (folded) (if (use_unicode) "▸" else ">") else (if (use_unicode) "▾" else "v");
            for ([_]u16{ 46, 10, 4, 1 }) |width| {
                const line = (try Lines.at(a, &state, lineOfReference(&state, parent.reference).?, width, caps, 0)).?;
                const text = try segmentText(a, line.segments);
                const drawn = if (width >= 10) try std.fmt.allocPrint(a, "{s} 12", .{arrow}) else arrow;
                const at = std.mem.indexOf(u8, text, drawn) orelse return error.TestExpectedDisclosure;
                const start = measured(caps, if (use_unicode) unicode_glyphs else ascii_glyphs, text[0..at]);
                const cells: u16 = if (width >= 10) 4 else 1;
                try std.testing.expectEqual(@as(usize, 1), line.regions.len);
                try std.testing.expectEqual(Region{
                    .start = @intCast(start),
                    .end = @intCast(start + cells),
                    .target = .{ .fold = .{ .reference = parent.reference, .folded = !folded } },
                }, line.regions[0]);
                try std.testing.expectEqual(Click{ .pin = .{ .reference = parent.reference, .pinned = true } }, line.alternate.?);
            }
            if (!folded) try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = .{ .fold = .{ .reference = parent.reference, .folded = true } } } }));
        }
    }
}

test "an expanded creator tree row redraws when only the served descendant count changes" {
    var parent = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Parent" });
    var state = try opened(&.{parent});
    defer testRelease(&state);
    for ([_]u64{ 1, 2, 0 }, 2..) |count, version| {
        _ = try testWalk(&state);
        const before = state.revision();
        parent.descendant_count = count;
        parent.read_version = testToken(version);
        _ = try respond(&state, .changed, testToken(version), &.{parent});
        try std.testing.expect(state.revision() != before);
        const text = try screenText(&state, 46, 24, .{});
        defer std.testing.allocator.free(text);
        switch (count) {
            0 => try std.testing.expect(std.mem.indexOf(u8, text, "▾") == null),
            1 => try std.testing.expect(std.mem.indexOf(u8, text, "Parent ▾ 1") != null),
            2 => try std.testing.expect(std.mem.indexOf(u8, text, "Parent ▾ 2") != null),
            else => unreachable,
        }
    }
}

test "collapsing a parent with the mouse selects it when the highlighted child becomes hidden" {
    const parent = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Parent", .descendant_count = 1 });
    const child = session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = parent.reference });
    const other = session("c3d4e5", .{ .finished = ago(2) }, .{ .label = "Other" });
    const fold: Click = .{ .fold = .{ .reference = parent.reference, .folded = true } };
    for ([_]Reference{ child.reference, other.reference }) |reference| {
        var state = try opened(&.{ parent, child, other });
        defer testRelease(&state);
        selectCursor(&state, .{ .row = reference });
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = fold } }));
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = fold } }));
        const selected = if (std.meta.eql(reference, child.reference)) parent.reference else other.reference;
        try expectSelected(&state, &selected);
        try expectEffects(&.{ .{ .open = .{ .reference = selected } }, .{ .list_models = .list } }, try submit(&state));
        try expectEffects(&.{}, try press(&state, .expand_tree));
        try std.testing.expectEqual(@as(usize, if (std.meta.eql(selected, parent.reference)) 3 else 2), Lines.count(&state));
    }
}

test "a parent or leaf opens on matching mouse release and only actionable keys cancel its press" {
    const parent = session("a1b2c3", .{ .working = ago(10) }, .{ .label = "Parent", .descendant_count = 1 });
    const child = session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = parent.reference });
    for ([_]Reference{ parent.reference, child.reference }) |reference| {
        for ([_]InputDelivery{ .{ .key = .ignored }, .{ .key = .enter, .pasted = true }, .{ .key = .{ .action = .select_next } } }) |input| {
            var state = try opened(&.{ parent, child });
            defer testRelease(&state);
            const target: Click = .{ .open = reference };
            try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = target } }));
            try expectEffects(&.{}, try step(&state, .{ .input = input }));
            const released = try step(&state, .{ .pointer = .{ .phase = .released, .over = target } });
            if (input.key == .ignored or input.pasted) {
                try expectEffects(&.{ .{ .open = .{ .reference = reference } }, .{ .list_models = .list } }, released);
            } else try expectEffects(&.{}, released);
            try expectOrder(&state, &.{ "Parent", "Child" });
        }
    }
}

test "a parent title release after list refresh opens only the title pressed" {
    const initial_parent = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Parent", .descendant_count = 1 });
    const child = session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = initial_parent.reference });
    const initial_other = session("c3d4e5", .{ .finished = ago(20) }, .{ .label = "Other" });
    const Change = enum { same_title, pin_other, shorten_title };
    for (std.enums.values(Change)) |change| {
        var state = try opened(&.{ initial_parent, child, initial_other });
        defer testRelease(&state);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try expectOrder(&state, &.{ "Parent", "Child", "Other" });
        _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = true } });

        const line = lineOfReference(&state, initial_parent.reference).?;
        const before = (try Lines.at(arena.allocator(), &state, line, 46, .{}, 0)).?;
        const column = before.regions[0].start - 2;
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = before.target.? } }));

        var changed = if (change == .pin_other) initial_other else initial_parent;
        switch (change) {
            .same_title => changed.label = "Parent renamed",
            .pin_other => changed.pin_order = 1,
            .shorten_title => changed.label = "Root",
        }
        _ = try refresh(&state, .changed, testToken(2), &.{changed});

        const after = (try Lines.at(arena.allocator(), &state, line, 46, .{}, 0)).?;
        var over = after.target.?;
        for (after.regions) |region| {
            if (column >= region.start and column < region.end) over = region.target;
        }
        const expected: Click = switch (change) {
            .same_title => .{ .open = initial_parent.reference },
            .pin_other => .{ .open = initial_other.reference },
            .shorten_title => .{ .fold = .{ .reference = initial_parent.reference, .folded = true } },
        };
        try std.testing.expectEqual(expected, over);
        const released = try step(&state, .{ .pointer = .{ .phase = .released, .over = over } });
        if (change == .same_title) {
            try expectEffects(&.{ .{ .open = .{ .reference = initial_parent.reference } }, .{ .list_models = .list } }, released);
        } else try expectEffects(&.{}, released);
        try expectOrder(&state, switch (change) {
            .same_title => &.{ "Parent renamed", "Child", "Other" },
            .pin_other => &.{ "Other", "Parent", "Child" },
            .shorten_title => &.{ "Root", "Child", "Other" },
        });
    }
}

test "a disclosure release applies the action shown on its matching parent and never opens a chat" {
    const parent = session("a1b2c3", .{ .working = ago(10) }, .{ .label = "Parent", .descendant_count = 1 });
    const child = session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = parent.reference });
    const fold: Click = .{ .fold = .{ .reference = parent.reference, .folded = true } };
    const unfold: Click = .{ .fold = .{ .reference = parent.reference, .folded = false } };
    const open: Click = .{ .open = parent.reference };
    const other: Click = .{ .fold = .{ .reference = child.reference, .folded = true } };
    var state = try opened(&.{ parent, child });
    defer testRelease(&state);
    for ([_]?Click{ null, .archived, open, other, unfold }) |over| {
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = fold } }));
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = over } }));
        try expectOrder(&state, &.{ "Parent", "Child" });
    }
    for ([_]Click{ fold, fold, unfold }) |target| {
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = target } }));
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = target } }));
        try expectOrder(&state, if (target.fold.folded) &.{"Parent"} else &.{ "Parent", "Child" });
    }
    try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = fold } }));
    var leaf = parent;
    leaf.descendant_count = 0;
    _ = try refresh(&state, .full, testToken(2), &.{leaf});
    try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = fold } }));
    _ = try refresh(&state, .full, testToken(3), &.{ parent, child });
    try expectOrder(&state, &.{ "Parent", "Child" });
}

test "crossing a row disclosure cancels activation and an archive drag must start on the row" {
    const parent = session("a1b2c3", .{ .working = ago(10) }, .{ .label = "Parent", .descendant_count = 1 });
    const child = session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = parent.reference });
    const fold: Click = .{ .fold = .{ .reference = parent.reference, .folded = true } };
    const open: Click = .{ .open = parent.reference };
    for ([_]Click{ open, fold }) |target| {
        var state = try opened(&.{ parent, child });
        defer testRelease(&state);
        const opposite = if (target == .open) fold else open;
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = target } }));
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .held, .over = opposite } }));
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = target } }));
        try expectOrder(&state, &.{ "Parent", "Child" });
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = target } }));
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .held, .over = .archived } }));
        const released = try step(&state, .{ .pointer = .{ .phase = .released, .over = .archived } });
        if (target == .open) {
            _ = try expectCommand(.archive, .{ .reference = parent.reference }, released);
        } else try expectEffects(&.{}, released);
    }
}

fn creatorHiddenOpenCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(10) }, .{ .label = "A", .subtree_state_change_at = test_now_s - 1, .descendant_count = 1 }),
        session("b4n8wd", .{ .finished = ago(1) }, .{ .label = "Child", .creator = "a1b2c3".* }),
        session("c3d4e5", .{ .finished = ago(30) }, .{ .label = "B" }),
    });
    defer testRelease(&state);
    try expectOrder(&state, &.{ "A", "Child", "B" });
    state.cursor.selected = .{ .session = "a1b2c3".* };
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    try expectOrder(&state, &.{ "A", "B" });
    _ = try step(&state, .{ .conversation = "b4n8wd".* });
    state.cursor.selected = .{ .session = "b4n8wd".* };
    try expectOrder(&state, &.{ "A", "B" });
    const a_line = Lines.lineOf(&state, 0);
    try std.testing.expectEqual(@as(?usize, a_line), Lines.named(&state));
    try std.testing.expectEqual(@as(?usize, a_line), Lines.highlighted(&state, true));
    try std.testing.expectEqual(@as(?usize, a_line), lineOfReference(&state, "b4n8wd".*));
    const effects = try press(&state, .next_session);
    try std.testing.expectEqualStrings("c3d4e5", &state.cursor.selected.session);
    var opens: usize = 0;
    for (effects.slice()) |effect| if (effect == .open) {
        opens += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), opens);
}

fn creatorPointerHoldCase() !void {
    const a = session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A" });
    var b = session("b4n8wd", .{ .working = ago(30) }, .{ .label = "B" });
    var state = try opened(&.{ a, b });
    defer testRelease(&state);
    _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = true } });
    b.state = .{ .approval = ago(1) };
    b.state_change_at = test_now_s - 1;
    b.subtree_state_change_at = test_now_s - 1;
    const c = session("c3d4e5", .{ .finished = ago(2) }, .{ .label = "C" });
    _ = try refresh(&state, .changed, testToken(2), &.{ b, c });
    try expectOrder(&state, &.{ "A", "B", "C" });
    try std.testing.expect(holding(&state));
    const d = session("d4e5f6", .{ .finished = ago(0) }, .{ .label = "D" });
    _ = try refresh(&state, .full, testToken(3), &.{ d, b, c, a });
    try expectOrder(&state, &.{ "A", "B", "C", "D" });
    _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = false } });
    try expectOrder(&state, &.{ "D", "B", "C", "A" });
    try std.testing.expect(state.find("a1b2c3".*).?.flash_until_ms > state.now_ms);
    try std.testing.expectEqual(@as(u64, 0), state.find("c3d4e5".*).?.flash_until_ms);
    const flash = state.find("a1b2c3".*).?.flash_until_ms;
    _ = try step(&state, .{ .tick = flash });
    try std.testing.expectEqual(@as(u64, 0), state.find("a1b2c3".*).?.flash_until_ms);
}

fn creatorKeyHoldCase() !void {
    const a = session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A" });
    var b = session("b4n8wd", .{ .working = ago(30) }, .{ .label = "B" });
    var state = try opened(&.{ a, b });
    defer testRelease(&state);
    const start = state.now_ms;
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .next }, .at_ms = start } });
    b.state_change_at = test_now_s - 1;
    b.subtree_state_change_at = test_now_s - 1;
    _ = try refresh(&state, .changed, testToken(2), &.{b});
    _ = try step(&state, .{ .tick = start + 2999 });
    try expectOrder(&state, &.{ "A", "B" });
    const held = state.presentation_revision;
    _ = try step(&state, .{ .tick = start + 3000 });
    try expectOrder(&state, &.{ "B", "A" });
    try std.testing.expect(state.presentation_revision != held);
}

fn creatorKeyOriginCase() !void {
    for ([_]Action{ .previous_session, .next_session, .next_question }) |action| {
        for ([_]bool{ false, true }) |origin| {
            var state = try opened(&.{});
            defer testRelease(&state);
            _ = try step(&state, .{ .input = .{ .key = .{ .action = action }, .list_origin = origin, .at_ms = state.now_ms } });
            try std.testing.expectEqual(origin, holding(&state));
        }
    }
}

fn creatorClockCase() !void {
    const a = session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A", .state_change_at = test_now_s - 20 });
    var b = session("b4n8wd", .{ .working = ago(30) }, .{ .label = "B", .state_change_at = test_now_s - 30 });
    var state = try opened(&.{ a, b });
    defer testRelease(&state);
    b.state = .{ .tool = .{ .since = test_now_s - 1, .call = 1, .description = null, .running = 1, .approvals = 0 } };
    _ = try refresh(&state, .changed, testToken(2), &.{b});
    try expectOrder(&state, &.{ "A", "B" });
}

test "SUI-169 a decision waiting on a Session that is not in an approval state counts as needing the person in every overview reader" {
    var waiting = session("a1b2c3", .{ .finished = ago(5) }, .{ .label = "Waiting" });
    waiting.actions.decide = 7;
    const quiet = session("b4n8wd", .{ .finished = ago(5) }, .{ .label = "Done" });
    var state = try opened(&.{ waiting, quiet });
    defer testRelease(&state);
    const row = state.find("a1b2c3".*).?;
    try std.testing.expect(row.list_needs_you);
    try std.testing.expect(!state.find("b4n8wd".*).?.list_needs_you);
    try std.testing.expectEqual(session_work.Standing.needs_you, classOf(&state, row).standing);
    try std.testing.expectEqual(session_work.Standing.done, classOf(&state, state.find("b4n8wd".*).?).standing);
    try std.testing.expectEqual(@as(usize, 1), state.summary.counts.needs_you);
}

fn creatorAttentionCase() !void {
    const name = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(5) }, .{ .label = name, .subtree_state_change_at = test_now_s - 1, .descendant_count = 2, .descendant_needs_you_count = 1 }),
        session("b4n8wd", .{ .approval = ago(1) }, .{ .label = "Question", .creator = "a1b2c3".* }),
        session("c3d4e5", .{ .failed = .{ .since = test_now_s - 2, .code = .{}, .resets_at = null } }, .{ .label = "Failure", .creator = "a1b2c3".* }),
    });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = "a1b2c3".* };
    _ = try press(&state, .collapse_tree);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { width: u16, title_end: []const u8, badges: []const u8, working: bool }{
        .{ .width = 35, .title_end = "V…", .badges = " ▸ 2 · 1 ?", .working = false },
        .{ .width = 45, .title_end = "3…", .badges = " ▸ 2 · 1 ?", .working = false },
        .{ .width = 46, .title_end = "W…", .badges = " ▸ 2 · 1 ?", .working = true },
    }) |case| {
        const line = (try Lines.at(arena.allocator(), &state, 0, case.width, .{ .depth = .none }, 0)).?;
        const text = try segmentText(arena.allocator(), line.segments);
        const title_end = try std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ case.title_end, case.badges });
        try std.testing.expect(std.mem.indexOf(u8, text, title_end) != null);
        try std.testing.expectEqual(case.working, std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " "), " working"));
    }
}

fn creatorPinsCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(10) }, .{ .label = "Parent" }),
        session("b4n8wd", .{ .working = ago(5) }, .{ .label = "Pinned child", .creator = "a1b2c3".*, .pin_order = 7 }),
        session("c3d4e5", .{ .working = ago(1) }, .{ .label = "Pin descendant", .creator = "b4n8wd".* }),
        session("d4e5f6", .{ .working = ago(2) }, .{ .label = "Orphan", .creator = "h8q2mz".* }),
    });
    defer testRelease(&state);
    try std.testing.expectEqual(@as(usize, 2), state.pin_end);
    try expectOrder(&state, &.{ "Pinned child", "Pin descendant", "Orphan", "Parent" });
}

fn creatorEdgeCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(5) }, .{ .label = "Parent", .descendant_count = 2, .descendant_needs_you_count = 2 }),
        session("b4n8wd", .{ .approval = ago(1) }, .{ .label = "Question", .creator = "a1b2c3".* }),
        session("c3d4e5", .{ .approval = ago(2) }, .{ .label = "Another question", .creator = "a1b2c3".* }),
        session("d4e5f6", .{ .working = ago(20) }, .{ .label = "Other" }),
    });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = "a1b2c3".* };
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree } } });
    try std.testing.expectEqual(@as(usize, 0), edgeAttention(&state, .below, 0, 1));
    try std.testing.expectEqual(@as(usize, 1), edgeAttention(&state, .above, 1, 2));
}

fn creatorRootOrderCase() !void {
    var state = try opened(&.{
        session("a1b2c3", .{ .approval = ago(60) }, .{ .label = "Older question" }),
        session("b4n8wd", .{ .finished = ago(5) }, .{ .label = "Newer finished" }),
    });
    defer testRelease(&state);
    try expectOrder(&state, &.{ "Newer finished", "Older question" });
}

fn creatorSenderOrderCase() !void {
    const beside_bash: WorkState = .{ .tool = .{ .since = test_now_s - 60, .call = 0, .description = bounded(session_work.max_description_bytes, "Run the logic tests"), .running = 1, .approvals = 1 } };
    const running_bash: WorkState = .{ .tool = .{ .since = test_now_s - 20, .call = 0, .description = bounded(session_work.max_description_bytes, "Run the store tests"), .running = 1, .approvals = 0 } };
    var state = try opened(&.{
        session("y0urs1", .{ .working = ago(40) }, .{ .label = "Mine, thinking", .yours = true }),
        session("y0urs2", .{ .approval = ago(9) }, .{ .label = "Mine, asking", .yours = true }),
        session("a5k1ng", .{ .approval = ago(5) }, .{ .label = "Theirs, asking" }),
        session("b4sh01", beside_bash, .{ .label = "Theirs, asking beside Bash" }),
        session("b4sh02", running_bash, .{ .label = "Theirs, running Bash" }),
        session("f1n1sh", .{ .finished = ago(60) }, .{ .label = "Theirs, finished" }),
    });
    defer testRelease(&state);
    try expectOrder(&state, &.{ "Theirs, asking", "Mine, asking", "Theirs, running Bash", "Mine, thinking", "Theirs, asking beside Bash", "Theirs, finished" });
    try std.testing.expectEqualStrings("a5k1ng", &state.cursor.selected.session);
}

fn creatorQueuedOrderCase() !void {
    const due: WorkState = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = test_now_s * 1000 - 2_000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 2 } };
    const later: WorkState = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = (test_now_s + 18) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 2 } };
    var state = try opened(&.{
        session("q00010", .{ .pending = ago(10) }, .{ .label = "Queued 10s" }),
        session("w00040", .{ .working = ago(40) }, .{ .label = "Working 40s" }),
        session("q00040", .{ .pending = ago(40) }, .{ .label = "Queued 40s" }),
        session("r3try0", later, .{ .label = "Retrying in 18s" }),
        session("d0e000", due, .{ .label = "Retry due" }),
        session("q00025", .{ .pending = ago(25) }, .{ .label = "Queued 25s" }),
        session("s70p00", .{ .stopping = ago(50) }, .{ .label = "Stopping 50s" }),
        session("y0q070", .{ .pending = ago(70) }, .{ .label = "Mine, queued 70s", .yours = true }),
        session("y0w050", .{ .working = ago(50) }, .{ .label = "Mine, working 50s", .yours = true }),
        session("y0f005", .{ .finished = ago(5) }, .{ .label = "Mine, finished 5s", .yours = true }),
    });
    defer testRelease(&state);
    try expectOrder(&state, &.{ "Mine, finished 5s", "Queued 10s", "Queued 25s", "Retry due", "Retrying in 18s", "Queued 40s", "Working 40s", "Stopping 50s", "Mine, working 50s", "Mine, queued 70s" });
}

test "the summary counts row marks: needs you, working, queued and failed" {
    const beside_bash: WorkState = .{ .tool = .{ .since = test_now_s - 60, .call = 0, .description = null, .running = 1, .approvals = 2 } };
    const due: WorkState = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = test_now_s * 1000 - 2_000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 2 } };
    const later: WorkState = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = (test_now_s + 18) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 2 } };
    var state = try opened(&.{
        session("a5k1ng", .{ .approval = ago(5) }, .{ .label = "Asking", .yours = true }),
        session("b4sh01", beside_bash, .{ .label = "Asking beside Bash" }),
        session("w00001", .{ .working = ago(40) }, .{ .label = "Working", .yours = true }),
        session("r3try0", later, .{ .label = "Retrying" }),
        session("s70p00", .{ .stopping = ago(8) }, .{ .label = "Stopping" }),
        session("q00001", .{ .pending = ago(10) }, .{ .label = "Queued" }),
        session("q00002", .{ .pending = ago(20) }, .{ .label = "Mine, queued", .yours = true }),
        session("d0e000", due, .{ .label = "Retry due" }),
        failedRow("f4iled", 60, "provider_output_invalid", null),
        session("s70pd0", .{ .stopped = .{ .since = test_now_s - 90, .cause = .stop } }, .{ .label = "Stopped" }),
        session("f1n1sh", .{ .finished = ago(60) }, .{ .label = "Finished" }),
        session("1d1e00", .{ .idle = ago(600) }, .{ .label = "Idle" }),
    });
    defer testRelease(&state);
    try std.testing.expectEqual(Counts{ .needs_you = 2, .working = 3, .queued = 3, .failed = 1 }, state.summary.counts);
}

fn rowOf(arena: Allocator, state: *State, label: []const u8, width: u16, caps: Caps) ![]const Segment {
    selectCursor(state, .new_session);
    for (state.order.items, 0..) |index, at| {
        const row = &state.rows.items[index];
        if (row.label != null and std.mem.eql(u8, row.label.?.slice(), label)) return (try Lines.at(arena, state, Lines.lineOf(state, at), width, caps, 0)).?.segments;
    }
    return error.TestUnexpectedResult;
}

fn expectRow(segments: []const Segment, width: u16, expected: []const struct { []const u8, Colour }) !void {
    var said: usize = 0;
    var cells: usize = 0;
    for (segments) |segment| {
        for (segment.text) |byte| cells += @intFromBool(byte & 0xc0 != 0x80);
        const text = std.mem.trim(u8, segment.text, " ");
        if (text.len == 0) continue;
        try std.testing.expect(said < expected.len);
        try std.testing.expectEqualStrings(expected[said][0], text);
        try std.testing.expectEqual(expected[said][1], segment.style.colour);
        said += 1;
    }
    try std.testing.expectEqual(expected.len, said);
    try std.testing.expectEqual(@as(usize, width), cells);
}

fn styleOf(segments: []const Segment, needle: []const u8) !Style {
    for (segments) |segment| if (std.mem.indexOf(u8, segment.text, needle) != null) return segment.style;
    return error.TestUnexpectedResult;
}

fn expectLine(segments: []const Segment, width: u16, expected: []const []const u8) !void {
    var line: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer line.deinit();
    var cells: usize = 0;
    for (segments) |segment| {
        cells += measured(.{}, unicode_glyphs, segment.text);
        try line.writer.writeAll(segment.text);
    }
    var said: usize = 0;
    var pieces = std.mem.tokenizeSequence(u8, line.written(), "  ");
    while (pieces.next()) |piece| {
        const text = std.mem.trim(u8, piece, " ");
        if (text.len == 0) continue;
        try std.testing.expect(said < expected.len);
        try std.testing.expectEqualStrings(expected[said], text);
        said += 1;
    }
    try std.testing.expectEqual(expected.len, said);
    try std.testing.expectEqual(@as(usize, width), cells);
}

test "App header preserves provider recovery without a counts or Host-stopped band" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var state = try opened(&.{failedRow("aaaaaa", 60, "provider_http_401", null)});
    defer testRelease(&state);
    try testWalkTo(&state, true);
    const segments = try headerSegments(arena.allocator(), &state, 100, .{});
    try std.testing.expectEqual(Background.band, (try styleOf(segments, "Sign-in expired. Run ")).background);
    const text = try segmentText(arena.allocator(), segments);
    try std.testing.expect(std.mem.indexOf(u8, text, "Host stopped") == null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, text, "\n"));
}

test "the band names the provider of the newest sign-in or key failure" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rows = [_]Listed{
        session("aaaaaa", .{ .failed = .{ .since = test_now_s - 90, .code = bounded(session_work.max_code_bytes, "provider_http_401"), .resets_at = null } }, .{ .provider = pn(.codex) }),
        session("bbbbbb", .{ .failed = .{ .since = test_now_s - 30, .code = bounded(session_work.max_code_bytes, "provider_http_401"), .resets_at = null } }, .{ .provider = pn(.chatgpt) }),
    };
    for ([_]struct { []const Listed, []const u8 }{
        .{ &rows, "Sign-in expired. Run rui auth login chatgpt." },
        .{ rows[0..1], "Sign-in expired. Run rui auth login chatgpt --device-code." },
        .{ &.{session("cccccc", .{ .failed = .{ .since = test_now_s - 60, .code = bounded(session_work.max_code_bytes, failure_class.api_key_rejected), .resets_at = null } }, .{ .provider = pn(.openai) })}, "OpenAI API key rejected. Run rui auth login openai, then rui host pause." },
    }) |case| {
        var state = try opened(case[0]);
        defer testRelease(&state);
        const text = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &state, 200, .{}));
        try std.testing.expect(std.mem.indexOf(u8, text, case[1]) != null);
    }
    var state = try opened(&rows);
    defer testRelease(&state);
    const narrow = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &state, 40, .{}));
    try std.testing.expectEqualStrings("ChatGPT sign-in expired.", std.mem.trim(u8, narrow, " "));
    var device = try opened(rows[0..1]);
    defer testRelease(&device);
    const sixty = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &device, 60, .{}));
    try std.testing.expectEqualStrings("Sign-in expired. Run rui auth login chatgpt --device-code.", std.mem.trim(u8, sixty, " "));
    const forty = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &device, 40, .{}));
    try std.testing.expectEqualStrings("ChatGPT (device code) sign-in expired.", std.mem.trim(u8, forty, " "));
}

const spinning = [_]Listed{
    session("y0urs1", .{ .working = ago(40) }, .{ .label = "Mine, thinking", .yours = true }),
    session("y0urs2", .{ .tool = .{ .since = test_now_s - 60, .call = 0, .description = bounded(session_work.max_description_bytes, "Run the logic tests"), .running = 1, .approvals = 0 } }, .{ .label = "Mine, running", .yours = true }),
    session("y0urs3", .{ .approval = ago(2) }, .{ .label = "Mine, asking", .yours = true }),
    session("y0urs4", .{ .pending = ago(3) }, .{ .label = "Mine, queued", .yours = true }),
    session("y0urs5", .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = (test_now_s + 60) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_error"), .attempt = 2 } }, .{ .label = "Mine, retrying", .yours = true }),
    session("y0urs6", .{ .stopping = ago(4) }, .{ .label = "Mine, stopping", .yours = true }),
    session("w0rk00", .{ .working = ago(0) }, .{ .label = "Theirs, thinking" }),
    session("f1n1sh", .{ .finished = ago(1) }, .{ .label = "Theirs, finished" }),
};

fn markOf(text: []const u8, label: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, label).?;
    const line = text[if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |newline| newline + 1 else 0..at];
    return std.mem.trim(u8, line, " ");
}

fn anySpins(state: *const State, caps: Caps) bool {
    var line: usize = 0;
    while (line < Lines.count(state)) : (line += 1) if (Lines.spins(state, line, caps)) return true;
    return false;
}

test "OVM-5 a working row spins while live, and every other active row holds its word" {
    const caps_domain = [_]Caps{ .{}, .{ .depth = .none }, .{ .unicode = false } };
    for (kind_cases) |case| for ([_]bool{ false, true }) |is_yours| for ([_]bool{ false, true }) |stale| for (caps_domain) |caps| {
        var state = try opened(&.{session("aaaaaa", case.state, .{ .label = "Write the notes", .yours = is_yours })});
        defer testRelease(&state);
        try testWalkTo(&state, stale);
        const kind = classOf(&state, &state.rows.items[0]).kind;
        const held_word: ?[]const u8 = switch (kind) {
            .working, .tool => "working",
            .retrying => "retrying",
            .stopping => "stopping",
            else => null,
        };
        const live = !stale and caps.unicode and caps.depth != .none;
        const want: Activity = if (held_word) |word| blk: {
            if (live and (kind == .working or kind == .tool)) break :blk .spin;
            break :blk .{ .held = word };
        } else .none;
        const got = rowActivity(&state, 0, caps);
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        if (want == .held) try std.testing.expectEqualStrings(want.held, got.held);

        const frame: u64 = 3;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const row = (try Lines.at(arena.allocator(), &state, 0, 80, caps, frame)).?;
        const text = try segmentText(arena.allocator(), row.segments);
        const mark = marks.get(kind.sign());
        const glyph: []const u8 = switch (want) {
            .spin => spinner[frame % spinner.len],
            .held, .none => if (caps.unicode) mark.unicode else mark.ascii,
        };
        const name_at = std.mem.indexOf(u8, text, "Write the notes").?;
        try std.testing.expectEqualStrings(std.mem.trim(u8, glyph, " "), std.mem.trim(u8, text[0..name_at], " "));
        const ending = std.mem.trimEnd(u8, text, " ");
        switch (want) {
            .spin => try std.testing.expect(std.mem.endsWith(u8, ending, "Write the notes")),
            .held => |word| {
                try std.testing.expect(std.mem.endsWith(u8, ending, word));
                try std.testing.expectEqual(Colour.quiet, (try styleOf(row.segments, word)).colour);
            },
            .none => {
                var buffer: [8]u8 = undefined;
                const age = (Age{ .elapsed = shownSince(&state, &state.rows.items[0]) }).text(&buffer, state.now_ms);
                try std.testing.expect(std.mem.endsWith(u8, ending, age));
            },
        }
        try std.testing.expectEqual(want == .spin, row.spins);
        try std.testing.expectEqual(want == .spin, Lines.spins(&state, 0, caps));

        const awake_ms: u64 = 1000;
        const deadline = nextRedrawAt(&state, .{ .end = 1 }, caps, awake_ms);
        switch (want) {
            .spin => try std.testing.expectEqual(@as(?u64, awake_ms + (spin_interval_ms - awake_ms % spin_interval_ms)), deadline),
            .held => try std.testing.expectEqual(@as(?u64, null), deadline),
            .none => {},
        }
    };
}

test "OVM-4 stop gestures follow the work state" {
    for (kind_cases) |case| for ([_]bool{ false, true }) |served_stop| {
        const rule = rules.get(case.state);
        try std.testing.expectEqual(case.state.progress() == null, rule.word != null);
        var listed = session("k7m2qx", case.state, .{ .label = "Write the notes" });
        listed.actions.stop = served_stop;
        var state = try opened(&.{listed});
        defer testRelease(&state);
        if (!served_stop) {
            try expectEffects(&.{}, try press(&state, .stop));
            var buffer: [64]u8 = undefined;
            const expected = if (rules.get(case.state).word) |said| try std.fmt.bufPrint(&buffer, "k7m2qx is already {s}.", .{said}) else if (case.state == .stopping) "k7m2qx: Stopping" else "k7m2qx cannot be stopped now.";
            try expectNotice(&state, expected);
            continue;
        }
        const origin = try expectCommand(.stop, "k7m2qx".*, try press(&state, .stop));
        try expectNotice(&state, null);
        const text = try screenText(&state, 80, 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expectEqual(Kind.stopping, classOf(&state, state.find("k7m2qx".*).?).kind);
        try std.testing.expect(std.mem.indexOf(u8, text, "ctrl+x yes") == null);
        try expectEffects(&.{}, try press(&state, .stop));
        try expectNotice(&state, "k7m2qx: Stopping");
        try expectEffects(&.{.{ .list = .{ .since = testToken(1), .archive = .active } }}, try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .completed } }));
    };
}

fn expectSaid(notice: ?[]const u8, stoppable_: bool, said: Said) !void {
    try std.testing.expectEqualStrings(notice orelse "", if (said.notice) |shown| shown.words else "");
    try std.testing.expectEqual(notice == null, said.notice == null);
    try std.testing.expectEqual(stoppable_, said.stoppable);
}

test "conversation footer domain carries chat notices but never upgrade status" {
    var state = try testState();
    defer testRelease(&state);
    const version: upgrade_status.Version = .{ .schema = 60, .patch = 0 };
    const endings = [_]upgrade_status.Ended{
        .{ .up_to_date = version },    .{ .superseded = version }, .cancelled,
        .{ .refused = .source_build }, .{ .failed = .download },   .{ .upgraded = .{ .version = version, .restarted = true } },
        .{ .incompatible = version },
    };
    const runs = [_]?upgrade_status.Run{
        null,                                                                    .checking,                                                                .cancelling,
        .{ .installing = .{ .found = .{ .host = .none }, .step = .preparing } }, .{ .installing = .{ .found = .{ .host = .none }, .step = .publishing } }, .{ .installing = .{ .found = .{ .host = .none }, .step = .restarting } },
    };
    for ([_]?upgrade_status.Version{ null, version }) |available| for (runs) |run| for ([_]bool{ false, true }) |notice| {
        state.upgrade.release = .{ .latest = if (available) |offered| .{ .newer = offered } else .unknown };
        state.upgrade.run = run;
        state.notice = null;
        if (notice) state.say(.normal, "Copied 3 lines", .{});
        const said = conversation(&state, "k7m2qx".*, true);
        try std.testing.expectEqualStrings(if (notice) "Copied 3 lines" else "", if (said.notice) |shown| shown.words else "");
    };
    for (endings) |how| for (std.enums.values(upgrade_status.Outcome)) |outcome| {
        state.notice = null;
        state.upgrade.run = .checking;
        _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = how, .outcome = outcome } } });
        const said = conversation(&state, "k7m2qx".*, false);
        try std.testing.expect(said.notice == null);
        try std.testing.expect(!said.stoppable);
    };
}

fn stopCase1() !void {
    var state = try testState();
    defer testRelease(&state);
    const ref = "k7m2qx".*;
    const ctrl_x: Conversed = .{ .reference = ref, .work = .working, .input = .{ .stop = true } };
    try expectSaid(null, true, conversation(&state, ref, true));
    const origin = try expectCommand(.stop, ref, try step(&state, .{ .conversed = ctrl_x }));
    try std.testing.expect(!conversation(&state, ref, true).stoppable);
    try expectEffects(&.{}, try step(&state, .{ .conversed = ctrl_x }));
    try expectNotice(&state, "k7m2qx: Stopping");
    try expectSaid("k7m2qx: Stopping", false, conversation(&state, ref, true));
    try expectEffects(&.{}, try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .other } }));
    try expectOnlyListing(try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .failed = "session_not_found" } } }));
    try expectNotice(&state, "! k7m2qx not stopped: session_not_found");
    try std.testing.expect(conversation(&state, ref, true).stoppable and !conversation(&state, ref, false).stoppable);
    try expectEffects(&.{}, try step(&state, .{ .conversed = .{ .reference = ref, .work = .finished, .input = .{ .stop = false } } }));
    try expectNotice(&state, "k7m2qx is already finished.");
}

const read_order_states = [_]WorkState{
    .{ .idle = ago(10) },                                                                                                                                                              .{ .pending = ago(10) },                                                                                  .{ .working = ago(10) },
    .{ .retrying = .{ .since = test_now_s - 10, .due_at_ms = (test_now_s + 60) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 1 } }, .{ .tool = .{ .since = test_now_s - 10, .call = 1, .description = null, .running = 1, .approvals = 0 } }, .{ .approval = ago(10) },
    .{ .stopping = ago(10) },                                                                                                                                                          .{ .finished = ago(10) },                                                                                 .{ .failed = .{ .since = test_now_s - 10, .code = bounded(session_work.max_code_bytes, "malformed_provider_output"), .resets_at = null } },
    .{ .stopped = .{ .since = test_now_s - 10, .cause = .stop } },
};

test "listing and activity settle one row by source revision in every state and completion order" {
    const ref = "k7m2qx".*;
    const states = read_order_states;
    try std.testing.expectEqual(std.meta.tags(Kind).len, states.len);
    for ([_]Delta{ .full, .changed }) |delta| for (states) |older| for (states) |newer| for ([_]bool{ false, true }) |activity_newer| for ([_]bool{ false, true }) |activity_first| {
        var latest = newer;
        switch (latest) {
            inline else => |*value| value.since = test_now_s - 5,
        }
        var state = try opened(&.{session(&ref, .{ .idle = ago(20) }, .{ .label = "Same Session" })});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        const listed_state = if (activity_newer) older else latest;
        var listed = session(&ref, listed_state, .{ .label = "Same Session", .turn = if (activity_newer) 2 else 3 });
        listed.operation = listed.turn;
        listed.read_version = testToken(if (activity_newer) 2 else 3);
        const observed: Observed = .{
            .read_version = testToken(if (activity_newer) 3 else 2),
            .reference = ref,
            .work = fixtureWork(.{ .state = if (activity_newer) latest else older, .turn = if (activity_newer) 3 else 2, .operation = if (activity_newer) 3 else 2 }),
            .opening = false,
        };
        if (activity_first) _ = try step(&state, .{ .observed = observed });
        _ = try respond(&state, delta, testToken(3), &.{listed});
        if (!activity_first) _ = try step(&state, .{ .observed = observed });
        for ([_]bool{ false, true }) |depart| {
            if (depart) _ = try step(&state, .{ .conversation = null });
            const row = state.find(ref).?;
            try std.testing.expectEqualDeep(latest, row.state);
            try std.testing.expectEqual(@as(?u64, 3), row.turn);
            try std.testing.expectEqual(@as(?u64, 3), row.operation);
            try std.testing.expectEqual(latest.since(), shownSince(&state, row));
            try std.testing.expectEqualDeep(testToken(3), row.read_version.?);
        }
        var settled = session(&ref, latest, .{ .label = "Same Session", .turn = 3 });
        settled.operation = 3;
        if (!activity_first) _ = try refresh(&state, delta, testToken(3), &.{settled});
        const entry = state.entryOf(ref).?;
        const reading: attention.Reading = .of(state.find(ref).?.work(), entry.acknowledged);
        if (entry.status) |status| try std.testing.expectEqual(reading.status, status);
    };
}

test "older and newer activity reads settle by revision in either order before departure and listing" {
    const ref = "aaaaaa".*;
    for ([_]Delta{ .full, .changed }) |delta| for (read_order_states) |older| for (read_order_states) |newer| for ([_]bool{ false, true }) |newer_first| {
        var latest = newer;
        switch (latest) {
            inline else => |*value| value.since = test_now_s - 5,
        }
        var state = try opened(&.{session(&ref, .{ .idle = ago(20) }, .{})});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        for (0..2) |at| {
            const is_newer = (at == 0) == newer_first;
            _ = try step(&state, .{ .observed = .{
                .read_version = testToken(if (is_newer) 3 else 2),
                .reference = ref,
                .work = fixtureWork(.{ .state = if (is_newer) latest else older }),
                .opening = false,
            } });
        }
        _ = try step(&state, .{ .conversation = null });
        _ = try respond(&state, delta, testToken(2), &.{session(&ref, older, .{})});
        const row = state.find(ref).?;
        try std.testing.expectEqualDeep(latest, row.state);
        try std.testing.expectEqual(latest.since(), shownSince(&state, row));
    };
}

fn stopCase3() !void {
    const ref = "k7m2qx".*;
    for ([_]Delta{ .full, .changed }) |delta| {
        const old = session(&ref, .{ .stopping = ago(10) }, .{ .label = "Same Session", .turn = 7 });
        var state = try opened(&.{old});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        const stopped: session_work.Work = fixtureWork(.{ .state = .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .turn = 7 });
        _ = try step(&state, .{ .observed = .{ .read_version = testToken(3), .reference = ref, .work = stopped, .opening = false } });
        _ = try step(&state, .{ .conversation = null });
        _ = try respond(&state, delta, testToken(2), &.{old});
        _ = try refresh(&state, .not_modified, testToken(3), &.{});
        try std.testing.expect(std.meta.eql(stopped, state.workOf(state.find(ref).?)));
        try std.testing.expectEqual(Kind.stopped, classOf(&state, state.find(ref).?).kind);
        try std.testing.expectEqual(@as(u64, test_now_s), shownSince(&state, state.find(ref).?));
        const finished = session(&ref, .{ .finished = ago(0) }, .{ .label = "Same Session", .turn = 8 });
        _ = try refresh(&state, delta, testToken(4), &.{finished});
        try std.testing.expectEqual(Kind.finished, classOf(&state, state.find(ref).?).kind);
    }
}

test "snapshot and listing rows render identical stopped failed and done endings" {
    const ref = "k7m2qx".*;
    const cases = [_]struct { state: WorkState }{
        .{ .state = .{ .stopped = .{ .since = test_now_s - 5, .cause = .stop } } },
        .{ .state = .{ .failed = .{ .since = test_now_s - 5, .code = bounded(session_work.max_code_bytes, "malformed_provider_output"), .resets_at = null } } },
        .{ .state = .{ .finished = ago(5) } },
    };
    for (cases) |case| {
        const initial = session(&ref, .{ .working = ago(10) }, .{ .label = "Same Session", .turn = 7 });
        var state = try opened(&.{initial});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        _ = try step(&state, .{ .observed = .{ .read_version = testToken(2), .reference = ref, .work = fixtureWork(.{ .state = case.state, .turn = 8 }), .opening = false } });
        try std.testing.expectEqualDeep(case.state, state.find(ref).?.state);
        const snapshot = try screenText(&state, 80, 24, .{});
        defer std.testing.allocator.free(snapshot);
        var from_list = try opened(&.{initial});
        defer testRelease(&from_list);
        _ = try step(&from_list, .{ .conversation = ref });
        _ = try step(&from_list, .{ .tick = state.now_ms });
        const listed = session(&ref, case.state, .{ .label = "Same Session", .turn = 8 });
        _ = try respond(&from_list, .changed, testToken(2), &.{listed});
        const listing = try screenText(&from_list, 80, 24, .{});
        defer std.testing.allocator.free(listing);
        try std.testing.expectEqualStrings(listing, snapshot);
    }
}

fn projectionCase6() !void {
    const ref = "aaaaaa".*;
    for ([_]Delta{ .full, .changed }) |delta| {
        const retry = retryRow(&ref, "provider_temporary_http_429", 5);
        var state = try opened(&.{retry});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = (test_now_s + 5) * 1000 });
        try std.testing.expectEqual(Kind.pending, classOf(&state, state.find(ref).?).kind);
        _ = try step(&state, .{ .observed = .{ .read_version = testToken(1), .reference = ref, .work = fixtureWork(.{ .state = retry.state }), .opening = false } });
        _ = try respond(&state, delta, testToken(1), &.{retry});
        _ = try step(&state, .{ .conversation = null });
        try std.testing.expectEqual(Kind.pending, classOf(&state, state.find(ref).?).kind);
        try std.testing.expectEqual(test_now_s + 5, shownSince(&state, state.find(ref).?));
    }
}

test "activity before metadata and an omitted open row use the same bounded row owner" {
    const ref = "aaaaaa".*;
    var state = try testState();
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = ref });
    const settled: Observed = .{ .read_version = testToken(3), .reference = ref, .work = fixtureWork(.{ .state = .{ .stopped = .{ .since = test_now_s, .cause = .stop } } }), .opening = false };
    _ = try step(&state, .{ .observed = settled });
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
    try std.testing.expect(!state.find(ref).?.listed);
    _ = try step(&state, .{ .tick = test_now_s * 1000 });
    _ = try respond(&state, .full, testToken(2), &.{session(&ref, .{ .stopping = ago(5) }, .{ .label = "New metadata" })});
    try std.testing.expectEqualDeep(settled.work, state.workOf(state.find(ref).?));
    try std.testing.expectEqualStrings("New metadata", state.find(ref).?.label.?.slice());
    try std.testing.expectEqual(@as(usize, 1), state.order.items.len);
    _ = try refresh(&state, .full, testToken(4), &.{});
    try std.testing.expectEqualDeep(settled.work, state.workOf(state.find(ref).?));
    try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
    _ = try step(&state, .{ .conversation = null });
    _ = try step(&state, .{ .observed = settled });
    try std.testing.expectEqual(@as(usize, 0), state.rows.items.len);
}

test "full and changed metadata supply every provider without replacing newer activity work" {
    const ref = "aaaaaa".*;
    const providers = std.enums.values(provider_name.Provider);
    for ([_]Delta{ .full, .changed }) |delta| for ([_]bool{ false, true }) |known| for (providers, 0..) |provider, i| {
        const other = providers[(i + 1) % providers.len];
        var state = if (known)
            try opened(&.{session(&ref, .{ .working = ago(10) }, .{ .provider = pn(other) })})
        else
            try testState();
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        const latest: Observed = .{
            .reference = ref,
            .read_version = testToken(3),
            .work = fixtureWork(.{ .state = .{ .failed = .{ .since = test_now_s, .code = bounded(session_work.max_code_bytes, "provider_http_401"), .resets_at = null } }, .turn = 8 }),
            .opening = false,
        };
        _ = try step(&state, .{ .observed = latest });
        try std.testing.expectEqual(if (known) @as(?Provider, pn(other)) else null, state.find(ref).?.provider);
        if (!known) try std.testing.expect(band(&state) == null);
        _ = try step(&state, .{ .tick = (test_now_s * 1000) + list_interval_ms });
        const metadata = session(&ref, .{ .stopping = ago(5) }, .{ .provider = pn(provider), .label = "Listed metadata" });
        _ = try respond(&state, delta, testToken(2), &.{metadata});
        try std.testing.expectEqual(@as(?Provider, pn(provider)), state.find(ref).?.provider);
        try std.testing.expectEqualDeep(latest.work, state.find(ref).?.work());
        try std.testing.expectEqual(testToken(3), state.find(ref).?.read_version.?);
        try std.testing.expectEqual(test_now_s, shownSince(&state, state.find(ref).?));
        try std.testing.expectEqual(Band{ .trouble = .sign_in, .provider = pn(provider) }, band(&state).?);
        _ = try step(&state, .{ .conversation = null });
        try std.testing.expectEqualDeep(latest.work, state.find(ref).?.work());
        try std.testing.expectEqual(Band{ .trouble = .sign_in, .provider = pn(provider) }, band(&state).?);
        const changed = session(&ref, latest.work.state, .{ .provider = pn(other), .turn = 8 });
        _ = try refresh(&state, delta, testToken(4), &.{changed});
        try std.testing.expectEqual(Band{ .trouble = .sign_in, .provider = pn(other) }, band(&state).?);
        try std.testing.expectEqualDeep(latest.work, state.find(ref).?.work());
    };
}

const test_origin: RequestOrigin = .{ .serial = 1, .instance = null, .visit = 0 };

const TestPending = Pending(struct {
    pub const Defaults = u64;
    pub const Mcp = u64;
    pub const Detail = u64;
    pub const Check = u64;
    pub const Edit = u64;
    pub const SignOut = u64;
});

test "overview pending operations launch one at a time, favor the lent chat's stop and flush only saves on departure" {
    var state = try testState();
    defer testRelease(&state);
    var queue: TestPending.Queue = .{};
    const menu: model_picker.Menu = .{};
    const idle: TestPending.Observation = .{ .poll = .{ .at_ns = 0, .busy = false } };
    const busy: TestPending.Observation = .{ .poll = .{ .at_ns = 0, .busy = true } };
    const ref = "aaaaaa".*;
    try queue.add(.list);
    try queue.add(.{ .archive = .{ .origin = test_origin, .target = .{ .reference = ref } } });
    try queue.add(.{ .stop = .{ .origin = test_origin, .target = ref } });
    try queue.add(.{ .defaults = 1 });
    try queue.add(.restart);
    try queue.add(.restart);
    try std.testing.expect(TestPending.dispatch(&state, &queue, .lent, busy, &menu) == .idle);
    const stop = TestPending.dispatch(&state, &queue, .lent, idle, &menu).launch;
    try std.testing.expectEqualStrings(&ref, &stop.stop.target);
    try std.testing.expect(TestPending.dispatch(&state, &queue, .lent, busy, &menu) == .idle);
    try std.testing.expect(TestPending.dispatch(&state, &queue, .lent, idle, &menu).launch == .list);
    _ = try step(&state, .leave);
    try std.testing.expect(TestPending.dispatch(&state, &queue, .all, idle, &menu) == .idle);
    try std.testing.expectEqual(@as(u64, 1), queue.next(.leaving).?.defaults);
    try std.testing.expect(queue.next(.leaving).? == .restart);
    try std.testing.expect(queue.next(.leaving) == null);
    try std.testing.expectEqualStrings(&ref, &queue.queued()[0].archive.target.reference);
}

test "overview pending operations preserve the requested Host ticket at capacity and cancel the exact connection check" {
    var state = try testState();
    defer testRelease(&state);
    var queue: TestPending.Queue = .{};
    const active: TestPending.Job = .{ .connection_check = .{ .ticket = 7, .request = 11 } };
    const ticket: host_link.Ticket = .{ .slot = .host_read, .epoch = 9 };
    try queue.add(.{ .host = null });
    try queue.add(.{ .connection_check = .{ .ticket = 8, .request = 12 } });
    while (!queue.full()) try queue.add(.list);
    try std.testing.expectError(error.CommandQueueFull, queue.add(.{ .stop = .{ .origin = test_origin, .target = "aaaaaa".* } }));
    try std.testing.expect(!TestPending.admits(&state, &queue, active, false, .defaults));
    try queue.add(.{ .host = ticket });
    try queue.add(.{ .host = null });
    try std.testing.expect(TestPending.cancelCheck(&queue, active, 6) == .ignore);
    try std.testing.expect(TestPending.cancelCheck(&queue, active, 7) == .cancel);
    try std.testing.expectEqual(@as(u64, 12), TestPending.cancelCheck(&queue, active, 8).release.connection_check.request);
    try std.testing.expect(TestPending.cancelCheck(&queue, active, 8) == .ignore);
    try std.testing.expect(TestPending.admits(&state, &queue, active, false, .defaults));
    try std.testing.expect(!TestPending.admits(&state, &queue, .{ .defaults = 1 }, false, .sign_in));
    try std.testing.expect(!TestPending.admits(&state, &queue, active, true, .sign_out));
    try std.testing.expectEqualDeep(ticket, queue.next(.all).?.host.?);
}

test "overview pending operations drain accepted mutations on upgrade and send launch failures to the right owner" {
    try std.testing.expect(TestPending.quiesce(true, true, .list) == .wait);
    try std.testing.expect(TestPending.quiesce(false, true, .list) == .cancel_search);
    try std.testing.expect(TestPending.quiesce(false, false, null) == .dispatch);
    try std.testing.expect(TestPending.quiesce(false, false, .list) == .cancel_read);
    try std.testing.expect(TestPending.quiesce(false, false, .archive) == .finish);
    try std.testing.expect(TestPending.quiesce(false, false, .stop_action) == .finish);
    try std.testing.expect(TestPending.Queue.rule(.stop).launch_failure == .propagate);
    try std.testing.expect(TestPending.Queue.rule(.connection_edit).launch_failure == .deliver);
    try std.testing.expect(TestPending.Queue.rule(.start_host).launch_failure == .deliver);
}

test "overview pending operations discard an obsolete list batch before launching the next job" {
    var state = try testState();
    defer testRelease(&state);
    var queue: TestPending.Queue = .{};
    const menu: model_picker.Menu = .{};
    try queue.add(.list);
    try queue.add(.{ .stop = .{ .origin = test_origin, .target = "aaaaaa".* } });
    _ = try step(&state, .{ .host = .{ .instance = @splat(2), .started_at = test_now_s, .slots = 2, .slots_in_use = 0 } });
    const old = TestPending.dispatch(&state, &queue, .all, .{ .poll = .{ .at_ns = 0, .busy = false } }, &menu);
    try std.testing.expect(old == .discard);
    const fresh = TestPending.dispatch(&state, &queue, .all, .discarded, &menu);
    try std.testing.expectEqualStrings("aaaaaa", &fresh.launch.stop.target);
}

test "a replacement Host gets one full listing when its dial and the old page settle in either order" {
    const next: Token = .{ .instance = @splat(2), .generation = 1 };
    const stale = session("xxxxxx", .{ .idle = ago(1) }, .{ .read_version = next, .label = "Old cursor" });
    const fresh = session("bbbbbb", .{ .idle = ago(2) }, .{ .label = "Replacement" });
    for ([_]bool{ true, false }) |periodic| for ([_]bool{ false, true }) |take_old| for ([_]bool{ true, false }) |dial_first| for ([_]ListReply{
        .failed,
        .{ .page = .{ .rows = &.{stale}, .answer = .{ .delta = .full, .since = testToken(1) } } },
        .{ .page = .{ .rows = &.{stale}, .answer = null } },
    }) |reply| {
        errdefer std.debug.print("periodic={} take_old={} dial_first={} reply={any}\n", .{ periodic, take_old, dial_first, reply });
        var state = try testState();
        defer testRelease(&state);
        const old = session("aaaaaa", .{ .idle = ago(3) }, .{ .label = "Original" });
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{old}, .answer = null } } });
        _ = try step(&state, .{ .conversation = "cccccc".* });
        try std.testing.expectEqual(ChatReads.owed, state.chatReads());
        const old_chat = if (take_old) state.takeChatRead().? else null;
        const asked = if (periodic) null else probe: {
            const busy = probeOf(try step(&state, .{ .link = .lost })).?;
            _ = try step(&state, .{ .host = null });
            _ = try step(&state, .{ .host_seen = .{ .ticket = busy, .seen = .held, .instance = null, .start_available = false } });
            const retry = dialOf(try step(&state, .{ .tick = testLinkDue(&state) })).?;
            break :probe probeOf(try step(&state, .{ .link = .{ .dialed = .{ .ticket = retry, .outcome = .{ .refused = .instance_changed } } } })).?;
        };
        _ = try step(&state, .{ .host = .{ .instance = next.instance, .started_at = test_now_s, .slots = 2, .slots_in_use = 0 } });
        if (asked) |probe| _ = try step(&state, .{ .host_seen = .{ .ticket = probe, .seen = .up, .instance = next.instance, .start_available = false } });
        try std.testing.expect(state.chatReads() != .owed);
        try std.testing.expect(state.takeChatRead() == null);
        const dial = dialOf(try step(&state, .{ .tick = testLinkDue(&state) })).?;
        const connected: Event = .{ .link = .{ .dialed = .{ .ticket = dial, .outcome = .open } } };
        const delivered: Event = .{ .list = reply };
        const first = try step(&state, if (dial_first) connected else delivered);
        const first_read = state.takeChatRead();
        try std.testing.expectEqual(dial_first, first_read != null);
        const second = try step(&state, if (dial_first) delivered else connected);
        const second_read = state.takeChatRead();
        try std.testing.expectEqual(!dial_first, second_read != null);
        const new_chat = first_read orelse second_read.?;
        try std.testing.expectEqualStrings("cccccc", &new_chat.chat);
        try std.testing.expectEqual(next.instance, new_chat.instance);
        if (old_chat) |previous| {
            try std.testing.expectEqual(testToken(0).instance, previous.instance);
            try std.testing.expect(!std.meta.eql(previous.ticket, new_chat.ticket));
        }
        try std.testing.expect(state.takeChatRead() == null);
        const request: Effect = .{ .list = .{ .since = null, .archive = .active } };
        const watch: Effect = .{ .link = .{ .send_watch = .all } };
        try expectEffects(if (dial_first) &.{watch} else &.{}, first);
        try expectEffects(if (dial_first) &.{request} else &.{ request, watch }, second);
        try std.testing.expect(state.find(stale.reference) == null);
        try expectEffects(&.{}, try respond(&state, .full, next, &.{fresh}));
        try expectEachOnce(&state, &.{"bbbbbb"});
    };
}

test "only a Host handshake rebases read revisions and rejects old traversals and replies" {
    const ref = "aaaaaa".*;
    var state = try opened(&.{session(&ref, .{ .stopping = ago(10) }, .{})});
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = ref });
    const stopped: session_work.Work = fixtureWork(.{ .state = .{ .stopped = .{ .since = test_now_s, .cause = .stop } } });
    _ = try step(&state, .{ .observed = .{ .read_version = testToken(100), .reference = ref, .work = stopped, .opening = false } });
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    const old_page = [_]Listed{session(&ref, .{ .stopping = ago(10) }, .{})};
    var row = old_page[0];
    row.read_version = testToken(101);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{row}, .answer = null } } });
    const next: Token = .{ .instance = @splat(0x11), .generation = 1 };
    _ = try step(&state, .{ .host = .{ .instance = next.instance, .started_at = test_now_s + 1, .slots = 2, .slots_in_use = 0 } });
    _ = try respond(&state, .full, testToken(101), &.{});
    try std.testing.expectEqualDeep(stopped, state.workOf(state.find(ref).?));
    try std.testing.expect(state.walk.token() == null);
    const finished: session_work.Work = fixtureWork(.{ .state = .{ .finished = ago(0) } });
    _ = try step(&state, .{ .observed = .{ .read_version = next, .reference = ref, .work = finished, .opening = false } });
    _ = try step(&state, .{ .observed = .{ .read_version = testToken(200), .reference = ref, .work = stopped, .opening = false } });
    _ = try testWalk(&state);
    _ = try respond(&state, .not_modified, testToken(200), &.{});
    try std.testing.expect(state.walk.token() == null);
    try std.testing.expectEqualDeep(finished, state.workOf(state.find(ref).?));
    _ = try testWalk(&state);
    _ = try respond(&state, .full, next, &.{session(&ref, finished.state, .{})});
    try std.testing.expectEqualDeep(next, state.walk.token().?);
    try std.testing.expectEqualDeep(finished, state.workOf(state.find(ref).?));
}

test "SUI-135 Configure ledger retains each unknown through later edits and Session switches" {
    const ref = "k7m2qx".*;
    const a: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const b: [36]u8 = "01234567-89ab-4cde-8012-0123456789ac".*;
    const store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-a");
    for ([_]bool{ false, true }) |second_unknown| {
        var state = try opened(&.{session(&ref, .{ .idle = ago(0) }, .{})});
        defer testRelease(&state);
        const first = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort medium" } } } } });
        try std.testing.expect(first.intent_admission == .reserved);
        _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .completed = .{ .origin = first.intent_admission.reserved, .completion = .{ .outcome = .{ .unconfirmed = .{ .key = a, .store = store } } } } } } } });
        const next = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort high" } } } } });
        try std.testing.expect(next.intent_admission == .reserved);
        const second: configure_outcome.Outcome = if (second_unknown) .{ .unconfirmed = .{ .key = b, .store = store } } else .{ .accepted = null };
        _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .completed = .{ .origin = next.intent_admission.reserved, .completion = .{ .outcome = second } } } } } });
        _ = try step(&state, .{ .conversation = null });
        _ = try step(&state, .{ .conversation = ref });
        try std.testing.expectEqual(@as(usize, if (second_unknown) 2 else 1), state.request_count);
        try std.testing.expect(state.requests[0].text.eql(&a));
        if (second_unknown) try std.testing.expect(state.requests[1].text.eql(&b));
        var guidance: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer guidance.deinit();
        try writeDeparture(&state, null, &guidance.writer);
        try std.testing.expect(std.mem.indexOf(u8, guidance.written(), &a) != null);
        try std.testing.expect(std.mem.indexOf(u8, guidance.written(), "effort medium") != null);
        try std.testing.expectEqual(second_unknown, std.mem.indexOf(u8, guidance.written(), &b) != null);
        var status: [max_unconfirmed_line_bytes]u8 = undefined;
        try std.testing.expect(unconfirmedLine(&state, &status) != null);
        const other_store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-b");
        _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = .{ .original = .{ .key = a, .store = other_store }, .accepted = true } } } } });
        try std.testing.expectEqual(@as(usize, if (second_unknown) 2 else 1), state.request_count);
        _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = .{ .original = .{ .key = a, .store = store }, .accepted = true } } } } });
        try std.testing.expectEqual(@as(usize, @intFromBool(second_unknown)), state.request_count);
        if (second_unknown) try std.testing.expect(state.requests[0].text.eql(&b));
    }
}

test "SUI-135 Configure ledger capacity is released only by the matching observed receipt" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .idle = ago(0) }, .{})});
    defer testRelease(&state);
    var first: [36]u8 = undefined;
    const store = try @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes).from("/store-a");
    for (0..max_requests) |at| {
        var key: [36]u8 = "01234567-89ab-4cde-8012-0123456789a0".*;
        key[35] = '0' + @as(u8, @intCast(at));
        if (at == 0) first = key;
        const reserved = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort: high" } } } } });
        try std.testing.expect(reserved.intent_admission == .reserved);
        _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .completed = .{ .origin = reserved.intent_admission.reserved, .completion = .{ .outcome = .{ .unconfirmed = .{ .key = key, .store = store } } } } } } } });
    }
    const refused = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort: low" } } } } });
    try std.testing.expect(refused.intent_admission == .refused);
    const unrelated: [36]u8 = "01234567-89ab-4cde-8012-0123456789af".*;
    _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = .{ .original = .{ .key = unrelated, .store = store }, .accepted = true } } } } });
    try std.testing.expectEqual(@as(usize, max_requests), state.request_count);
    _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = .{ .original = .{ .key = first, .store = store }, .accepted = true } } } } });
    try std.testing.expectEqual(@as(usize, max_requests - 1), state.request_count);
    const next = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort: low" } } } } });
    try std.testing.expect(next.intent_admission == .reserved);
}

test "a conflicting Configure cannot reuse the earlier edit's receipt to change the default effort" {
    const ref = "k7m2qx".*;
    const original: configure_outcome.Original = .{ .key = "01234567-89ab-4cde-8012-0123456789ab".*, .store = try .from("/store-a") };
    const provider = connection.Name.parse("codex").?;
    var state = try opened(&.{session(&ref, .{ .idle = ago(0) }, .{})});
    defer testRelease(&state);
    const receipt: configure_outcome.Resolved = .{ .original = original, .accepted = true, .choice = .{ .connection = provider, .model = try .from("gpt-5.5"), .effort = .high } };
    const edits = [_]struct { text: []const u8, effort: ReasoningEffort, outcome: configure_outcome.Outcome, recover: bool }{
        .{ .text = "/effort high", .effort = .high, .outcome = configure_outcome.failed(original, true), .recover = true },
        .{ .text = "/effort low", .effort = .low, .outcome = configure_outcome.of(original, .{ .result = .conflict, .replayed = false }), .recover = false },
    };
    for (edits, 7..) |edit, revision| {
        const intent: configure_outcome.Intent = .{ .text = edit.text, .remember = .{ .connection = provider, .revision = revision } };
        const reserved = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = intent } } } });
        try std.testing.expect(reserved.intent_admission == .reserved);
        const completion: configure_outcome.Completion = .{ .outcome = edit.outcome, .default_effort = .{ .set = edit.effort } };
        const completed = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .completed = .{ .origin = reserved.intent_admission.reserved, .completion = completion } } } } });
        try std.testing.expect(completed.remember_chat == null);
        const pending = latestUnknownConfigure(&state, ref);
        const observed = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = receipt } } } });
        if (edit.recover) {
            const confirmed = observed.remember_chat orelse return error.MissingConfirmedChoice;
            try std.testing.expectEqualDeep(receipt.choice.?, confirmed.accepted.choice);
            try std.testing.expectEqual(ReasoningEffort.high, confirmed.default_effort.set);
        } else try std.testing.expect(observed.remember_chat == null);
        try std.testing.expectEqual(edit.recover, pending != null);
        try std.testing.expect(latestUnknownConfigure(&state, ref) == null);
    }
}

test "SUI-135 identical Configure keys in different Stores retire independently" {
    const ref = "k7m2qx".*;
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const Original = configure_outcome.Original;
    const a: Original = .{ .key = key, .store = try .from("/store-a") };
    const b: Original = .{ .key = key, .store = try .from("/store-b") };
    var state = try opened(&.{session(&ref, .{ .idle = ago(0) }, .{})});
    defer testRelease(&state);
    const provider = connection.Name.parse("codex").?;
    for ([_]Original{ a, b }, [_]configure_outcome.EffortEdit{ .{ .set = .medium }, .clear }, 7..) |original, effort, revision| {
        const reserved = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort: medium", .remember = .{ .connection = provider, .revision = revision } } } } } });
        try std.testing.expect(reserved.intent_admission == .reserved);
        _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .completed = .{ .origin = reserved.intent_admission.reserved, .completion = .{ .outcome = .{ .unconfirmed = original }, .default_effort = effort } } } } } });
    }
    var snapshot: [max_requests]Original = undefined;
    try std.testing.expectEqual(@as(usize, 2), unknownConfigureKeys(&state, ref, &snapshot));
    _ = try step(&state, .{ .conversation = null });
    _ = try step(&state, .{ .conversation = ref });
    const recovered: configure_outcome.Resolved = .{ .original = b, .accepted = true, .choice = .{ .connection = provider, .model = try .from("gpt-5.5"), .effort = .medium } };
    const wrong_session = try step(&state, .{ .conversed = .{ .reference = "a1b2c3".*, .work = .idle, .input = .{ .configure = .{ .observed = recovered } } } });
    try std.testing.expect(wrong_session.remember_chat == null);
    const observed = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = recovered } } } });
    const confirmed = observed.remember_chat orelse return error.MissingConfirmedChoice;
    try std.testing.expectEqual(@as(?u64, 8), confirmed.revision);
    try std.testing.expect(confirmed.accepted.store.eql("/store-b") and confirmed.accepted.choice.model.eql("gpt-5.5") and confirmed.accepted.choice.effort == .medium);
    try std.testing.expect(confirmed.default_effort == .clear);
    const replay = try step(&state, .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .observed = recovered } } } });
    try std.testing.expect(replay.remember_chat == null);
    try std.testing.expectEqual(@as(usize, 1), state.request_count);
    try std.testing.expect(state.requests[0].text.eql(&key));
    try std.testing.expect(state.requests[0].configure_store.eql("/store-a"));
}

test "SUI-135 maximum Configure departure guidance fits its shared bound" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .idle = ago(0) }, .{})});
    defer testRelease(&state);
    const store: [@import("store_path.zig").max_bytes]u8 = @splat(0x1b);
    const intent: [max_configure_intent_bytes]u8 = @splat('i');
    const key: [max_handle_bytes]u8 = @splat('a');
    for (0..max_requests) |at| {
        state.requests[at] = .{ .kind = .configure, .session = ref, .status = .unknown };
        try state.requests[at].text.set(&key);
        try state.requests[at].configure_store.set(&store);
        try state.requests[at].configure_intent.set(&intent);
    }
    state.request_count = max_requests;
    var bytes: [max_departure_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writeDeparture(&state, null, &out);
    try std.testing.expectEqual(@as(usize, max_requests), std.mem.count(u8, out.buffered(), "may apply this older setting"));
    try std.testing.expectEqual(@as(usize, max_requests * store.len), std.mem.count(u8, out.buffered(), "\\x1b"));
    try state.requests[0].configure_store.set("/tmp/\u{202e}store");
    out = .fixed(&bytes);
    try writeDeparture(&state, null, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\\u202e") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\u{202e}") == null);
}

test "SUI-135 an unknown Send's key outranks a newer unconfirmed Configure on the status line" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .idle = ago(0) }, .{})});
    defer testRelease(&state);
    state.requests[0] = .{ .kind = .send, .session = ref, .status = .unknown };
    state.requests[1] = .{ .kind = .configure, .session = ref, .status = .unknown };
    state.request_count = 2;
    var line: [max_unconfirmed_line_bytes]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, unconfirmedLine(&state, &line).?.words, "send not confirmed") != null);
    state.requests[0].status = .done;
    try std.testing.expect(std.mem.indexOf(u8, unconfirmedLine(&state, &line).?.words, "Config unconfirmed") != null);
}

test "an original Esc left unconfirmed is named at once and recovered on departure, until the ledger is full" {
    var line: [max_unconfirmed_line_bytes]u8 = undefined;
    const refs = [_]Reference{ "k7m2qx".*, "r4t9vw".* };
    var rows: [refs.len]Listed = undefined;
    for (&rows, &refs, 0..) |*row, *ref, n| row.* = session(ref, .{ .working = ago(10 * (n + 1)) }, .{});
    var state = try opened(&rows);
    defer testRelease(&state);
    const saved_key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const reserved_key: [36]u8 = "fedcba98-7654-4321-8fed-cba987654321".*;
    try std.testing.expectEqual(null, unconfirmedLine(&state, &line));
    try expectEffects(&.{}, try step(&state, .{ .unconfirmed = .{ .reference = refs[0], .recovery = .{ .saved = .{ .original = .{ .kind = .decision, .key = saved_key }, .rejected = false } } } }));
    try say_text.expect("! Not confirmed · rui request recover " ++ saved_key, unconfirmedLine(&state, &line).?);
    try std.testing.expectEqual(null, state.notice);
    _ = try press(&state, .next);
    try say_text.expect("! Not confirmed · rui request recover " ++ saved_key, unconfirmedLine(&state, &line).?);
    try expectEffects(&.{}, try step(&state, .{ .unconfirmed = .{ .reference = refs[1], .recovery = .{ .uncertain = reserved_key } } }));
    try say_text.expect("! r4t9vw: send not confirmed; details on exit", unconfirmedLine(&state, &line).?);
    while (canHoldSend(&state)) try expectEffects(&.{}, try step(&state, .{ .unconfirmed = .{ .reference = refs[0], .recovery = .{ .saved = .{ .original = .{ .kind = .message, .key = saved_key }, .rejected = false } } } }));
    try std.testing.expectEqual(@as(usize, max_requests), state.request_count);
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try writeDeparture(&state, null, &departure.writer);
    const lines = departure.written();
    try std.testing.expect(std.mem.startsWith(u8, lines, "rui: Decision not confirmed. Use rui request recover " ++ saved_key ++ " to retry the exact original; do not resubmit it.\n" ++
        "rui: Capture not confirmed. Inspect rui request list for reserved key " ++ reserved_key ++ "; reservation does not prove publication. Recover only that original, never replacement input.\n"));
    try std.testing.expectEqual(@as(usize, max_requests - 2), std.mem.count(u8, lines, "rui: Message not confirmed. Use rui request recover " ++ saved_key));
}

fn stopCase2() !void {
    const refs = [_]Reference{ "k7m2qx".*, "r4t9vw".*, "a1b2c3".*, "b2c3d4".*, "c3d4e5".*, "d4e5f6".*, "f6g7h8".*, "g7h8j9".*, "m1n2p3".* };
    comptime std.debug.assert(refs.len == max_requests + 1);
    var rows: [refs.len]Listed = undefined;
    for (&rows, &refs, 0..) |*row, *ref, n| row.* = session(ref, .{ .working = ago(10 * (n + 1)) }, .{});
    var state = try opened(&rows);
    defer testRelease(&state);
    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();
    var stopped: [max_requests]Reference = undefined;
    for (&stopped, 0..) |*ref, n| {
        if (n != 0) try expectEffects(&.{}, try press(&state, .next));
        ref.* = state.cursor.selected.session;
        for (stopped[0..n]) |earlier| try std.testing.expect(!std.mem.eql(u8, &earlier, ref));
        var bytes: [32]u8 = undefined;
        const handle = try std.fmt.bufPrint(&bytes, "stop-handle-{d}", .{n});
        var notice: [128]u8 = undefined;
        const recover = try std.fmt.bufPrint(&notice, "! {s} stop unconfirmed · details on exit", .{ref});
        const origin = try expectCommand(.stop, ref.*, try press(&state, .stop));
        try expectOnlyListing(try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = handle } } }));
        try expectNotice(&state, recover);
        try std.testing.expectEqual(Kind.stopping, classOf(&state, state.find(ref.*).?).kind);
        state.notice = null;
        try expectEffects(&.{}, try press(&state, .stop));
        try expectEffects(&.{}, try press(&state, .stop));
        try expectNotice(&state, recover);
        try expected.writer.print("rui: Stop for {s} is unconfirmed. Check with rui request inspect {s}\n" ++
            "Resending can stop newer work. To resend, run rui request recover {s}\n", .{ ref, handle, handle });
    }
    try expectEffects(&.{}, try press(&state, .next));
    const last = state.cursor.selected.session;
    for (stopped) |earlier| try std.testing.expect(!std.mem.eql(u8, &earlier, &last));
    try expectEffects(&.{}, try press(&state, .stop));
    try expectEffects(&.{}, try press(&state, .stop));
    try expectNotice(&state, "! Busy; try again shortly.");
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try writeDeparture(&state, null, &departure.writer);
    try std.testing.expectEqualStrings(expected.written(), departure.written());
}

const tab_row_80 = "   Chats  Archived                                             ⌕ Search   ✚ New";
const tab_row_80_ascii = "   Chats  Archived                                             S Search   + New";

fn expectScreenLine(state: *State, line: usize, expected: []const u8) !void {
    const text = try screenText(state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (0..line) |_| _ = lines.next();
    try std.testing.expectEqualStrings(expected, lines.next().?);
}

test "session resume opens its Session through the overview, which then keeps it selected" {
    for ([_]bool{ false, true }) |attached_first| {
        var state = try testState();
        defer testRelease(&state);
        try expectEffects(&.{ .{ .open = .{ .reference = "c3d4e5".* } }, .{ .list_models = .list } }, try step(&state, .{ .open = "c3d4e5".* }));
        if (attached_first) _ = try step(&state, .{ .conversation = "c3d4e5".* });
        _ = try respond(&state, .full, testToken(1), &mixed);
        try expectSelected(&state, "c3d4e5");
        if (!attached_first) {
            _ = try step(&state, .{ .conversation = "c3d4e5".* });
            try expectSelected(&state, "c3d4e5");
        }
    }
}

test "a first line read one byte past the kept bound shows it was cut" {
    var line: [max_line_read_bytes]u8 = @splat('a');
    try std.testing.expect(std.mem.endsWith(u8, session_line.cut(max_line_bytes, session_line.firstLine(&line)).slice(), "…"));
    try std.testing.expect(!std.mem.endsWith(u8, session_line.cut(max_line_bytes, session_line.firstLine(line[0..max_line_bytes])).slice(), "…"));
}

test "a first line arriving titles its unlabelled row" {
    var state = try testState();
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = test_now_s * 1000 });
    _ = try testWalk(&state);
    const first: Read = .{ .reference = "h8q2mz".*, .position = 1, .admission = 4, .content = test_first };
    const second: Read = .{ .reference = "f6g7h8".*, .position = 1, .admission = 9, .content = test_first };
    const third: Read = .{ .reference = "p3q4r5".*, .position = 1, .admission = 4, .content = test_first };
    var early: Reads = .{ .len = 1 };
    early.items[0] = first;
    var later: Reads = .{ .len = 2 };
    later.items[0..2].* = .{ second, third };
    try expectEffects(&.{ .continue_list, .{ .read_first_lines = early } }, try step(&state, .{ .list = .{ .page = .{ .rows = mixed[0..max_page_rows], .answer = null } } }));
    try expectEffects(&.{ .continue_list, .{ .read_first_lines = later } }, try step(&state, .{ .list = .{ .page = .{ .rows = mixed[max_page_rows .. 2 * max_page_rows], .answer = null } } }));
    try expectEffects(&.{}, try step(&state, .{ .list = .{ .page = .{ .rows = mixed[2 * max_page_rows ..], .answer = .{ .delta = .full, .since = testToken(1) } } } }));
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "h8q2mz".*, .admission = 4, .line = "  summarize yesterday's CI failures\r\nand say which are new" } }));
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "f6g7h8".*, .admission = 9, .line = null } }));
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "p3q4r5".*, .admission = 5, .line = "not this one" } }));
    try std.testing.expectEqualStrings("summarize yesterday's CI failures", state.lineOf(state.find("h8q2mz".*).?).?);
    try std.testing.expectEqual(FirstLineRead.unavailable, state.find("f6g7h8".*).?.line);
    try std.testing.expectEqual(FirstLineRead.requested, state.find("p3q4r5".*).?.line);
    try expectScreenLine(&state, position(&state, "h8q2mz".*).? + 1, "   summarize yesterday's CI failures                                        12m");
    try expectEffects(&.{}, try refresh(&state, .changed, testToken(2), &.{session("h8q2mz", .{ .working = ago(0) }, .{ .yours = true })}));
    try std.testing.expectEqualStrings("summarize yesterday's CI failures", state.lineOf(state.find("h8q2mz".*).?).?);
    const f6g7h8 = session("f6g7h8", .{ .idle = ago(0) }, .{ .first = .{ .position = 1, .admission = 9, .sender = "k7m2qx".*, .content = test_first } });
    try expectEffects(&.{}, try refresh(&state, .changed, testToken(3), &.{f6g7h8}));
    var next_turn = mixed;
    next_turn[1].turn = 2;
    try expectEffects(&.{}, try refresh(&state, .full, testToken(4), &next_turn));
    try std.testing.expectEqual(FirstLineRead.unavailable, state.find("f6g7h8".*).?.line);
    try std.testing.expectEqualStrings("summarize yesterday's CI failures", state.lineOf(state.find("h8q2mz".*).?).?);
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "h8q2mz".*, .admission = 4, .line = "a second answer" } }));
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "f6g7h8".*, .admission = 9, .line = "a late answer" } }));
    try std.testing.expectEqualStrings("summarize yesterday's CI failures", state.lineOf(state.find("h8q2mz".*).?).?);
    try std.testing.expectEqual(FirstLineRead.unavailable, state.find("f6g7h8".*).?.line);
    var again: Reads = .{};
    again.items[0] = .{ .reference = "f6g7h8".*, .position = 2, .admission = 12, .content = test_first };
    again.len = 1;
    try expectEffects(&.{.{ .read_first_lines = again }}, try refresh(&state, .changed, testToken(5), &.{session("f6g7h8", .{ .idle = ago(0) }, .{ .first = .{ .position = 2, .admission = 12, .sender = null, .content = test_first } })}));
}

test "a first line with no answer is asked for again by the next listing" {
    var state = try testState();
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = test_now_s * 1000 });
    const rows = [_]Listed{session("h8q2mz", .{ .finished = ago(60) }, .{})};
    var reads: Reads = .{};
    reads.items[0] = .{ .reference = "h8q2mz".*, .position = 1, .admission = 4, .content = test_first };
    reads.len = 1;
    try expectEffects(&.{.{ .read_first_lines = reads }}, try respond(&state, .full, testToken(1), &rows));
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "h8q2mz".*, .admission = 4, .line = null, .unanswered = true } }));
    try std.testing.expectEqual(FirstLineRead.unread, state.find("h8q2mz".*).?.line);
    try expectEffects(&.{.{ .read_first_lines = reads }}, try refresh(&state, .not_modified, testToken(1), &.{}));
}

test "Host facts change only the counts line, and a row from before a restart still says working" {
    const listed = [_]Listed{
        session("k7m2qx", .{ .working = ago(40) }, .{ .label = "Admitted before the restart" }),
        session("h8q2mz", .{ .working = ago(5) }, .{ .label = "Admitted after it" }),
        session("d4e5f6", .{ .pending = ago(5) }, .{ .label = "Waiting for a slot" }),
    };
    var state = try opened(&listed);
    defer testRelease(&state);
    const before = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(before);
    try expectScreenLine(&state, 0, tab_row_80);
    _ = try step(&state, .{ .host = .{ .started_at = test_now_s - 20, .slots = 2, .slots_in_use = 2 } });
    try expectScreenLine(&state, 0, tab_row_80);
    const after = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before[std.mem.indexOf(u8, before, tab_row_80).?..], after[std.mem.indexOf(u8, after, tab_row_80).?..]);
    try std.testing.expect(std.mem.indexOf(u8, after, " ◜ Admitted before the restart") != null);
    var quiet = try opened(&listed);
    defer testRelease(&quiet);
    const facts: Host = .{ .instance = testToken(1).instance, .started_at = test_now_s - 20, .slots = 2, .slots_in_use = 2 };
    _ = try step(&quiet, .{ .host = facts });
    _ = try step(&quiet, .{ .memory = .{ .rui = 38 * mib, .tools = null } });
    _ = try refresh(&quiet, .changed, testToken(2), &listed);
    const revision = quiet.presentation_revision;
    _ = try step(&quiet, .{ .host = facts });
    _ = try step(&quiet, .{ .memory = .{ .rui = 38 * mib, .tools = null } });
    _ = try refresh(&quiet, .changed, testToken(3), &listed);
    try std.testing.expectEqual(revision, quiet.presentation_revision);
    _ = try refresh(&quiet, .changed, testToken(4), &.{session("k7m2qx", .{ .finished = ago(1) }, .{ .label = "Admitted before the restart", .turn = 1 })});
    try std.testing.expect(quiet.presentation_revision != revision);
}

test "a row from another Workspace keeps its title at every width" {
    var state = try opened(&.{
        session("a1b2c3", .{ .working = ago(5) }, .{ .label = "Profile the queue" }),
        session("d4e5f6", .{ .working = ago(5) }, .{ .label = "Trace the shutdown" }),
    });
    defer testRelease(&state);
    for (40..120) |width| {
        const text = try screenText(&state, @intCast(width), 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "Profile") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Trace") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "project") == null);
    }
}

test "the selection stays on its Session when it moves from active to finished" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    _ = try press(&state, .next);
    try expectSelected(&state, "e5f6g7");
    _ = try refresh(&state, .changed, testToken(2), &.{session("e5f6g7", .{ .finished = ago(0) }, .{ .label = "List unused build steps" })});
    try expectSelected(&state, "e5f6g7");
    try std.testing.expectEqual(session_class.Standing.done, classOf(&state, state.find("e5f6g7".*).?).standing);
    try expectEffects(&.{ .{ .open = .{ .reference = "e5f6g7".* } }, .{ .list_models = .list } }, try submit(&state));
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "   List unused build steps") != null);
    _ = try press(&state, .next);
    try expectSelected(&state, "c3d4e5");
    _ = try press(&state, .next);
    try expectSelected(&state, "k7m2qx");
    state.cursor.selected = .{ .session = "m1n2p3".* };
    _ = try refresh(&state, .changed, testToken(3), &.{session("m1n2p3", .{ .finished = ago(10 * 86400) }, .{ .label = "Explain provider output parsing" })});
    try expectSelected(&state, "m1n2p3");
    try std.testing.expectEqual(state.order.items.len, Lines.count(&state));
}

fn sentRecords(state: *State, into: []StatusRecord) []StatusRecord {
    var count: usize = 0;
    var unsettled = state.unsettledStatuses();
    while (unsettled.next()) |record| : (count += 1) into[count] = record;
    for (into[0..count]) |record| state.statusTaken(record.taken());
    return into[0..count];
}

fn expectRecords(expected: []const StatusRecord, actual: []const StatusRecord) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqualStrings(&want.reference, &got.reference);
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqual(want.status, got.status);
    }
}

test "SUI-139 Archived window withdraws its prior program status" {
    const ref = "b4n8wd".*;
    for ([_]bool{ false, true }) |delivered| for ([_]bool{ false, true }) |current_host| {
        var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{ .label = "Busy", .turn = 1 })});
        defer testRelease(&state);
        if (delivered) {
            var before: [8]StatusRecord = undefined;
            const sent = sentRecords(&state, &before);
            try std.testing.expectEqual(@as(usize, 1), sent.len);
            try std.testing.expectEqualStrings(&ref, &sent[0].reference);
            try std.testing.expectEqual(attention.Status.working, sent[0].status.?);
        }
        var effects: Effects = .{};
        try changeArchiveView(&state, .archived, &effects);
        const read = effects.slice()[0].read_archived;
        const archived = session(&ref, .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .{ .label = "Busy", .archive_state = .archived, .archive_seq = 10 });
        var version = testToken(2);
        if (!current_host) version.instance = @splat(0xcd);
        _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = version, .rows = &.{archived}, .first = 10, .last = 10, .more_above = false, .more_below = false } } });
        var after: [8]StatusRecord = undefined;
        const records = sentRecords(&state, &after);
        const changed = delivered == current_host;
        try std.testing.expectEqual(@as(usize, @intFromBool(changed)), records.len);
        if (changed) {
            try std.testing.expectEqualStrings(&ref, &records[0].reference);
            if (current_host) {
                try std.testing.expectEqual(null, records[0].status);
            } else {
                try std.testing.expectEqual(attention.Status.working, records[0].status.?);
            }
        }
        try std.testing.expect(state.statusesSettled());
    };
}

test "listings give each Session one program status record that follows its changes, and clear it once unlisted" {
    const listed = [_]Listed{
        session("m2j7fs", .{ .finished = ago(0) }, .{ .label = "Old finish", .turn = 1 }),
        session("b4n8wd", .{ .working = ago(0) }, .{ .label = "Busy", .turn = 1 }),
        session("a1b2c3", .{ .approval = ago(0) }, .{ .label = "Waits", .turn = 1, .first_action = 3 }),
        session("p3c6tz", .{ .idle = ago(0) }, .{ .label = "Resting" }),
    };
    var state = try opened(&listed);
    defer testRelease(&state);
    var records: [8]StatusRecord = undefined;
    try expectRecords(&.{
        .{ .reference = "a1b2c3".*, .name = "Waits", .status = .blocked },
        .{ .reference = "b4n8wd".*, .name = "Busy", .status = .working },
    }, sentRecords(&state, &records));
    _ = try refresh(&state, .full, testToken(2), &listed);
    try std.testing.expect(state.statusesSettled());
    _ = try refresh(&state, .full, testToken(3), &.{
        listed[0],
        session("b4n8wd", .{ .finished = ago(0) }, .{ .label = "Busy", .turn = 1 }),
        listed[3],
        session("z9y8x7", .{ .failed = .{ .since = test_now_s, .code = .{}, .resets_at = null } }, .{ .label = "New", .turn = 1 }),
    });
    try expectRecords(&.{
        .{ .reference = "a1b2c3".*, .name = "", .status = null },
        .{ .reference = "b4n8wd".*, .name = "Busy", .status = .done },
        .{ .reference = "z9y8x7".*, .name = "New", .status = .failed },
    }, sentRecords(&state, &records));
    _ = try step(&state, .{ .open = "b4n8wd".* });
    try expectRecords(&.{.{ .reference = "b4n8wd".*, .name = "Busy", .status = .idle }}, sentRecords(&state, &records));
    _ = try refresh(&state, .changed, testToken(4), &.{session("b4n8wd", .{ .finished = ago(0) }, .{ .label = "Busy", .turn = 1 })});
    try std.testing.expect(state.statusesSettled());
    _ = try refresh(&state, .changed, testToken(5), &.{session("b4n8wd", .{ .finished = ago(0) }, .{ .label = "Busy", .turn = 2 })});
    try expectRecords(&.{.{ .reference = "b4n8wd".*, .name = "Busy", .status = .done }}, sentRecords(&state, &records));
    _ = try refresh(&state, .changed, testToken(6), &.{session("b4n8wd", .{ .finished = ago(0) }, .{ .label = "Busy", .turn = 3 })});
    try expectRecords(&.{.{ .reference = "b4n8wd".*, .name = "Busy", .status = .done }}, sentRecords(&state, &records));
    state.statusesCleared();
    try expectRecords(&.{
        .{ .reference = "b4n8wd".*, .name = "Busy", .status = .done },
        .{ .reference = "z9y8x7".*, .name = "New", .status = .failed },
    }, sentRecords(&state, &records));
    _ = try refresh(&state, .changed, testToken(7), &.{session("b4n8wd", .{ .finished = ago(0) }, .{ .label = "Lane four", .turn = 3 })});
    try expectRecords(&.{.{ .reference = "b4n8wd".*, .name = "Lane four", .status = .done }}, sentRecords(&state, &records));
    _ = try refresh(&state, .changed, testToken(8), &.{session("b4n8wd", .{ .finished = ago(0) }, .{ .label = "Lane four", .turn = 3 })});
    try std.testing.expect(state.statusesSettled());
}

test "statuses are owed while any is unsettled, and after a shown status until it is cleared" {
    const ref = "b4n8wd".*;
    const working = session(&ref, .{ .working = ago(0) }, .{ .label = "Busy", .turn = 1 });
    const idle = session(&ref, .{ .idle = ago(0) }, .{ .label = "Busy" });
    var records: [8]StatusRecord = undefined;

    var quiet = try opened(&.{idle});
    defer testRelease(&quiet);
    try std.testing.expect(quiet.statusesSettled() and !quiet.statusesOwed() and !quiet.statusesShown());

    var state = try opened(&.{working});
    defer testRelease(&state);
    try std.testing.expect(!state.statusesSettled() and state.statusesOwed() and !state.statusesShown());
    _ = sentRecords(&state, &records);
    try std.testing.expect(state.statusesSettled() and state.statusesOwed() and state.statusesShown());
    state.statusesCleared();
    try std.testing.expect(!state.statusesShown() and state.statusesOwed());
    state.statusTaken(.{ .reference = ref, .delivered = .none });
    try std.testing.expect(!state.statusesShown());
}

test "a later wait is a blocked record again, though no listing read the Session at work between" {
    const waiting = session("a1b2c3", .{ .approval = ago(0) }, .{ .label = "Waits", .turn = 1, .first_action = 3 });
    var state = try opened(&.{waiting});
    defer testRelease(&state);
    var records: [8]StatusRecord = undefined;
    const blocked: StatusRecord = .{ .reference = "a1b2c3".*, .name = "Waits", .status = .blocked };
    try expectRecords(&.{blocked}, sentRecords(&state, &records));
    _ = try refresh(&state, .full, testToken(2), &.{waiting});
    try std.testing.expect(state.statusesSettled());
    _ = try refresh(&state, .full, testToken(3), &.{session("a1b2c3", .{ .approval = ago(0) }, .{ .label = "Waits", .turn = 1, .first_action = 4 })});
    try expectRecords(&.{blocked}, sentRecords(&state, &records));
    _ = try refresh(&state, .full, testToken(4), &.{session("a1b2c3", .{ .approval = ago(0) }, .{ .label = "Waits", .turn = 2, .first_action = 9 })});
    try expectRecords(&.{blocked}, sentRecords(&state, &records));
}

const CursorProbe = enum { first, last, next, previous, left, right, click_first_row, click_last_row, click_gone, click_new, click_sessions, click_archived, vanish, leave_conversation };

fn cursorExpected(before: Selection, domain: []const Selection, tab: Selection, probe: CursorProbe, vanished: ?Reference) Selection {
    const last = domain.len - 1;
    const at: ?usize = for (domain, 0..) |entry, index| {
        if (std.meta.eql(entry, before)) break index;
    } else null;
    return switch (probe) {
        .first => domain[0],
        .last => domain[last],
        .next => if (before == .none) domain[if (domain.len > 3) 2 else last] else domain[@min(at.? + 1, last)],
        .previous => if (before == .none) tab else domain[at.? -| 1],
        .left => if (before == .archived) .sessions else before,
        .right => if (before == .sessions) .archived else before,
        .click_first_row => domain[2],
        .click_last_row => domain[last - 1],
        .click_gone, .leave_conversation => before,
        .click_new => .new_session,
        .click_sessions => .sessions,
        .click_archived => .archived,
        .vanish => if (before == .session and vanished != null and std.mem.eql(u8, &before.session, &vanished.?)) .none else before,
    };
}

test "Overview cursor decides every selection change" {
    const refs = [_][6]u8{ "aaaaaa".*, "bbbbbb".*, "cccccc".*, "zzzzzz".* };
    var archived_host: [4]Listed = undefined;
    for (refs[0..3], 0..) |*ref, index| archived_host[index] = session(ref, .{ .stopped = .{ .since = test_now_s - index - 1, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = 3 - index });
    for ([_]usize{ 0, 1, 3 }) |count| for ([_]bool{ false, true }) |archived| {
        for (0..count + 4) |start| for (std.enums.values(CursorProbe)) |probe| {
            const wants_row = probe == .click_first_row or probe == .click_last_row;
            if (wants_row and count == 0) continue;
            if (archived and (start == count + 3 or probe == .vanish)) continue;
            if (start == count + 3 and count == 0 and probe == .vanish) continue;
            var active: [4]Listed = undefined;
            for (refs[0..count], 0..) |*ref, index| active[index] = session(ref, .{ .idle = ago(index + 1) }, .{ .label = "chat" });
            active[count] = session(&refs[3], .{ .idle = ago(9) }, .{ .label = "extra" });
            var state = try opened(if (archived) &.{} else active[0 .. count + @intFromBool(start == count + 3)]);
            defer testRelease(&state);
            if (archived) {
                try serveWindow(&state, archived_host[0..count], try step(&state, .{ .clicked = .{ .target = .archived } }));
            }
            _ = try press(&state, .first);
            var vanished: ?Reference = null;
            if (start == count + 3) {
                _ = try clickRow(&state, refs[3]);
                _ = try refresh(&state, .full, testToken(2), active[0..count]);
                vanished = refs[3];
            } else {
                if (start == count + 2) _ = try press(&state, .last) else for (0..start) |_| _ = try press(&state, .next);
            }
            var domain: [7]Selection = undefined;
            domain[0] = .new_session;
            domain[1] = if (archived) .archived else .sessions;
            for (state.order.items, 0..) |row, index| domain[index + 2] = .{ .session = state.rows.items[row].reference };
            domain[count + 2] = .settings;
            const domain_len = count + 3;
            const before = state.cursor.selected;
            if (start != count + 3) try std.testing.expectEqual(domain[start], before) else try std.testing.expectEqual(Selection.none, before);
            if (probe == .vanish and vanished == null and before == .session) {
                vanished = before.session;
                var kept: [4]Listed = undefined;
                var kept_len: usize = 0;
                for (active[0..count]) |row| if (!std.mem.eql(u8, &row.reference, &vanished.?)) {
                    kept[kept_len] = row;
                    kept_len += 1;
                };
                _ = try refresh(&state, .full, testToken(2), kept[0..kept_len]);
            } else if (probe == .vanish and vanished != null) continue;
            const expected = cursorExpected(before, domain[0..domain_len], domain[1], probe, vanished);
            _ = switch (probe) {
                .first => try press(&state, .first),
                .last => try press(&state, .last),
                .next => try press(&state, .next),
                .previous => try press(&state, .previous),
                .left => try step(&state, .{ .input = .{ .key = .left } }),
                .right => try press(&state, .open_session),
                .click_first_row => try clickRow(&state, domain[2].session),
                .click_last_row => try clickRow(&state, domain[domain_len - 2].session),
                .click_gone => try clickRow(&state, "gonegn".*),
                .click_new => try step(&state, .{ .clicked = .{ .target = .new_session } }),
                .click_sessions => try step(&state, .{ .clicked = .{ .target = .sessions } }),
                .click_archived => try step(&state, .{ .clicked = .{ .target = .archived } }),
                .vanish => Effects{},
                .leave_conversation => try step(&state, .{ .conversation = null }),
            };
            try std.testing.expectEqual(expected, state.cursor.selected);
            const named_at: ?usize = if (expected == .session) for (domain[2 .. domain_len - 1], 0..) |entry, index| {
                if (std.meta.eql(entry, expected)) break index;
            } else null else null;
            try std.testing.expectEqual(named_at, Lines.named(&state));
        };
    };
    const Leave = struct { rows: []const Listed, to: ?[6]u8, from: ?[6]u8, expect: Selection };
    const empties = [_]Listed{
        session("empty1", .{ .idle = ago(1) }, .{ .first = null, .label = "First empty" }),
        session("empty2", .{ .idle = ago(2) }, .{ .first = null, .label = "Second empty" }),
        session("filled", .{ .idle = ago(3) }, .{ .label = "Admitted" }),
    };
    for ([_]Leave{
        .{ .rows = &empties, .to = null, .from = "empty1".*, .expect = .{ .session = "filled".* } },
        .{ .rows = &empties, .to = "empty2".*, .from = "empty1".*, .expect = .{ .session = "empty2".* } },
        .{ .rows = &empties, .to = null, .from = "filled".*, .expect = .{ .session = "filled".* } },
        .{ .rows = empties[0..2], .to = null, .from = "empty1".*, .expect = .new_session },
        .{ .rows = &empties, .to = null, .from = null, .expect = .settings },
    }) |leave| {
        var state = try opened(leave.rows);
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = "empty1".* });
        if (leave.from) |reference| _ = try step(&state, .{ .open = reference }) else _ = try press(&state, .last);
        _ = try step(&state, .{ .conversation = leave.to });
        try std.testing.expectEqual(leave.expect, state.cursor.selected);
    }
}

test "one click on a row opens it, under Enter's rules" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    try expectEffects(&.{ .{ .open = .{ .reference = "b2c3d4".* } }, .{ .list_models = .list } }, try clickRow(&state, "b2c3d4".*));
    try expectSelected(&state, "b2c3d4");
    state.upgrade.run = .checking;
    try expectEffects(&.{}, try clickRow(&state, "g7h8j9".*));
    try expectSelected(&state, "g7h8j9");
}

test "a click that names a Session gone from the list since it was drawn changes nothing" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    const selected = state.cursor.selected.session;
    try expectEffects(&.{}, try clickRow(&state, "n0n0n0".*));
    try expectSelected(&state, &selected);
}

test "an opening walk shows chats as they arrive and ends as the same walk shown once" {
    var refs: [20 * max_page_rows]Reference = undefined;
    var rows: [refs.len]Listed = undefined;
    for (&rows, &refs, 0..) |*row, *ref, at| {
        _ = try std.fmt.bufPrint(ref, "c{d:0>5}", .{at});
        row.* = session(ref, .{ .idle = ago(at + 1) }, .{ .read_version = testToken(1) });
    }
    rows[2].creator = refs[20];
    rows[3].creator = refs[2];

    for ([_]?usize{ null, 5 }) |picked| {
        var shown = try testState();
        defer testRelease(&shown);
        var once = try testState();
        defer testRelease(&once);
        _ = try testWalk(&shown);
        _ = try testWalk(&once);
        _ = try step(&once, .{ .list = .{ .page = .{ .rows = &rows, .answer = .{ .delta = .full, .since = testToken(1) } } } });

        const visible_after = [_]usize{ 6, 14, 14 } ++ @as([4]usize, @splat(32)) ++ @as([8]usize, @splat(64)) ++ @as([4]usize, @splat(128));
        var at: usize = 0;
        while (at < rows.len) : (at += max_page_rows) {
            const end = at + max_page_rows;
            const page: Page = .{ .rows = rows[at..end], .answer = if (end == rows.len) .{ .delta = .full, .since = testToken(1) } else null };
            const effects = try step(&shown, .{ .list = .{ .page = page } });
            if (end == rows.len) break;
            try std.testing.expectEqual(visible_after[at / max_page_rows], shown.order.items.len);
            try std.testing.expectEqual(@as(usize, 0), shown.arrivals.items.len);
            try std.testing.expect(!shown.listedOnce());
            if (at == 0) {
                try std.testing.expect(hasEffect(effects, .read_first_lines));
                try std.testing.expect(shown.find(refs[2]) == null and shown.find(refs[3]) == null);
                const text = try screenText(&shown, 46, 30, .{});
                defer std.testing.allocator.free(text);
                try std.testing.expect(std.mem.indexOf(u8, text, "Loading older chats") != null);
                if (picked) |row| selectCursor(&shown, .{ .row = refs[row] });
            }
            if (end >= 32) try std.testing.expect(shown.find(refs[3]) != null);
        }
        if (picked) |row| selectCursor(&once, .{ .row = refs[row] });

        try std.testing.expect(shown.listedOnce());
        try std.testing.expectEqual(rows.len, shown.order.items.len);
        for (shown.order.items, once.order.items) |left, right| {
            try std.testing.expectEqualStrings(&once.rows.items[right].reference, &shown.rows.items[left].reference);
            try std.testing.expectEqual(once.nodes.items[right].depth, shown.nodes.items[left].depth);
        }
        try std.testing.expectEqualDeep(once.cursor.selected, shown.cursor.selected);
        try std.testing.expectEqualDeep(once.summary, shown.summary);
        try std.testing.expectEqual(once.older, shown.older);
        try std.testing.expectEqual(once.newer, shown.newer);
        const text = try screenText(&shown, 46, 30, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "Loading older chats") == null);
    }
}

test "an opening walk holds an open child back until its creator arrives, whichever is read first" {
    var rows: [2 * max_page_rows]Listed = undefined;
    for (&rows, 0..) |*row, at| row.* = session(&.{ 'd', 'd', 'd', 'd', '0' + @as(u8, @intCast(at / 10)), '0' + @as(u8, @intCast(at % 10)) }, .{ .idle = ago(at + 1) }, .{ .read_version = testToken(1) });
    const child = rows[0].reference;
    rows[0].creator = rows[max_page_rows].reference;
    rows[1].creator = child;
    const observed: Observed = .{ .read_version = testToken(3), .reference = child, .work = fixtureWork(.{ .state = .{ .working = ago(0) } }), .opening = false };
    for ([_]bool{ false, true }) |observed_first| {
        var state = try testState();
        defer testRelease(&state);
        _ = try testWalk(&state);
        _ = try step(&state, .{ .conversation = child });
        if (observed_first) _ = try step(&state, .{ .observed = observed });
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..max_page_rows], .answer = null } } });
        if (!observed_first) _ = try step(&state, .{ .observed = observed });
        try std.testing.expectEqual(max_page_rows - 2, state.order.items.len);
        try std.testing.expect(position(&state, child) == null and position(&state, rows[1].reference) == null);
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[max_page_rows..], .answer = null } } });
        try std.testing.expectEqual(rows.len, state.order.items.len);
        try std.testing.expectEqual(1, state.nodes.items[state.order.items[position(&state, child).?]].depth);
        try std.testing.expectEqualDeep(observed.work.state, state.find(child).?.state);
    }
}

test "an opening walk leaves the Archived window's chats as that window read them" {
    var rows: [2 * max_page_rows]Listed = undefined;
    for (&rows, 0..) |*row, at| row.* = session(&.{ 'f', 'f', 'f', 'f', '0' + @as(u8, @intCast(at / 10)), '0' + @as(u8, @intCast(at % 10)) }, .{ .idle = ago(at + 1) }, .{ .read_version = testToken(1) });
    var archived = session("arch01", .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .{ .label = "Kept archived", .archive_state = .archived, .archive_seq = 10 });
    archived.creator = "gone01".*;
    var state = try testState();
    defer testRelease(&state);
    _ = try testWalk(&state);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..max_page_rows], .answer = null } } });
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    const read = effects.slice()[0].read_archived;
    _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(1), .rows = &.{archived}, .first = 10, .last = 10, .more_above = false, .more_below = false } } });
    try std.testing.expect(state.find(archived.reference) != null);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[max_page_rows..], .answer = null } } });
    try std.testing.expectEqual(rows.len, state.walk.shown);
    try std.testing.expect(state.find(archived.reference).?.listed);
    try std.testing.expectEqual(1, state.order.items.len);
}

test "stopping or archiving a selection waits until the opening walk has every chat" {
    var rows: [max_page_rows + 1]Listed = undefined;
    for (&rows, 0..) |*row, at| row.* = session(&.{ 'e', 'e', 'e', 'e', 'e', '0' + @as(u8, @intCast(at)) }, .{ .working = ago(at + 1) }, .{ .read_version = testToken(1) });
    rows[0].descendant_count = 1;
    rows[max_page_rows].creator = rows[0].reference;
    for ([_]struct { Action, std.meta.Tag(Effect) }{ .{ .bulk_stop, .stop }, .{ .bulk_archive, .archive } }) |case| for ([_]bool{ false, true }) |failed| {
        var state = try testState();
        defer testRelease(&state);
        _ = try testWalk(&state);
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..max_page_rows], .answer = null } } });
        state.cursor.selected = .{ .session = rows[0].reference };
        _ = try press(&state, .toggle_row);
        if (failed) _ = try step(&state, .{ .list = .failed });
        const early = try press(&state, case[0]);
        try std.testing.expect(!hasEffect(early, case[1]));
        try std.testing.expect(std.mem.indexOf(u8, state.notice.?.text(), "Still loading chats") != null);
        try std.testing.expect(state.marked(rows[0].reference));
        if (failed) _ = try refresh(&state, .full, testToken(1), &rows) else _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[max_page_rows..], .answer = .{ .delta = .full, .since = testToken(1) } } } });
        _ = try press(&state, .collapse_tree);
        const target = switch ((try press(&state, case[0])).slice()[0]) {
            .stop => |issued| issued.target,
            .archive => |issued| issued.target.reference,
            else => return error.UnexpectedEffect,
        };
        try std.testing.expectEqualStrings(&rows[max_page_rows].reference, &target);
    };
}

test "an opening walk drops no chat it has shown: past the row window it waits for the last page" {
    const rows = try std.testing.allocator.alloc(Listed, 2 * max_rows + max_page_rows);
    defer std.testing.allocator.free(rows);
    for (rows, 0..) |*row, at| {
        var ref: Reference = undefined;
        _ = try std.fmt.bufPrint(&ref, "g{d:0>5}", .{at});
        row.* = session(&ref, .{ .idle = ago(at + 1) }, .{ .read_version = testToken(1) });
    }
    const pinned = &rows[max_rows + 1];
    pinned.pin_order = 3;
    var state = try testState();
    defer testRelease(&state);
    _ = try testWalk(&state);
    var at: usize = 0;
    while (at < 2 * max_rows) : (at += max_page_rows) {
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[at..][0..max_page_rows], .answer = null } } });
        if (at + max_page_rows < max_rows) continue;
        try std.testing.expectEqual(max_rows, state.order.items.len);
        try std.testing.expect(state.find(rows[max_rows - 1].reference) != null and state.find(pinned.reference) == null);
    }
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[at..], .answer = .{ .delta = .full, .since = testToken(1) } } } });
    try std.testing.expect(state.find(rows[max_rows - 1].reference) == null and state.find(pinned.reference) != null);
}

test "pinning and unpinning a selection work while the opening walk loads" {
    for ([_]bool{ false, true }) |pinned| {
        var rows: [max_page_rows]Listed = undefined;
        for (&rows, 0..) |*row, at| row.* = session(&.{ 'h', 'h', 'h', 'h', 'h', '0' + @as(u8, @intCast(at)) }, .{ .idle = ago(at + 1) }, .{ .pin_order = if (pinned) at + 1 else null, .read_version = testToken(1) });
        var state = try testState();
        defer testRelease(&state);
        _ = try testWalk(&state);
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &rows, .answer = null } } });
        state.cursor.selected = .{ .session = rows[0].reference };
        _ = try press(&state, .toggle_row);
        _ = try expectCommand(.pin, .{ .reference = rows[0].reference, .pinned = !pinned }, try press(&state, .bulk_pin));
    }
}

test "chats shown by an opening walk that fails or loses its Host stay stale until a walk that omits them drops them" {
    var rows: [max_page_rows + 1]Listed = undefined;
    for (&rows, 0..) |*row, at| row.* = session(&.{ 'b', 'b', 'b', 'b', 'b', '0' + @as(u8, @intCast(at)) }, .{ .idle = ago(at + 1) }, .{ .label = "kept", .read_version = testToken(1) });
    for ([_]bool{ false, true }) |host_changed| {
        var state = try testState();
        defer testRelease(&state);
        _ = try testWalk(&state);
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..max_page_rows], .answer = null } } });
        const revision = state.presentation_revision;
        if (host_changed) {
            var effects: Effects = .{};
            _ = state.walked(.host_changed, &effects);
        } else _ = try step(&state, .{ .list = .failed });
        try std.testing.expect(state.presentation_revision != revision);
        try std.testing.expect(state.walk.stale and !state.listedOnce());
        try std.testing.expectEqual(max_page_rows, state.order.items.len);
        if (host_changed) _ = try step(&state, .{ .list = .failed });
        _ = try refresh(&state, .full, testToken(2), rows[1..]);
        try std.testing.expectEqual(max_page_rows, state.order.items.len);
        try std.testing.expect(state.find(rows[0].reference) == null and !state.walk.stale);
    }
}

test "SUI-130 Active roster walks commit one complete listing at a time" {
    try activeRosterPaging();
    try activeRosterDuplicates();
    try activeRosterRetry();
    try activeRosterFullFallback();
}

fn fillRoster(rows: []Listed) !void {
    for (rows, 0..) |*row, i| {
        var ref: Reference = undefined;
        _ = try std.fmt.bufPrint(&ref, "r{d:0>5}", .{i});
        row.* = session(&ref, .{ .idle = ago(i + 1) }, .{});
    }
}

fn workingUpdate(gpa: Allocator, state: *State, ref: Reference, token: Token) !void {
    _ = try testWalk(state);
    const update = session(&ref, .{ .working = ago(0) }, .{ .read_version = token });
    _ = try stepWithAllocator(gpa, state, .{ .list = .{ .page = .{
        .rows = &.{update},
        .answer = .{ .delta = .changed, .since = token },
    } } });
    try std.testing.expect(state.find(ref).?.state == .working);
}

test "a shrinking and regrowing roster keeps the selected chat and updates it without allocating" {
    var rows: [20 * max_page_rows]Listed = undefined;
    try fillRoster(&rows);
    var state = try opened(&rows);
    defer testRelease(&state);
    const picked = rows[1].reference;
    _ = try step(&state, .{ .open = picked });
    var empty: [0]u8 = .{};
    var fixed: std.heap.FixedBufferAllocator = .init(&empty);
    for ([_]usize{ 2, rows.len, 2 }, 0..) |count, i| {
        _ = try refresh(&state, .full, testToken(2 * i + 2), rows[0..count]);
        try std.testing.expectEqual(count, state.order.items.len);
        try expectSelected(&state, &picked);
        try std.testing.expectEqual(count == rows.len, state.find(rows[rows.len - 1].reference) != null);

        try workingUpdate(fixed.allocator(), &state, picked, testToken(2 * i + 3));
        try expectSelected(&state, &picked);
    }
}

test "active and archived chats can both refresh without allocating when their rows fill the small list" {
    const count = archived_page_rows;
    var rows: [2 * count]Listed = undefined;
    try fillRoster(&rows);
    var state = try opened(rows[0..count]);
    defer testRelease(&state);
    const archived = rows[count..];
    for (archived, 0..) |*row, i| {
        row.archive_state = .archived;
        row.archive_seq = count - i;
    }
    var buffer: [count]Listed = undefined;
    const page = hostPage(archived, .head, &buffer);
    const read = try expectArchivedHead(try step(&state, .{ .clicked = .{ .target = .archived } }));
    _ = try step(&state, .{ .archived = .{ .read = read, .page = page } });
    var empty: [0]u8 = .{};
    var fixed: std.heap.FixedBufferAllocator = .init(&empty);
    try workingUpdate(fixed.allocator(), &state, rows[0].reference, testToken(2));
    var effects: Effects = .{};
    readArchived(&state, &effects, .head);
    const reread = try expectArchivedHead(effects);
    _ = try stepWithAllocator(fixed.allocator(), &state, .{ .archived = .{ .read = reread, .page = page } });
    try expectWindowMatchesHost(&state, archived);
    const added = session("z99999", .{ .idle = ago(0) }, .{});
    _ = try refresh(&state, .changed, testToken(3), &.{added});
    try std.testing.expect(state.find(added.reference) != null);
    try std.testing.expect(state.find(rows[0].reference).?.state == .working);
    for (rows) |row| try std.testing.expect(state.find(row.reference) != null);
}

test "the roster walk owner decides every phase and freshness against every event" {
    const Phase = enum { idle, since_idle, walking, since_walking, discarding };
    const Freshness = enum { never, fresh, stale_never, stale_listed };
    const Happening = enum { request_band, start, rejected_page, discarded, failed, answered, restart, host_changed };
    const ticket: host_link.Ticket = .{ .slot = .target0, .epoch = 7 };
    const known: Token = testToken(3);
    const good: Token = testToken(9);
    for (std.enums.values(Phase)) |phase| for (std.enums.values(Freshness)) |freshness| for (std.enums.values(Happening)) |happening| for ([_]usize{ 0, max_page_rows }) |shown| {
        const listed_before = freshness == .fresh or freshness == .stale_listed;
        const stale_before = freshness == .stale_never or freshness == .stale_listed;
        const since = phase == .since_walking or phase == .since_idle;
        var walk: Walk = .{ .listed = listed_before, .stale = stale_before, .from = if (since) .{ .since = known } else .initial, .shown = shown };
        switch (phase) {
            .idle, .since_idle => {},
            .walking, .since_walking => walk.phase = .{ .walking = .{ .since = phase == .since_walking, .wanted = true, .ticket = ticket } },
            .discarding => walk.phase = .{ .walking = .{ .since = false, .wanted = false, .ticket = ticket } },
        }
        const idle = phase == .idle or phase == .since_idle;
        if (happening != .host_changed and idle != (happening == .start or happening == .request_band)) continue;
        if (happening == .restart and phase != .since_walking) continue;
        if (happening == .discarded and phase != .discarding) continue;
        if (phase == .discarding and (happening == .answered or happening == .rejected_page)) continue;
        errdefer std.debug.print("phase={s} freshness={s} happening={s} shown={d}\n", .{ @tagName(phase), @tagName(freshness), @tagName(happening), shown });

        const effect = walk.apply(switch (happening) {
            .request_band => .request_band,
            .start => .{ .start = ticket },
            .rejected_page => .page_rejected,
            .discarded => .discarded,
            .failed => .failed,
            .answered => .{ .answered = good },
            .restart => .restart,
            .host_changed => .host_changed,
        });

        const Ended = @FieldType(WalkEffect, "ended");
        var started: ?ListRequest = null;
        var ended: Ended = null;
        var walking = !idle;
        var wanted = phase != .discarding;
        var stale = stale_before;
        var listed = listed_before;
        var token: ?Token = if (since) known else null;
        switch (happening) {
            .request_band => token = null,
            .start => started = .{ .since = token, .archive = .active },
            .rejected_page, .discarded, .failed => {
                walking = false;
                if (happening != .discarded) stale = true;
                if (happening == .rejected_page) token = null;
                ended = .{ .ticket = ticket, .read = false };
            },
            .answered => {
                walking = false;
                ended = .{ .ticket = ticket, .read = true };
                stale = false;
                listed = true;
                token = good;
            },
            .restart => started = .{ .since = null, .archive = .active },
            .host_changed => {
                token = null;
                if (walking) wanted = false;
                stale = stale or shown != 0;
            },
        }
        try std.testing.expectEqual(started, effect.start);
        try std.testing.expectEqual(ended, effect.ended);
        try std.testing.expectEqual(stale and !stale_before, effect.became_stale);
        try std.testing.expectEqual(walking or happening == .start, walk.phase == .walking);
        if (walk.phase == .walking) try std.testing.expectEqual(wanted, walk.phase.walking.wanted);
        try std.testing.expectEqual(stale, walk.stale);
        try std.testing.expectEqual(listed, walk.listed);
        try std.testing.expectEqual(happening == .request_band, walk.from == .page);
        try std.testing.expectEqualDeep(token, walk.token());
    };
}

fn expectEachOnce(state: *const State, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, Lines.count(state));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (expected) |ref| {
        var seen: usize = 0;
        for (0..Lines.count(state)) |at| {
            const line = (try Lines.at(arena.allocator(), state, at, 80, .{}, 0)).?;
            if (line.target) |target| if (target == .open and std.mem.eql(u8, ref, &target.open)) {
                seen += 1;
            };
        }
        try std.testing.expectEqual(@as(usize, 1), seen);
    }
}

fn activeRosterPaging() !void {
    const a = session("aaaaaa", .{ .working = ago(10) }, .{ .label = "A" });
    const b = session("bbbbbb", .{ .working = ago(20) }, .{ .label = "B" });
    const c = session("cccccc", .{ .working = ago(30) }, .{ .label = "C" });
    var state = try opened(&.{ a, b, c });
    defer testRelease(&state);
    try std.testing.expectEqual(testToken(1), state.walk.token().?);

    _ = try refresh(&state, .changed, testToken(2), &.{ session("bbbbbb", .{ .finished = ago(0) }, .{ .label = "B" }), session("dddddd", .{ .pending = ago(0) }, .{ .label = "D" }) });
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb", "cccccc", "dddddd" });
    try std.testing.expect(state.find("bbbbbb".*).?.state == .finished);
    try std.testing.expectEqual(testToken(2), state.walk.token().?);

    var nine: [9]Listed = undefined;
    for (&nine, 0..) |*row, n| row.* = session(&[6]u8{ 'e', 'e', 'e', 'e', 'e', '0' + @as(u8, @intCast(n)) }, .{ .idle = ago(n) }, .{ .label = "E" });
    var asked = try tickPast(&state, state.now_ms + list_interval_ms);
    try expectEffects(&.{.{ .list = .{ .since = testToken(2), .archive = .active } }}, asked);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = nine[0..8], .answer = null } } });
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb", "cccccc", "dddddd" });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{ a, b, c, nine[0] }, .restarts = true, .answer = null } } });
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb", "cccccc", "dddddd" });
    const restart = try step(&state, .{ .list = .{ .page = .{ .rows = &.{nine[8]}, .answer = .{ .delta = .full, .since = testToken(6) } } } });
    try expectEffects(&.{.{ .list = .{ .since = null, .archive = .active } }}, restart);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{ a, b, c, nine[0], nine[8] }, .answer = .{ .delta = .full, .since = testToken(6) } } } });
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb", "cccccc", "eeeee0", "eeeee8" });
    try std.testing.expectEqual(testToken(6), state.walk.token().?);

    asked = try tickPast(&state, state.now_ms + list_interval_ms);
    try expectEffects(&.{.{ .list = .{ .since = testToken(6), .archive = .active } }}, asked);
    _ = try respond(&state, .not_modified, testToken(6), &.{});
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb", "cccccc", "eeeee0", "eeeee8" });

    _ = try refresh(&state, .full, testToken(7), &.{ session("aaaaaa", a.state, .{ .label = "A", .read_version = testToken(6) }), b, session("aaaaaa", .{ .finished = ago(0) }, .{ .label = "A", .read_version = testToken(7) }) });
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb" });
    try std.testing.expect(state.find("aaaaaa".*).?.state == .finished);
}

fn activeRosterDuplicates() !void {
    const a = session("aaaaaa", .{ .working = ago(10) }, .{ .label = "A" });
    const b = session("bbbbbb", .{ .working = ago(20) }, .{ .label = "B" });
    const c = session("cccccc", .{ .working = ago(30) }, .{ .label = "C" });
    var state = try opened(&.{ b, c, a, session("bbbbbb", .{ .finished = ago(0) }, .{ .label = "B", .read_version = testToken(2) }) });
    defer testRelease(&state);
    try expectEachOnce(&state, &.{ "aaaaaa", "bbbbbb", "cccccc" });
    try std.testing.expect(state.find("bbbbbb".*).?.state == .finished);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const at = lineOfReference(&state, "cccccc".*) orelse return error.MissingRosterRow;
    const drawn = (try Lines.at(arena.allocator(), &state, at, 80, .{}, 0)).?;
    try std.testing.expect(for (drawn.segments) |segment| {
        if (std.mem.eql(u8, segment.text, "C")) break true;
    } else false);
    for (0..3) |_| {
        if (std.mem.eql(u8, &state.cursor.selected.session, "cccccc")) break;
        _ = try press(&state, .next);
    }
    try expectSelected(&state, "cccccc");
    _ = try expectCommand(.stop, "cccccc".*, try press(&state, .stop));

    var rows: [10]Listed = undefined;
    for (&rows, 0..) |*row, n| row.* = session(&[6]u8{ 'r', 'r', 'r', 'r', 'r', '0' + @as(u8, @intCast(n)) }, .{ .idle = ago(n) }, .{ .label = "R" });
    try expectEffects(&.{.{ .list = .{ .since = testToken(1), .archive = .active } }}, try tickPast(&state, state.now_ms + list_interval_ms));
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..8], .answer = null } } });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..8], .answer = null } } });
    const restart = try step(&state, .{ .list = .{ .page = .{ .rows = rows[8..], .answer = .{ .delta = .full, .since = testToken(2) } } } });
    try expectEffects(&.{.{ .list = .{ .since = null, .archive = .active } }}, restart);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..8], .answer = null } } });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[8..], .answer = .{ .delta = .full, .since = testToken(2) } } } });
    try expectEachOnce(&state, &.{ "rrrrr0", "rrrrr1", "rrrrr2", "rrrrr3", "rrrrr4", "rrrrr5", "rrrrr6", "rrrrr7", "rrrrr8", "rrrrr9" });
    for (&rows) |*row| try std.testing.expectEqual(row.state, state.find(row.reference).?.state);
}

test "the open chat joins host_link's interest: a poll owes it a read, answered by its scan" {
    const ref = "c4h4t4".*;
    {
        var idle: State = undefined;
        try testInit(&idle, .{ .home = "/home/d" });
        defer testRelease(&idle);
        _ = try step(&idle, .{ .conversation = ref });
        _ = try step(&idle, .{ .tick = test_now_s * 1000 });
        try std.testing.expectEqual(ChatReads.own, idle.chatReads());
    }
    var state = try testState();
    defer testRelease(&state);
    const start = state.now_ms;
    _ = try step(&state, .{ .tick = start });
    try std.testing.expectEqual(ChatReads.own, state.chatReads());
    try std.testing.expect(state.takeChatRead() == null);
    _ = try step(&state, .{ .conversation = ref });
    _ = try step(&state, .{ .tick = start });
    try std.testing.expectEqual(ChatReads.owed, state.chatReads());
    const owed = state.takeChatRead().?;
    _ = try step(&state, .{ .tick = start + 100 });
    try std.testing.expectEqual(ChatReads.linked, state.chatReads());
    _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .chat_read = .{ .ticket = owed.ticket, .read = true } } } });
    _ = try step(&state, .{ .tick = start + 200 });
    try std.testing.expectEqual(ChatReads.linked, state.chatReads());
    _ = try step(&state, .{ .tick = start + 250 });
    try std.testing.expectEqual(ChatReads.owed, state.chatReads());
    const next = state.takeChatRead().?;
    _ = try step(&state, .{ .conversation = null });
    _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .chat_read = .{ .ticket = next.ticket, .read = false } } } });
    for (0..4) |at| {
        _ = try step(&state, .{ .tick = start + 500 + at * 1000 });
        try std.testing.expectEqual(ChatReads.own, state.chatReads());
        try std.testing.expect(state.takeChatRead() == null);
    }
    _ = try step(&state, .{ .conversation = ref });
    try std.testing.expectEqual(ChatReads.owed, state.chatReads());
    const first = state.chat_owed.?.ticket;
    _ = try step(&state, .{ .conversation = "d5e5f5".* });
    try std.testing.expectEqual(ChatReads.owed, state.chatReads());
    try std.testing.expectEqualStrings("d5e5f5", &state.owedRead().?.chat);
    _ = try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .chat_read = .{ .ticket = first, .read = true } } } });
    try std.testing.expectEqual(ChatReads.owed, state.chatReads());
    for ([_]bool{ false, true }) |ticked| for ([_]bool{ false, true }) |answered| {
        const taken = state.takeChatRead() orelse blk: {
            _ = try step(&state, .{ .tick = state.now_ms + 250 });
            break :blk state.takeChatRead().?;
        };
        _ = try step(&state, .{ .conversation = null });
        if (answered) _ = try step(&state, .{ .conversed = .{ .reference = "d5e5f5".*, .work = .working, .input = .{ .chat_read = .{ .ticket = taken.ticket, .read = false } } } });
        if (ticked) _ = try step(&state, .{ .tick = state.now_ms });
        _ = try step(&state, .{ .conversation = "d5e5f5".* });
        try std.testing.expectEqual(ChatReads.owed, state.chatReads());
        _ = try step(&state, .{ .conversed = .{ .reference = "d5e5f5".*, .work = .working, .input = .{ .chat_read = .{ .ticket = taken.ticket, .read = true } } } });
        try std.testing.expectEqual(ChatReads.owed, state.chatReads());
    };
    _ = try step(&state, .leave);
    try std.testing.expectEqual(ChatReads.own, state.chatReads());
    try std.testing.expect(state.takeChatRead() == null);
}

test "the overview says when it next needs a tick" {
    var state = try testState();
    defer testRelease(&state);
    const start = test_now_s * 1000;
    try std.testing.expectEqual(start + list_interval_ms, state.facts_due_ms);
    try std.testing.expectEqual(@as(?u64, start + list_interval_ms), state.wakeAt());
    const quota = failedRow("q1q1q1", 60, "provider_quota", test_now_s + 300);
    _ = try respond(&state, .full, testToken(1), &.{ retryRow("r1r1r1", "provider_temporary_http_429", 12), quota });
    try std.testing.expectEqual(@as(?u64, start + list_interval_ms), state.wakeAt());
    const polled = try step(&state, .{ .tick = start + list_interval_ms });
    try std.testing.expect(hasEffect(polled, .read_host) and hasEffect(polled, .list));
    try std.testing.expectEqual(start + 2 * list_interval_ms, state.facts_due_ms);
    _ = try step(&state, .{ .list = .failed });
    try std.testing.expectEqual(@as(?u64, start + 2 * list_interval_ms), state.wakeAt());
    try std.testing.expectEqual(@as(?u64, start + 12_000), state.ownWakeAt());
    _ = try step(&state, .{ .tick = start + 12_000 });
    try std.testing.expect(state.find("r1r1r1".*).?.state == .pending);
    try std.testing.expectEqual(@as(?u64, (test_now_s + 300) * 1000), state.ownWakeAt());
    _ = try testWalk(&state);
    _ = try respond(&state, .full, testToken(2), &.{failedRow("q1q1q1", 60, "provider_quota", std.math.maxInt(i64))});
    try std.testing.expectEqual(@as(?u64, @min(testLinkDue(&state), state.facts_due_ms)), state.wakeAt());
}

fn activeRosterRetry() !void {
    var state = try testState();
    defer testRelease(&state);
    const start = test_now_s * 1000;
    try expectEffects(&.{}, try tickPast(&state, start + 2 * list_interval_ms));
    try std.testing.expect(hasEffect(try respond(&state, .full, testToken(1), &mixed), .list));
    try std.testing.expectEqual(@as(?Token, testToken(1)), state.walk.token());
    try expectEffects(&.{}, try tickPast(&state, start + 2 * list_interval_ms + 500));
    try expectEffects(&.{.{ .read_host = some_ticket }}, try step(&state, .{ .list = .failed }));
    try std.testing.expect(hasEffect(try testWalk(&state), .list));
    try std.testing.expectEqual(@as(?Token, testToken(1)), state.walk.token());
    try expectEffects(&.{.{ .read_host = some_ticket }}, try step(&state, .{ .list = .failed }));
    try expectScreenLine(&state, 0, tab_row_80);
    var screen = try Frame.of(&state, 80, 24, .{}, 0);
    defer screen.deinit();
    try expectScreenLine(&state, 1, " ◌ Trace Host shutdown order                                                now");
    try std.testing.expectEqual(Colour.quiet, screen.styleAt(1, 1).?.colour);
    _ = try refresh(&state, .not_modified, testToken(1), &.{});
    try expectScreenLine(&state, 0, tab_row_80);
}

fn projectionCase7() !void {
    var state = try opened(&mixed);
    defer testRelease(&state);
    try std.testing.expect(state.find("c3d4e5".*).?.state == .retrying);
    _ = try step(&state, .{ .tick = (test_now_s + 12) * 1000 });
    const row = state.find("c3d4e5".*).?;
    try std.testing.expectEqual(WorkState{ .pending = .{ .since = test_now_s + 12 } }, row.state);
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, " ◌ Audit permission paths") != null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(std.mem.endsWith(u8, try segmentText(arena.allocator(), try rowOf(arena.allocator(), &state, "Audit permission paths", 80, .{})), "now "));
}

fn failedRow(ref: *const [6]u8, seconds_ago: u64, code: []const u8, resets_at: ?u64) Listed {
    return session(ref, .{ .failed = .{ .since = test_now_s - seconds_ago, .code = bounded(session_work.max_code_bytes, code), .resets_at = resets_at } }, .{ .label = "Ask the model" });
}

fn retryRow(ref: *const [6]u8, cause: []const u8, due_in_s: u64) Listed {
    return session(ref, .{ .retrying = .{ .since = test_now_s - 5, .due_at_ms = (test_now_s + due_in_s) * 1000, .cause = bounded(session_work.max_code_bytes, cause), .attempt = 1 } }, .{ .label = "Ask the model again" });
}

fn bandOf(rows: []const Listed, login_at: ?u64) !?Band {
    var state = try opened(rows);
    defer testRelease(&state);
    state.login_at = login_at;
    return band(&state);
}

test "provider bands derive from the same conversation work as rows" {
    const ref = "aaaaaa".*;
    for ([_]Listed{ retryRow(&ref, "provider_temporary_http_429", 10), failedRow(&ref, 10, "provider_quota", test_now_s + 60) }) |listed| {
        var state = try opened(&.{listed});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        try std.testing.expect(band(&state) != null);
        var revision: u64 = 1;
        for ([_]WorkState{ .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .{ .finished = ago(0) } }) |settled| {
            revision += 1;
            _ = try step(&state, .{ .observed = .{ .read_version = testToken(revision), .reference = ref, .work = fixtureWork(.{ .state = settled }), .opening = false } });
            try std.testing.expectEqual(@as(?Band, null), band(&state));
            try std.testing.expectEqual(@as(?u64, null), state.ownWakeAt());
        }
        for ([_][]const u8{ "provider_quota", "provider_http_401" }) |code| {
            const failed = failedRow(&ref, 0, code, test_now_s + 120);
            revision += 1;
            _ = try step(&state, .{ .observed = .{ .read_version = testToken(revision), .reference = ref, .work = fixtureWork(.{ .state = failed.state }), .opening = false } });
            try std.testing.expect(band(&state) != null);
            try std.testing.expectEqual(@as(?u64, (test_now_s + 120) * 1000), state.ownWakeAt());
        }
        _ = try step(&state, .{ .conversation = null });
        try std.testing.expect(band(&state) != null);
    }
}

fn projectionCase3() !void {
    const ref = "aaaaaa".*;
    for ([_]u64{ 0, 2 }) |occupied| for ([_]bool{ false, true }) |activity| for ([_]bool{ false, true }) |started| {
        if (occupied == 2 and started) continue;
        const retry = retryRow(&ref, "provider_temporary_http_429", 5);
        var state = try opened(&.{ retry, session("bbbbbb", .{ .finished = ago(10) }, .{}) });
        defer testRelease(&state);
        _ = try step(&state, .{ .host = .{ .instance = testToken(0).instance, .started_at = test_now_s, .slots = 2, .slots_in_use = occupied } });
        _ = try step(&state, .{ .conversation = ref });
        _ = try step(&state, .{ .tick = (test_now_s + 5) * 1000 });
        try std.testing.expectEqual(Kind.pending, classOf(&state, state.find(ref).?).kind);
        const due = retry.state.asOf(state.now_ms);
        _ = try step(&state, .{ .observed = .{ .read_version = testToken(1), .reference = ref, .work = fixtureWork(.{ .state = due }), .opening = false } });
        _ = try respond(&state, .changed, testToken(1), &.{retry});
        try std.testing.expectEqual(@as(u32, 1), state.summary.counts.queued);
        try std.testing.expectEqual(@as(u32, 0), state.summary.counts.working);
        const served: WorkState = if (started) .{ .working = .{ .since = test_now_s + 5 } } else due;
        if (activity) {
            _ = try step(&state, .{ .observed = .{ .read_version = testToken(2), .reference = ref, .work = fixtureWork(.{ .state = served }), .opening = false } });
        } else {
            _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
            const listed = session(&ref, served, .{});
            _ = try respond(&state, .changed, testToken(2), &.{listed});
        }
        if (started) {
            try std.testing.expectEqual(@as(u32, 1), state.summary.counts.working);
            try std.testing.expectEqualStrings(&ref, &state.rows.items[state.order.items[0]].reference);
        } else {
            try std.testing.expectEqual(@as(u32, 1), state.summary.counts.queued);
            try std.testing.expectEqualStrings("aaaaaa", &state.rows.items[state.order.items[0]].reference);
        }
        _ = try step(&state, .{ .conversation = null });
        try std.testing.expectEqual(if (started) Kind.working else Kind.pending, classOf(&state, state.find(ref).?).kind);
    };
}

test "the band derives provider trouble from rows, in priority order" {
    const done = session("ffffff", .{ .finished = ago(600) }, .{ .label = "Done" });
    for ([_][]const u8{ "provider_http_401", "provider_sign_in_required", "provider_sign_in_refresh_token_expired" }) |code| try std.testing.expectEqual(Band{ .trouble = .sign_in, .provider = pn(.codex) }, (try bandOf(&.{ done, failedRow("aaaaaa", 60, code, null) }, null)).?);
    try std.testing.expectEqual(@as(?Band, null), try bandOf(&.{ session("ffffff", .{ .finished = ago(30) }, .{}), failedRow("aaaaaa", 60, "provider_http_401", null) }, null));
    try std.testing.expectEqual(@as(?Band, null), try bandOf(&.{ done, failedRow("aaaaaa", 60, "provider_http_401", null) }, test_now_s - 30));
    try std.testing.expectEqual(Band{ .trouble = .sign_in, .provider = pn(.codex) }, (try bandOf(&.{ done, failedRow("aaaaaa", 10, "provider_http_401", null) }, test_now_s - 30)).?);
    try std.testing.expectEqual(Band{ .trouble = .api_key, .provider = pn(.codex) }, (try bandOf(&.{ done, failedRow("aaaaaa", 60, failure_class.api_key_rejected, null) }, null)).?);
    try std.testing.expectEqual(Band{ .trouble = .quota, .resets_at = test_now_s + 1200, .provider = pn(.codex) }, (try bandOf(&.{ done, failedRow("aaaaaa", 60, "provider_quota", test_now_s + 1200) }, null)).?);
    try std.testing.expectEqual(Band{ .trouble = .quota, .provider = pn(.codex) }, (try bandOf(&.{ done, failedRow("aaaaaa", 60, "provider_quota", null) }, null)).?);
    try std.testing.expectEqual(@as(?Band, null), try bandOf(&.{ done, failedRow("aaaaaa", 60, "provider_plan", test_now_s) }, null));
    try std.testing.expectEqual(Band{ .trouble = .rate_limit, .sessions = 2 }, (try bandOf(&.{ retryRow("aaaaaa", "provider_temporary_http_429", 10), retryRow("bbbbbb", "provider_temporary_http_429", 20), retryRow("cccccc", "provider_temporary_error", 20) }, null)).?);
    try std.testing.expectEqual(@as(?Band, null), try bandOf(&.{retryRow("aaaaaa", "provider_temporary_error", 10)}, null));
    var state = try opened(&.{retryRow("aaaaaa", "provider_temporary_http_429", 10)});
    defer testRelease(&state);
    state.now_ms = (test_now_s + 10) * 1000;
    try std.testing.expectEqual(@as(?Band, null), band(&state));
    try std.testing.expectEqual(failure_class.Trouble.sign_in, (try bandOf(&.{ failedRow("aaaaaa", 60, "provider_quota", null), failedRow("bbbbbb", 90, "provider_http_401", null), retryRow("cccccc", "provider_temporary_http_429", 10) }, null)).?.trouble);
    try std.testing.expectEqual(failure_class.Trouble.quota, (try bandOf(&.{ failedRow("aaaaaa", 60, "provider_quota", null), retryRow("cccccc", "provider_temporary_http_429", 10) }, null)).?.trouble);
}

test "a quota reset far in the future still draws its band" {
    var state = try opened(&.{failedRow("q1q1q1", 60, "provider_quota", 100_000_000_000_000_000)});
    defer testRelease(&state);
    try expectScreenLine(&state, 0, " Quota used up. Resets in 999d.");
}

test "a quota band adds where its provider raises the limit only when the line holds it whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const usage = "Manage usage: https://chatgpt.com/settings/usage";
    const managed = "Quota used up. " ++ usage;
    const Case = struct { provider: Provider, resets_at: ?u64 = null, width: u16, shown: []const u8 };
    for ([_]Case{
        .{ .provider = pn(.chatgpt), .width = 200, .shown = managed },
        .{ .provider = pn(.chatgpt), .width = managed.len + 2, .shown = managed },
        .{ .provider = pn(.chatgpt), .width = managed.len + 1, .shown = "Quota used up." },
        .{ .provider = pn(.chatgpt), .width = 60, .shown = "Quota used up." },
        .{ .provider = pn(.chatgpt), .width = 40, .shown = "Quota used up." },
        .{ .provider = pn(.chatgpt), .resets_at = test_now_s + 1200, .width = 200, .shown = "Quota used up. Resets in 20m. " ++ usage },
        .{ .provider = pn(.chatgpt), .resets_at = test_now_s + 1200, .width = 60, .shown = "Quota used up. Resets in 20m." },
        .{ .provider = pn(.openai), .resets_at = test_now_s + 59, .width = 200, .shown = "Quota used up. Resets in under a minute." },
        .{ .provider = pn(.codex), .width = 200, .shown = "Quota used up." },
        .{ .provider = pn(.openai), .resets_at = test_now_s + 1200, .width = 200, .shown = "Quota used up. Resets in 20m." },
    }) |case| {
        var state = try opened(&.{session("q1q1q1", .{ .failed = .{ .since = test_now_s - 60, .code = bounded(session_work.max_code_bytes, "provider_quota"), .resets_at = case.resets_at } }, .{ .provider = case.provider })});
        defer testRelease(&state);
        const text = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &state, case.width, .{}));
        try std.testing.expectEqualStrings(case.shown, std.mem.trim(u8, text, " "));
    }
}

test "the overview's rows draw each band" {
    for ([_][]const u8{ "provider_http_401", "provider_quota", "provider_temporary_http_429" }) |cause| {
        var state = try opened(&.{failedRow("aaaaaa", 60, cause, test_now_s + 600)});
        defer testRelease(&state);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const segments = try headerSegments(arena.allocator(), &state, 80, .{});
        if (segments.len == 0) continue;
        const text = try screenText(&state, 80, 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, tab_row_80) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Host stopped") == null);
        try std.testing.expectEqual(Background.band, segments[0].style.background);
    }
}

test "the overview's rows draw an empty Store" {
    var state = try opened(&.{});
    defer testRelease(&state);
    for ([_]u16{ 40, 80, 200 }) |width| {
        const text = try screenText(&state, width, 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.startsWith(u8, text, "   Chats  Archived") and std.mem.indexOf(u8, text, "New chat") == null);
        try std.testing.expectEqualStrings("", footerRight(&state));
        try std.testing.expect(std.mem.indexOf(u8, text, "new Session ·") == null);
    }
}

test "the overview's rows draw twenty mixed rows" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    for ([_]u16{ 80, 200 }) |width| {
        var shown = try Frame.of(&state, width, 60, .{}, 0);
        defer shown.deinit();
        try std.testing.expectEqual(@as(usize, mixed.len + 1), shown.list.len);
        const text = try shown.text();
        defer std.testing.allocator.free(text);
        for (mixed) |row| if (row.label) |label| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, label));
        for (shown.list) |line| {
            const text_ = try segmentText(shown.arena.allocator(), line);
            try std.testing.expect(session_line.cells(text_, .unicode) <= width);
        }
    }
}

test "an ASCII overview spells the dot and ellipsis from glyphs and stands ? in for other glyphs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ascii: Caps = .{ .unicode = false, .depth = .none };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "Indexing · ctrl+r refresh", "Indexing - ctrl+r refresh" },
        .{ "Searching…", "Searching..." },
        .{ "界 ✓", "? ?" },
    };
    for (cases) |case| {
        const shown = try fitted(arena.allocator(), ascii, case[0], 80, .head);
        try std.testing.expectEqualStrings(case[1], shown.bytes);
        try std.testing.expectEqual(case[1].len, shown.cells);
    }
    try std.testing.expectEqualStrings("Search...", (try fitted(arena.allocator(), ascii, "Searching…", 9, .head)).bytes);
}

test "the overview's rows stay ASCII and keep semantic roles without colour" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    _ = try step(&state, .{ .first_line = .{ .reference = "h8q2mz".*, .admission = 4, .line = "résumé the naïve café ☕ notes" } });
    for ([_]u16{ 80, 200 }) |width| {
        var shown = try Frame.of(&state, width, 60, .{ .unicode = false, .depth = .none }, 0);
        defer shown.deinit();
        const text = try shown.text();
        defer std.testing.allocator.free(text);
        for (text) |byte| try std.testing.expect(byte < 0x80 and (byte >= 0x20 or byte == '\n'));
        try std.testing.expect(std.mem.indexOf(u8, text, "r?sum? the na?ve caf? ? notes") != null);
        var direct = try Frame.of(&state, width, 60, .{ .unicode = false }, 0);
        defer direct.deinit();
        try std.testing.expectEqualDeep(direct.list, shown.list);
    }
}

test "the overview's rows fit any screen size" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    for ([_][2]u16{ .{ 0, 0 }, .{ 8, 2 }, .{ 20, 5 }, .{ 40, 10 }, .{ 119, 30 }, .{ 2048, 24 }, .{ 4096, 6 } }) |size| {
        const text = try screenText(&state, size[0], size[1], .{});
        defer std.testing.allocator.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try std.testing.expect(gwidth.gwidth(line, .unicode) <= size[0]);
    }
}

fn repeated(comptime text: []const u8, comptime count: usize) []const u8 {
    comptime {
        var bytes: [text.len * count]u8 = undefined;
        for (0..count) |at| @memcpy(bytes[at * text.len ..][0..text.len], text);
        const result = bytes;
        return &result;
    }
}

test "bidi controls in a title cannot reorder a row" {
    const bidi = "\u{202e}\u{2066}\u{200f}\u{061c}";
    var state = try opened(&.{
        session("k7m2qx", .{ .working = ago(5) }, .{ .label = "Pay " ++ bidi ++ "evil" }),
        session("t7v8w9", .{ .stopped = .{ .since = test_now_s - 30, .cause = .stop } }, .{ .label = "Next", .first = .{ .position = 1, .admission = 2, .sender = "k7m2qx".*, .content = test_first } }),
    });
    defer testRelease(&state);
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Pay ????evil") != null);
    for ([_][]const u8{ "\u{202e}", "\u{2066}", "\u{200f}", "\u{061c}" }) |control| try std.testing.expect(std.mem.indexOf(u8, text, control) == null);
}

test "untrusted text cannot reach the terminal as control bytes" {
    var state = try opened(&.{session("k7m2qx", .{ .working = ago(5) }, .{ .label = "Bell\x07 and \x1b[31mred" })});
    defer testRelease(&state);
    try expectScreenLine(&state, 1, " ◜ Bell? and ?[31mred");
}

test "overview idle rows never fold" {
    var rows: [8]Listed = undefined;
    for (&rows, 0..) |*row, n| row.* = session(&[6]u8{ 'i', 'i', 'i', 'i', 'i', '0' + @as(u8, @intCast(n)) }, .{ .idle = ago(n * 60) }, .{ .label = "Wait for review" });
    var state = try opened(&rows);
    defer testRelease(&state);
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, text, "○ Wait for review"));
    try std.testing.expect(std.mem.indexOf(u8, text, " more") == null);
}

test "numbers group the Indian way" {
    for ([_]struct { u64, []const u8 }{
        .{ 0, "0" },
        .{ 999, "999" },
        .{ 1_000, "1,000" },
        .{ 99_999, "99,999" },
        .{ 1_00_000, "1,00,000" },
        .{ 12_34_567, "12,34,567" },
        .{ 1_00_00_000, "1,00,00,000" },
        .{ std.math.maxInt(u64), "1,84,46,74,40,73,70,95,51,615" },
    }) |case| {
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], grouped(&buffer, case[0]));
    }
}

test "the status bar says the Upgrade at work, else the newest notice, else an Upgrade that holds, else an unconfirmed send" {
    var state = try opened(&.{session("k7m2qx", .{ .working = ago(10) }, .{})});
    defer testRelease(&state);
    var buffer: StatusBuffer = undefined;
    try std.testing.expectEqual(null, statusLine(&state, .{}, &buffer));
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    _ = try step(&state, .{ .unconfirmed = .{ .reference = "k7m2qx".*, .recovery = .{ .saved = .{ .original = .{ .kind = .message, .key = key }, .rejected = false } } } });
    try expectStatus(&state, "! Not confirmed · rui request recover " ++ key, .attention);
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    try expectStatus(&state, "Checking for updates…", .normal);
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });
    try expectStatus(&state, "Preparing Upgrade · no Hosts running · esc cancels", .normal);
    state.say(.attention, "Select a chat first.", .{});
    try expectStatus(&state, "Preparing Upgrade · no Hosts running · esc cancels", .normal);
    _ = try press(&state, .next);
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 60, .patch = 0 }, .restarted = false } }, .outcome = .compatible } } });
    try std.testing.expect(footerNotice(&state) == null);
    try expectStatus(&state, "! Not confirmed · rui request recover " ++ key, .attention);
    _ = try press(&state, .next);
    try expectStatus(&state, "! Not confirmed · rui request recover " ++ key, .attention);
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } } });
    _ = try press(&state, .next);
    try expectStatus(&state, "Rui 0.61.0 installed · restart rui to continue · your draft is kept until you leave", .attention);
    var ascii: StatusBuffer = undefined;
    try std.testing.expectEqualStrings("Rui 0.61.0 installed - restart rui to continue - your draft is kept until you leave", statusLine(&state, .{ .unicode = false }, &ascii).?.say.words);
}

test "SUI-172 the status rows write the sign from the line's tone: an unconfirmed send carries it in no words, the Upgrade that holds draws none" {
    var state = try opened(&.{session("k7m2qx", .{ .working = ago(10) }, .{})});
    defer testRelease(&state);
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    _ = try step(&state, .{ .unconfirmed = .{ .reference = "k7m2qx".*, .recovery = .{ .saved = .{ .original = .{ .kind = .message, .key = key }, .rejected = false } } } });
    var buffer: StatusBuffer = undefined;
    const unconfirmed = statusLine(&state, .{}, &buffer).?;
    try std.testing.expect(unconfirmed.say.tone == .attention);
    try std.testing.expect(!std.mem.startsWith(u8, unconfirmed.say.words, "!"));
    var drawn: [max_status_bytes]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, unconfirmed.drawn(&drawn), state_marks.attention_sign));
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } } });
    const holds = statusLine(&state, .{}, &buffer).?;
    try std.testing.expect(holds.say.tone == .quiet and holds.colour == .attention);
    try std.testing.expect(std.mem.startsWith(u8, holds.drawn(&drawn), "Rui 0.61.0"));
}

test "the status rows above the Footer say the status bar's line" {
    var state = try opened(&.{session("k7m2qx", .{ .working = ago(10) }, .{})});
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    _ = try step(&state, .{ .unconfirmed = .{ .reference = "k7m2qx".*, .recovery = .{ .saved = .{ .original = .{ .kind = .message, .key = key }, .rejected = false } } } });
    const unconfirmed = try segmentText(arena.allocator(), (try noticeSegments(arena.allocator(), &state, 120, .{})).?);
    try std.testing.expect(std.mem.startsWith(u8, unconfirmed, " ! Not confirmed · rui request recover " ++ key));
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });
    const upgrading = try segmentText(arena.allocator(), (try noticeSegments(arena.allocator(), &state, 120, .{ .unicode = false })).?);
    try std.testing.expect(std.mem.startsWith(u8, upgrading, " Preparing Upgrade - no Hosts running - esc cancels"));
}

fn expectStatus(state: *const State, text: []const u8, colour: Colour) !void {
    var buffer: StatusBuffer = undefined;
    const line = statusLine(state, .{}, &buffer).?;
    var drawn: [max_status_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(text, line.drawn(&drawn));
    try std.testing.expectEqual(colour, line.colour);
}

fn segmentText(arena: Allocator, segments: []const Segment) ![]const u8 {
    var texts = try arena.alloc([]const u8, segments.len);
    for (segments, 0..) |segment, n| texts[n] = segment.text;
    return std.mem.concat(arena, u8, texts);
}

test "keyboard pane admission resolves the requested Session once across a delayed refresh" {
    const old = session("aaaaaa", .{ .finished = ago(2) }, .{ .label = "old" });
    const fresh = session("bbbbbb", .{ .finished = ago(1) }, .{ .label = "fresh" });
    const Case = enum { admission, earlier_read, moved, replaced, missing };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var state = try opened(&.{old});
        defer testRelease(&state);
        _ = try press(&state, .new_session);
        if (case == .earlier_read) _ = try testWalk(&state);
        _ = try step(&state, .{ .composer_admitted = fresh.reference });
        _ = try step(&state, .{ .observed = .{ .reference = fresh.reference, .read_version = testToken(2), .work = fixtureWork(.{ .state = .{ .finished = ago(1) } }), .opening = true } });
        _ = try step(&state, .current_chat);
        _ = try step(&state, .{ .input = .{ .key = .left } });
        _ = try press(&state, .open_session);
        switch (case) {
            .admission => {},
            .earlier_read, .missing => _ = try respond(&state, .not_modified, testToken(1), &.{}),
            .moved => _ = try press(&state, .last),
            .replaced => _ = try step(&state, .{ .conversation = old.reference }),
        }
        const before = state.cursor.selected;
        _ = try refresh(&state, .changed, testToken(2), &.{fresh});
        if (case == .admission or case == .earlier_read) {
            try std.testing.expectEqualDeep(Selection{ .session = fresh.reference }, state.cursor.selected);
            try std.testing.expect(hasEffect(try press(&state, .open_session), .focus_chat));
        } else try std.testing.expectEqualDeep(before, state.cursor.selected);
        _ = try press(&state, .last);
        _ = try refresh(&state, .not_modified, testToken(2), &.{});
        try std.testing.expectEqual(Selection.settings, state.cursor.selected);
    }
}

test "keyboard pane entry before the first list follows the current chat unless the cursor moves" {
    const rows = [_]Listed{
        session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" }),
        session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" }),
    };
    for ([_]bool{ false, true }) |moved| {
        var state = try testState();
        defer testRelease(&state);
        state.conversing = rows[1].reference;
        _ = try step(&state, .current_chat);
        if (moved) selectCursor(&state, .{ .view = .active });
        _ = try respond(&state, .full, testToken(1), &rows);
        const expected: Selection = if (moved) .sessions else .{ .session = rows[1].reference };
        try std.testing.expectEqualDeep(expected, state.cursor.selected);
    }
}

test "the keyboard entering the list lands where Down would only when nothing is selected" {
    const rows = [_]Listed{
        session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" }),
        session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" }),
    };
    const Case = struct { rows: []const Listed, before: Selection, after: Selection };
    for ([_]Case{
        .{ .rows = &rows, .before = .none, .after = .{ .session = rows[0].reference } },
        .{ .rows = &.{}, .before = .none, .after = .settings },
        .{ .rows = &rows, .before = .{ .session = rows[1].reference }, .after = .{ .session = rows[1].reference } },
        .{ .rows = &rows, .before = .new_session, .after = .new_session },
        .{ .rows = &rows, .before = .sessions, .after = .sessions },
        .{ .rows = &rows, .before = .settings, .after = .settings },
    }) |case| {
        var state = try opened(case.rows);
        defer testRelease(&state);
        state.cursor.selected = case.before;
        const revision = state.presentation_revision;
        try expectEffects(&.{}, try step(&state, .list_entered));
        try std.testing.expectEqual(case.after, state.cursor.selected);
        try std.testing.expectEqual(!std.meta.eql(case.before, case.after), state.presentation_revision != revision);
    }
}

test "SUI-132 overview removal clears activation and arrows re-enter current rows" {
    const rows = [_]Listed{
        session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" }),
        session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" }),
        session("cccccc", .{ .finished = ago(3) }, .{ .label = "third" }),
    };
    for (0..3) |removed_at| for ([_]Action{ .previous, .next }) |direction| {
        var state = try opened(&rows);
        defer testRelease(&state);
        const removed = rows[removed_at];
        _ = try step(&state, .{ .conversation = removed.reference });
        state.cursor.selected = .{ .session = removed.reference };
        var archived = removed;
        archived.archive_state = .archived;
        archived.archive_seq = 10;
        _ = try refresh(&state, .changed, testToken(2), &.{archived});
        try std.testing.expect(state.cursor.selected == .none);
        try std.testing.expectEqual(null, state.selectedRow());
        try std.testing.expectEqualStrings(&removed.reference, &state.conversing.?);
        try std.testing.expectEqual(null, Lines.highlighted(&state, true));
        var effects = try submit(&state);
        try std.testing.expectEqual(@as(usize, 0), effects.len);
        effects = try press(&state, .open_session);
        try std.testing.expectEqual(@as(usize, 0), effects.len);
        _ = try step(&state, .{ .input = .{ .key = .{ .action = direction } } });
        if (direction == .previous) {
            try std.testing.expect(state.cursor.selected == .sessions);
        } else if (removed_at != 0) {
            try expectSelected(&state, &rows[0].reference);
        } else {
            try expectSelected(&state, &rows[1].reference);
        }
    };

    var removals = try opened(&rows);
    defer testRelease(&removals);
    removals.cursor.selected = .{ .session = rows[1].reference };
    var removed_b = rows[1];
    removed_b.archive_state = .archived;
    removed_b.archive_seq = 13;
    _ = try refresh(&removals, .changed, testToken(2), &.{removed_b});
    var removed_c = rows[2];
    removed_c.archive_state = .archived;
    removed_c.archive_seq = 14;
    _ = try refresh(&removals, .changed, testToken(3), &.{removed_c});
    try std.testing.expect(removals.cursor.selected == .none);
    _ = try press(&removals, .next);
    try expectSelected(&removals, &rows[0].reference);

    var only = try opened(rows[0..1]);
    defer testRelease(&only);
    only.cursor.selected = .{ .session = rows[0].reference };
    _ = try refresh(&only, .full, testToken(2), &.{});
    try std.testing.expect(only.cursor.selected == .none);
    try expectEffects(&.{}, try submit(&only));
    try std.testing.expectEqual(@as(usize, 0), only.request_count);
    _ = try press(&only, .next);
    try std.testing.expect(only.cursor.selected == .settings);

    var preview = try opened(&rows);
    defer testRelease(&preview);
    _ = try step(&preview, .{ .conversation = "aaaaaa".* });
    preview.cursor.selected = .{ .session = rows[0].reference };
    _ = try step(&preview, .{ .input = .{ .key = .{ .action = .next } } });
    try expectSelected(&preview, &rows[1].reference);
    var archived = rows[1];
    archived.archive_state = .archived;
    archived.archive_seq = 11;
    _ = try refresh(&preview, .changed, testToken(2), &.{archived});
    try std.testing.expectEqualStrings("aaaaaa", &preview.conversing.?);

    var views = try opened(&rows);
    defer testRelease(&views);
    archived = rows[1];
    archived.archive_state = .archived;
    archived.archive_seq = 10;
    _ = try refresh(&views, .changed, testToken(2), &.{archived});
    var effects: Effects = .{};
    try changeArchiveView(&views, .archived, &effects);
    const read = effects.slice()[0].read_archived;
    _ = try step(&views, .{ .archived = .{ .read = read, .page = .{ .since = testToken(2), .rows = &.{archived}, .first = archived.archive_seq, .last = archived.archive_seq, .more_above = false, .more_below = false } } });
    try std.testing.expect(views.find(archived.reference) != null);
    try std.testing.expect(views.cursor.selected == .new_session);

    _ = try step(&views, .{ .conversation = rows[0].reference });
    views.cursor.selected = .{ .session = archived.reference };
    try std.testing.expect(views.find(archived.reference).?.listed);
    var newer = rows[0];
    newer.archive_state = .archived;
    newer.archive_seq = 20;
    var reanchor_effects: Effects = .{};
    readArchived(&views, &reanchor_effects, .head);
    const reanchor = reanchor_effects.slice()[0].read_archived;
    try std.testing.expect(reanchor.from == .head);
    _ = try step(&views, .{ .archived = .{ .read = reanchor, .page = .{ .since = testToken(3), .rows = &.{newer}, .first = 20, .last = 20, .more_above = false, .more_below = true } } });
    try std.testing.expectEqualStrings(&archived.reference, &views.cursor.selected.session);
    try std.testing.expect(views.find(archived.reference) != null);

    try std.testing.expectEqual(@as(?u64, 20), archivedBounds(&views).last);
    var middle = session("dddddd", .{ .finished = ago(4) }, .{ .label = "middle archived" });
    middle.archive_state = .archived;
    middle.archive_seq = 14;
    var tail = session("eeeeee", .{ .finished = ago(5) }, .{ .label = "tail archived" });
    tail.archive_state = .archived;
    tail.archive_seq = 11;
    const bounds = archivedBounds(&views);
    try std.testing.expectEqual(@as(?u64, 20), bounds.last);
    var next_page: Effects = .{};
    readArchived(&views, &next_page, .{ .below = bounds.last.? });
    try std.testing.expectEqual(@as(usize, 1), next_page.len);
    try std.testing.expect(next_page.items[0] == .read_archived);
    try std.testing.expect(next_page.items[0].read_archived.from == .below);
    try std.testing.expectEqual(@as(u64, 20), next_page.items[0].read_archived.from.below);
    const below_read = next_page.items[0].read_archived;
    _ = try step(&views, .{ .archived = .{ .read = below_read, .page = .{ .since = testToken(3), .rows = &.{ middle, tail }, .first = 14, .last = 11, .more_above = false, .more_below = false } } });
    try std.testing.expect(views.cursor.selected == .none);
    try std.testing.expectEqualStrings("aaaaaa", &views.conversing.?);
    try expectEffects(&.{}, try submit(&views));
    try expectEffects(&.{}, try press(&views, .open_session));

    var above = try opened(&.{});
    defer testRelease(&above);
    var above_effects: Effects = .{};
    try changeArchiveView(&above, .archived, &above_effects);
    const initial_read = above_effects.slice()[0].read_archived;
    const selected_archived = session("zz0001", .{ .finished = ago(1) }, .{ .archive_state = .archived, .archive_seq = 30 });
    _ = try step(&above, .{ .archived = .{ .read = initial_read, .page = .{ .since = testToken(0), .rows = &.{selected_archived}, .first = 30, .last = 30, .more_above = false, .more_below = false } } });
    above.cursor.selected = .{ .session = selected_archived.reference };
    const above_page_row = session("zz0002", .{ .finished = ago(2) }, .{ .archive_state = .archived, .archive_seq = 25 });
    above_effects = .{};
    readArchived(&above, &above_effects, .{ .above = 20 });
    const above_read = above_effects.slice()[0].read_archived;
    _ = try step(&above, .{ .archived = .{ .read = above_read, .page = .{ .since = testToken(0), .rows = &.{above_page_row}, .first = 25, .last = 25, .more_above = false, .more_below = true } } });
    try std.testing.expect(above.cursor.selected == .none);

    _ = try press(&views, .previous);
    try std.testing.expect(views.cursor.selected == .archived);
    _ = try step(&views, .{ .input = .{ .key = .left } });
    try std.testing.expect(views.cursor.selected == .sessions);

    try sUI132RefreshCase();
    try sUI132ArchivedTrimCase();
}

test "a pressed chat dropped on the other tab archives or restores it, and no other drop does" {
    const a = session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" });
    const b = session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" });
    const drops = [_]?Click{ null, .sessions, .archived, .new_session, .settings, .{ .open = a.reference }, .{ .open = b.reference } };
    for ([_]bool{ false, true }) |archived_row| for (drops) |over| {
        var state = try opened(&.{ a, b });
        defer testRelease(&state);
        if (archived_row) state.rows.items[0].archive_state = .archived;
        const selected = state.cursor.selected;
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = .{ .open = a.reference } } }));
        try std.testing.expectEqual(selected, state.cursor.selected);
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .over = .{ .open = a.reference }, .phase = .held } }));
        try std.testing.expect(!state.carry.dragging());
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .over = .{ .open = b.reference }, .phase = .held } }));
        try std.testing.expect(state.carry.dragging());
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .over = .{ .open = a.reference }, .phase = .held } }));
        try std.testing.expect(state.carry.dragging());
        const target: Click = if (archived_row) .sessions else .archived;
        try std.testing.expectEqual(target, dropTarget(&state).?);
        const takes = over != null and std.meta.eql(over.?, target);
        const effects = try step(&state, .{ .pointer = .{ .over = over, .phase = .released } });
        if (takes) {
            _ = try expectCommand(.archive, .{ .reference = a.reference, .archived = !archived_row }, effects);
        } else try expectEffects(&.{}, effects);
        try std.testing.expectEqual(Carry{}, state.carry);
    };
}

test "a chat already being archived takes no drop, as the archive action refuses it" {
    var archiving = session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" });
    archiving.archive_state = .archiving;
    const b = session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" });
    var state = try opened(&.{ archiving, b });
    defer testRelease(&state);
    try std.testing.expectEqual(ArchiveState.archiving, state.find(archiving.reference).?.archive_state);
    _ = try step(&state, .{ .clicked = .{ .target = .{ .open = archiving.reference } } });
    _ = try step(&state, .{ .pointer = .{ .over = .archived, .phase = .held } });
    try std.testing.expect(state.carry.dragging() and dropTarget(&state) == null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ((try controls(arena.allocator(), &state, true, 38, .{})).segments) |segment| try std.testing.expectEqual(Background.ground, segment.style.background);
    for ([_]Click{ .archived, .sessions }) |over| {
        _ = try step(&state, .{ .clicked = .{ .target = .{ .open = archiving.reference } } });
        _ = try step(&state, .{ .pointer = .{ .over = over, .phase = .held } });
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .over = over, .phase = .released } }));
    }
}

test "a list refresh between a row's press and release cannot move the row out from under the pointer" {
    const Landing = enum { reorders, inserts_above, unchanged };
    for (std.enums.values(Landing)) |landing| {
        const a = session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A" });
        var b = session("b4n8wd", .{ .working = ago(30) }, .{ .label = "B" });
        var state = try opened(&.{ a, b });
        defer testRelease(&state);
        try expectOrder(&state, &.{ "A", "B" });
        _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = true } });
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = .{ .open = b.reference } } }));
        switch (landing) {
            .reorders => {
                b.state = .{ .approval = ago(1) };
                b.state_change_at = test_now_s - 1;
                b.subtree_state_change_at = test_now_s - 1;
                _ = try refresh(&state, .changed, testToken(2), &.{b});
            },
            .inserts_above => _ = try refresh(&state, .changed, testToken(2), &.{session("c3d4e5", .{ .approval = ago(1) }, .{ .label = "C" })}),
            .unchanged => _ = try refresh(&state, .not_modified, testToken(2), &.{}),
        }
        try expectOrder(&state, if (landing == .inserts_above) &.{ "A", "B", "C" } else &.{ "A", "B" });
        try expectEffects(&.{ .{ .open = .{ .reference = b.reference } }, .{ .list_models = .list } }, try step(&state, .{ .pointer = .{ .over = .{ .open = b.reference }, .phase = .released } }));
    }
}

test "only a complete click opens a pressed row when a carry ends without a drop" {
    const a = session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" });
    const b = session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" });
    const Ending = enum { free, key, click, released_in_row, released_elsewhere, no_press };
    for (std.enums.values(Ending)) |ending| {
        var state = try opened(&.{ a, b });
        defer testRelease(&state);
        if (ending != .no_press) _ = try step(&state, .{ .clicked = .{ .target = .{ .open = a.reference } } });
        const moved = ending != .released_in_row and ending != .released_elsewhere;
        if (moved) _ = try step(&state, .{ .pointer = .{ .over = .archived, .phase = .held } });
        try std.testing.expectEqual(ending != .no_press and moved, state.carry.dragging());
        switch (ending) {
            .free => try std.testing.expect(!interruptCarry(std.testing.allocator, &state, false)),
            .key => _ = try step(&state, .{ .input = .{ .key = .{ .action = .select_next } } }),
            .click => _ = try step(&state, .{ .clicked = .{ .target = .new_session } }),
            .released_elsewhere => try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .over = .{ .open = b.reference }, .phase = .released } })),
            .released_in_row => try expectEffects(&.{ .{ .open = .{ .reference = a.reference } }, .{ .list_models = .list } }, try step(&state, .{ .pointer = .{ .over = .{ .open = a.reference }, .phase = .released } })),
            .no_press => {},
        }
        try std.testing.expect(!state.carry.dragging());
        try std.testing.expect(state.carry.pressed == null);
        try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .over = .archived, .phase = .released } }));
        try std.testing.expect(state.find(a.reference).?.archive_state == .active);
    }
}

test "the destination tab and its cue share a hit region without moving adjacent controls" {
    const a = session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" });
    for ([_]bool{ false, true }) |archived_row| for ([_]bool{ false, true }) |over_target| for ([_]bool{ false, true }) |unicode_caps| for ([_]u16{ 25, 34, 38, 78 }) |width| {
        var state = try opened(&.{a});
        defer testRelease(&state);
        if (archived_row) state.rows.items[0].archive_state = .archived;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const caps: Caps = .{ .unicode = unicode_caps };
        _ = try step(&state, .{ .clicked = .{ .target = .{ .open = a.reference } } });
        const target: Click = if (archived_row) .sessions else .archived;
        _ = try step(&state, .{ .pointer = .{ .over = if (over_target) target else null, .phase = .held } });
        const line = try controls(arena.allocator(), &state, true, width, caps);
        const tabs = line.segments;
        const text = try segmentText(arena.allocator(), tabs);
        const cue = std.mem.indexOf(u8, text, if (archived_row) ">Chats" else ">Archived").?;
        const region = line.regions[@intFromBool(!archived_row)];
        try std.testing.expectEqual(target, region.target);
        try std.testing.expectEqual(cue, region.start);
        try std.testing.expectEqual(cue + 1 + @as(usize, if (archived_row) 5 else 8), region.end);
        const shaded = try styleOf(tabs, if (archived_row) "Chats" else "Archived");
        try std.testing.expectEqual(if (over_target) Background.selection else Background.hover, shaded.background);
        const shaded_is_open = state.archive == (if (archived_row) ArchiveFilter.active else ArchiveFilter.archived);
        try std.testing.expectEqual(if (over_target or shaded_is_open) Colour.strong else Colour.quiet, shaded.colour);
        const other = try styleOf(tabs, if (archived_row) "Archived" else "Chats");
        try std.testing.expectEqual(Background.ground, other.background);
        for (tabs) |segment| if (segment.style.background != .ground) try std.testing.expectEqualStrings(if (archived_row) "Chats" else "Archived", segment.text);
        try std.testing.expect(!interruptCarry(std.testing.allocator, &state, false));
        const cleared = try controls(arena.allocator(), &state, true, width, caps);
        const after = try segmentText(arena.allocator(), cleared.segments);
        try std.testing.expectEqualStrings(text[0..cue], after[0..cue]);
        try std.testing.expectEqual(@as(u8, ' '), after[cue]);
        try std.testing.expectEqualStrings(text[cue + 1 ..], after[cue + 1 ..]);
        try std.testing.expectEqualSlices(Region, line.regions[2..], cleared.regions[2..]);
    };
}

test "a clicked tab or New is underlined only while the keys stay in the list" {
    const a = session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" });
    for ([_]Click{ .sessions, .archived, .new_session }) |clicked| for ([_]bool{ false, true }) |keys_in_list| {
        var state = try opened(&.{a});
        defer testRelease(&state);
        _ = try step(&state, .{ .clicked = .{ .target = clicked } });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const tabs = (try controls(arena.allocator(), &state, keys_in_list, 38, .{})).segments;
        try std.testing.expectEqual(keys_in_list and clicked == .sessions, (try styleOf(tabs, "Chats")).underline);
        try std.testing.expectEqual(keys_in_list and clicked == .archived, (try styleOf(tabs, "Archived")).underline);
        try std.testing.expectEqual(keys_in_list and clicked == .new_session, (try styleOf(tabs, "✚")).underline);
    };
}

test "the tab row marks the keyboard cursor with an underline, never a shade, over every cursor and filter" {
    const a = session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" });
    for ([_]ArchiveFilter{ .active, .archived, .all }) |filter| for ([_]Selection{ .sessions, .archived, .new_session, .settings, .{ .session = "aaaaaa".* } }) |cursor| {
        var state = try opened(&.{a});
        defer testRelease(&state);
        state.archive = filter;
        state.cursor.selected = cursor;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const tabs = (try controls(arena.allocator(), &state, true, 38, .{})).segments;
        for (tabs) |segment| try std.testing.expectEqual(Background.ground, segment.style.background);
        const chats = try styleOf(tabs, "Chats");
        const archived = try styleOf(tabs, "Archived");
        const plus = try styleOf(tabs, "✚");
        try std.testing.expectEqual(filter == .active, chats.bold);
        try std.testing.expectEqual(filter == .archived, archived.bold);
        try std.testing.expectEqual(cursor == .sessions, chats.underline);
        try std.testing.expectEqual(cursor == .archived, archived.underline);
        try std.testing.expectEqual(cursor == .new_session, plus.underline);
        try std.testing.expectEqual(if (filter == .active) Colour.strong else Colour.quiet, chats.colour);
        try std.testing.expectEqual(if (filter == .archived) Colour.strong else Colour.quiet, archived.colour);
        try std.testing.expectEqual(Colour.ink, plus.colour);
        try std.testing.expect(plus.bold);
        try std.testing.expectEqual(cursor == .new_session, (try styleOf(tabs, "New")).underline);
    };
}

test "archive row marker follows the whole filter and row-state domain" {
    for ([_]ArchiveFilter{ .active, .archived, .all }) |filter| for ([_]ArchiveState{ .active, .archived }) |archive| for ([_]bool{ false, true }) |selected| for ([_]u16{ 40, 46, 140 }) |width| for ([_]bool{ false, true }) |unicode_marks| {
        var state = try opened(&.{session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "Archive audit" })});
        defer testRelease(&state);
        state.archive = filter;
        state.rows.items[0].archive_state = archive;
        state.cursor.selected = if (selected) .{ .session = "aaaaaa".* } else .new_session;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const segments = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), width, .{ .unicode = unicode_marks }, 0)).?.segments;
        const text = try segmentText(arena.allocator(), segments);
        const expected = archive == .archived and filter != .archived;
        const marker = if (unicode_marks) " · archived" else " - archived";
        try std.testing.expectEqual(@as(usize, @intFromBool(expected)), std.mem.count(u8, text, marker));
        try std.testing.expect(std.mem.indexOf(u8, text, "[Archived]") == null);
        try std.testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, text, " "), "Archive audit"));
        try std.testing.expect(!(try styleOf(segments, "Archive audit")).bold);
        if (expected) {
            try std.testing.expect(std.mem.indexOf(u8, text, if (unicode_marks) "Archive audit · archived" else "Archive audit - archived") != null);
            const style = try styleOf(segments, "archived");
            try std.testing.expectEqual(Colour.quiet, style.colour);
            try std.testing.expect(!style.bold);
        }
    };
}

test "archive row marker survives a clipped name without overlapping the age" {
    var state = try opened(&.{session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "A long archived Session name that needs clipping" })});
    defer testRelease(&state);
    state.archive = .all;
    state.rows.items[0].archive_state = .archived;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { width: u16, title: []const u8, age: bool };
    for ([_]Case{
        .{ .width = 40, .title = "A long archived Session …", .age = false },
        .{ .width = 42, .title = "A long archived Session na…", .age = false },
        .{ .width = 43, .title = "A long archived Session…", .age = true },
    }) |case| {
        const segments = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), case.width, .{}, 0)).?.segments;
        if (case.age) {
            try expectRow(segments, case.width, &.{ .{ case.title, .normal }, .{ "· archived", .quiet }, .{ "now", .quiet } });
        } else {
            try expectRow(segments, case.width, &.{ .{ case.title, .normal }, .{ "· archived", .quiet } });
        }
    }
}

const window_test_page = 5;

fn hostPage(host: []const Listed, cursor: session_list.ArchivedCursor, rows: []Listed) ArchivedPage {
    var from: usize = 0;
    var to: usize = 0;
    switch (cursor) {
        .head => to = @min(host.len, rows.len),
        .below => |key| {
            while (from < host.len and host[from].archive_seq.? >= key) from += 1;
            to = @min(host.len, from + rows.len);
        },
        .above => |key| {
            while (to < host.len and host[to].archive_seq.? > key) to += 1;
            from = to -| rows.len;
        },
        .tail => unreachable,
    }
    const count = to - from;
    @memcpy(rows[0..count], host[from..to]);
    return .{
        .since = testToken(0),
        .rows = rows[0..count],
        .first = if (count != 0) host[from].archive_seq else null,
        .last = if (count != 0) host[to - 1].archive_seq else null,
        .more_above = from > 0,
        .more_below = to < host.len,
    };
}

fn serveWindowWith(comptime size: usize, state: *State, host: []const Listed, first: Effects) !void {
    return serveWindowRounds(size, 8, state, host, first);
}

fn serveWindowRounds(comptime size: usize, rounds: usize, state: *State, host: []const Listed, first: Effects) !void {
    var effects = first;
    for (0..rounds) |_| {
        var next: Effects = .{};
        var served = false;
        for (effects.slice()) |effect| switch (effect) {
            .read_archived => |read| {
                var buffer: [size]Listed = undefined;
                next = try step(state, .{ .archived = .{ .read = read, .page = hostPage(host, read.from, &buffer) } });
                served = true;
            },
            else => {},
        };
        if (!served) return;
        effects = next;
    }
    return error.TestWindowDidNotSettle;
}

fn serveWindow(state: *State, host: []const Listed, first: Effects) !void {
    return serveWindowWith(window_test_page, state, host, first);
}

fn expectWindowMatchesHost(state: *const State, host: []const Listed) !void {
    const Held = struct { reference: Reference, seq: u64 };
    const bounds = archivedBounds(state);
    if (bounds.first == null and !state.archived.at_head) return;
    var held: [512]Held = undefined;
    var held_count: usize = 0;
    for (state.rows.items) |row| {
        if (!row.listed or row.archive_state != .archived) continue;
        held[held_count] = .{ .reference = row.reference, .seq = row.archive_seq.? };
        held_count += 1;
    }
    const low = bounds.last orelse 0;
    const high = if (state.archived.at_head) std.math.maxInt(u64) else bounds.first orelse 0;
    var expected_count: usize = 0;
    for (host) |row| {
        const key = row.archive_seq.?;
        if (key >= low and key <= high) expected_count += 1;
    }
    try std.testing.expectEqual(expected_count, held_count);
    for (host) |row| {
        const key = row.archive_seq.?;
        if (key < low or key > high) continue;
        var found = false;
        for (held[0..held_count]) |got| {
            if (std.mem.eql(u8, &got.reference, &row.reference) and got.seq == key) found = true;
        }
        try std.testing.expect(found);
    }
    if (bounds.last) |last| {
        var older = false;
        for (host) |row| {
            if (row.archive_seq.? < last) older = true;
        }
        try std.testing.expectEqual(older, state.archived.more_below);
    }
}

test "archived window matches a fresh read over the whole domain" {
    var refs: [40][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "w{d:0>5}", .{at}) catch unreachable;
    var host_buffer: [40]Listed = undefined;
    for (0..20) |index| {
        const key: u64 = 20 - index;
        host_buffer[index] = session(&refs[key], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    for ([_]bool{ false, true }) |scrolled| for ([_]u8{ 0, 1, 2, 3, 4 }) |scenario| {
        var host: [40]Listed = host_buffer;
        var count: usize = 20;
        var state = try opened(&.{});
        defer testRelease(&state);
        state.size = .{ .width = 80, .height = 2 };
        var effects: Effects = .{};
        try changeArchiveView(&state, .archived, &effects);
        try serveWindow(&state, host[0..count], effects);
        try expectWindowMatchesHost(&state, host[0..count]);
        var token: u64 = 2;
        if (scrolled) for ([_]usize{ 4, 9 }) |at| {
            state.cursor.selected = .{ .session = host[at].reference };
            const ticked = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
            try serveWindow(&state, host[0..count], ticked);
            try expectWindowMatchesHost(&state, host[0..count]);
        };
        const inside: usize = if (scrolled) 8 else 2;
        var delta_buffer: [1]Listed = undefined;
        switch (scenario) {
            0 => {
                const top = session(&refs[21], .{ .stopped = .{ .since = test_now_s + 1, .cause = .stop } }, .{ .label = "new", .archive_state = .archived, .archive_seq = 21 });
                std.mem.copyBackwards(Listed, host[1 .. count + 1], host[0..count]);
                host[0] = top;
                count += 1;
                delta_buffer[0] = top;
            },
            1 => {
                var live = host[inside];
                live.archive_state = .active;
                live.archive_seq = null;
                std.mem.copyForwards(Listed, host[inside .. count - 1], host[inside + 1 .. count]);
                count -= 1;
                delta_buffer[0] = live;
            },
            2 => {
                var changed = host[inside];
                changed.label = "renamed";
                host[inside] = changed;
                delta_buffer[0] = changed;
            },
            3 => {
                var older = host[count - 1];
                older.label = "older";
                host[count - 1] = older;
                delta_buffer[0] = older;
            },
            4 => {
                delta_buffer[0] = session(&refs[30], .{ .stopping = .{ .since = test_now_s } }, .{ .label = "archiving", .archive_state = .archiving, .archive_seq = 30 });
            },
            else => unreachable,
        }
        const ticked = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        try serveWindow(&state, host[0..count], ticked);
        token += 1;
        const delta = try respond(&state, .changed, testToken(token), delta_buffer[0..1]);
        try serveWindow(&state, host[0..count], delta);
        try expectWindowMatchesHost(&state, host[0..count]);
    };
}

fn lineRead(line: FirstLineRead) bool {
    return switch (line) {
        .read => true,
        else => false,
    };
}

fn expectLineReads(effects: Effects, expected: []const Reference) !void {
    var seen: usize = 0;
    for (effects.slice()) |effect| switch (effect) {
        .read_first_lines => |reads| for (reads.slice()) |read| {
            try std.testing.expect(seen < expected.len);
            try std.testing.expectEqualSlices(u8, &expected[seen], &read.reference);
            seen += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(expected.len, seen);
}

test "archived window reads the line of a window row that has none, once, and drops the read when the row leaves" {
    var host: [2]Listed = undefined;
    host[0] = session("w00010", .{ .stopped = .{ .since = test_now_s - 10, .cause = .stop } }, .{ .archive_state = .archived, .archive_seq = 10, .first = .{ .position = 0, .admission = 10, .sender = null, .content = null, .line = "inline line" } });
    host[1] = session("w00009", .{ .stopped = .{ .since = test_now_s - 9, .cause = .stop } }, .{ .archive_state = .archived, .archive_seq = 9, .first = .{ .position = 3, .admission = 9, .sender = null, .content = test_first } });
    var buffer: [window_test_page]Listed = undefined;

    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    const answered = try step(&state, .{ .archived = .{ .read = effects.slice()[0].read_archived, .page = hostPage(&host, .head, &buffer) } });
    try expectLineReads(answered, &.{"w00009".*});
    try std.testing.expect(lineRead(state.find("w00010".*).?.line));
    try std.testing.expectEqual(FirstLineRead.requested, state.find("w00009".*).?.line);
    try expectEffects(&.{}, try step(&state, .{ .first_line = .{ .reference = "w00009".*, .admission = 9, .line = "parts line" } }));
    try std.testing.expect(lineRead(state.find("w00009".*).?.line));

    var moved = try opened(&.{});
    defer testRelease(&moved);
    moved.size = .{ .width = 80, .height = 2 };
    var moved_effects: Effects = .{};
    try changeArchiveView(&moved, .archived, &moved_effects);
    const pending = try step(&moved, .{ .archived = .{ .read = moved_effects.slice()[0].read_archived, .page = hostPage(&host, .head, &buffer) } });
    try expectLineReads(pending, &.{"w00009".*});
    _ = try step(&moved, .{ .tick = moved.now_ms + list_interval_ms });
    var live = [_]Listed{session("w00009", .{ .idle = ago(0) }, .{})};
    _ = try respond(&moved, .changed, testToken(2), &live);
    try std.testing.expectEqual(ArchiveState.active, moved.find("w00009".*).?.archive_state);
    try std.testing.expectEqual(FirstLineRead.unread, moved.find("w00009".*).?.line);
    try expectEffects(&.{}, try step(&moved, .{ .first_line = .{ .reference = "w00009".*, .admission = 9, .line = "late answer" } }));
    try std.testing.expectEqual(FirstLineRead.unread, moved.find("w00009".*).?.line);
}

test "archived window names a row by the same line the first-line read gives: control bytes and long lines" {
    const long: [300]u8 = @splat('a');
    for ([_][]const u8{ "x\x1b[31my", &long }) |raw| {
        const sent = raw[0..@min(raw.len, session_list.max_first_prefix_bytes)];

        var window = try opened(&.{});
        defer testRelease(&window);
        window.size = .{ .width = 80, .height = 2 };
        var window_effects: Effects = .{};
        try changeArchiveView(&window, .archived, &window_effects);
        var window_row = [_]Listed{session("w00009", .{ .stopped = .{ .since = test_now_s - 9, .cause = .stop } }, .{ .archive_state = .archived, .archive_seq = 9, .first = .{ .position = 0, .admission = 9, .sender = null, .content = null, .line = sent } })};
        _ = try step(&window, .{ .archived = .{ .read = window_effects.slice()[0].read_archived, .page = .{ .since = testToken(0), .rows = &window_row, .first = 9, .last = 9, .more_above = false, .more_below = false } } });

        var read = try opened(&.{});
        defer testRelease(&read);
        read.size = .{ .width = 80, .height = 2 };
        var read_effects: Effects = .{};
        try changeArchiveView(&read, .archived, &read_effects);
        var read_row = [_]Listed{session("w00009", .{ .stopped = .{ .since = test_now_s - 9, .cause = .stop } }, .{ .archive_state = .archived, .archive_seq = 9, .first = .{ .position = 3, .admission = 9, .sender = null, .content = test_first } })};
        _ = try step(&read, .{ .archived = .{ .read = read_effects.slice()[0].read_archived, .page = .{ .since = testToken(0), .rows = &read_row, .first = 9, .last = 9, .more_above = false, .more_below = false } } });
        _ = try step(&read, .{ .first_line = .{ .reference = "w00009".*, .admission = 9, .line = raw } });

        const window_name = window.lineOf(window.find("w00009".*).?).?;
        const read_name = read.lineOf(read.find("w00009".*).?).?;
        try std.testing.expectEqualStrings(read_name, window_name);
        try std.testing.expect(window_name.len <= session_line.max_line_bytes);
    }
}

test "the Archived tab names each chat it cannot read by its reference" {
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 4 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    var rows: [2]Listed = undefined;
    for (&rows, [_]Reference{ "w00009".*, "w00008".* }, [_]u64{ 9, 8 }) |*row, reference, key| {
        row.* = session(&reference, .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .archive_state = .archived, .archive_seq = key });
        row.label = null;
        row.first = null;
        row.unreadable = true;
    }
    _ = try step(&state, .{ .archived = .{ .read = effects.slice()[0].read_archived, .page = .{ .since = testToken(0), .rows = &rows, .first = 9, .last = 8, .more_above = false, .more_below = false } } });
    try std.testing.expectEqual(2, state.order.items.len);
    for (state.order.items, [_][]const u8{ "w00009", "w00008" }) |index, reference|
        try std.testing.expectEqualStrings(reference, title(&state, &state.rows.items[index]).text);
}

test "an empty Archived page off the head re-reads the head in a new epoch" {
    var host: [3]Listed = undefined;
    const refs = [_][6]u8{ "e00030".*, "e00029".*, "e00028".* };
    for (&host, refs, 0..) |*row, ref, at| {
        const key: u64 = 30 - @as(u64, @intCast(at));
        row.* = session(&ref, .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var buffer: [window_test_page]Listed = undefined;

    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    var head = hostPage(&host, .head, &buffer);
    head.more_below = true;
    _ = try step(&state, .{ .archived = .{ .read = effects.slice()[0].read_archived, .page = head } });
    const epoch = state.archived.epoch;

    const moved = try selectRowBelow(&state, 2);
    const below = moved.slice()[0].read_archived;
    try std.testing.expectEqual(session_list.ArchivedCursor{ .below = 28 }, below.from);
    const stale = try step(&state, .{ .archived = .{ .read = below, .page = .{ .since = testToken(0), .rows = &.{}, .first = null, .last = null, .more_above = true, .more_below = false } } });
    try std.testing.expectEqual(@as(usize, 1), stale.slice().len);
    const restart = stale.slice()[0].read_archived;
    try std.testing.expectEqual(session_list.ArchivedCursor.head, restart.from);
    try std.testing.expectEqual(epoch +% 1, restart.epoch);
    try std.testing.expect(state.archived.inflight != null);

    const empty_head = try step(&state, .{ .archived = .{ .read = restart, .page = .{ .since = testToken(0), .rows = &.{}, .first = null, .last = null, .more_above = false, .more_below = false } } });
    try std.testing.expectEqual(@as(usize, 0), empty_head.slice().len);
    try std.testing.expect(state.archived.inflight == null);
    try std.testing.expect(state.archived.at_head);
}

test "an Archived window row has no mark: its name and age show, and no count reads it" {
    var host: [2]Listed = undefined;
    host[0] = session("w00010", .{ .stopped = .{ .since = test_now_s - 10, .cause = .stop } }, .{ .archive_state = .archived, .archive_seq = 10, .first = .{ .position = 0, .admission = 10, .sender = null, .content = null, .line = "inline line" } });
    host[1] = session("w00009", .{ .failed = .{ .since = test_now_s - 9, .code = bounded(session_work.max_code_bytes, "provider_http_500"), .resets_at = null } }, .{ .archive_state = .archived, .archive_seq = 9, .first = .{ .position = 0, .admission = 9, .sender = null, .content = null, .line = "failed line" } });

    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 24 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, marks.get(.stopped).unicode) == null);
    try std.testing.expect(std.mem.indexOf(u8, text, marks.get(.failed).unicode) == null);
    for ([_][]const u8{ "inline line", "failed line" }) |name| {
        const at = std.mem.indexOf(u8, text, name).?;
        const begin = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |newline| newline + 1 else 0;
        try std.testing.expectEqual(@as(usize, text_column), at - begin);
        try std.testing.expectEqualStrings("  ", text[begin .. begin + mark_column + 1]);
    }
    try std.testing.expectEqual(Counts{}, state.summary.counts);
    try std.testing.expectEqual(WorkState.stopped, std.meta.activeTag(state.find("w00010".*).?.state));
    try std.testing.expect(session_work.standing(state.find("w00009".*).?.state, false) == .failed);
}

test "archived window scrolls back up after trimming and reads the rows above with an above cursor" {
    var refs: [200][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "a{d:0>5}", .{at}) catch unreachable;
    var host: [200]Listed = undefined;
    for (0..host.len) |index| {
        const key: u64 = host.len - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, host[0..], effects);
    for (0..150) |_| try serveWindow(&state, host[0..], try selectRowBelow(&state, 1));
    try std.testing.expect(!state.archived.at_head);
    const top = archivedBounds(&state).first.?;
    var above: usize = 0;
    for (0..200) |_| {
        if (selectedAt(&state) == 0) break;
        const ticked = try selectRowBelow(&state, -1);
        for (ticked.slice()) |effect| switch (effect) {
            .read_archived => |read| {
                above += @intFromBool(read.from == .above);
                try std.testing.expect(read.from == .above);
            },
            else => {},
        };
        try serveWindow(&state, host[0..], ticked);
    }
    try std.testing.expect(above > 0);
    try std.testing.expect(archivedBounds(&state).first.? > top);
    try expectWindowMatchesHost(&state, host[0..]);
}

fn selectRowBelow(state: *State, step_rows: i64) !Effects {
    const at = selectedAt(state);
    const count: i64 = @intCast(state.order.items.len);
    const target: usize = @intCast(std.math.clamp(@as(i64, @intCast(at)) + step_rows, 0, count - 1));
    selectCursor(state, .{ .row = state.rows.items[state.order.items[target]].reference });
    return step(state, .{ .tick = state.now_ms });
}

fn countReads(effects: Effects) usize {
    var reads: usize = 0;
    for (effects.slice()) |effect| reads += @intFromBool(effect == .read_archived);
    return reads;
}

fn expectArchivedEmpty(state: *const State, unicode_text: []const u8, ascii_text: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), Lines.count(state));
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |use_unicode| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const row = (try Lines.at(arena.allocator(), state, 0, width, .{ .unicode = use_unicode }, 0)).?;
        const text = try segmentText(arena.allocator(), row.segments);
        try std.testing.expectEqualStrings(if (use_unicode) unicode_text else ascii_text, std.mem.trim(u8, text, " "));
        try std.testing.expect(row.heading and row.target == null and !row.spins);
    };
}

fn expectArchivedHead(effects: Effects) !ArchivedRead {
    try std.testing.expectEqual(@as(usize, 1), countReads(effects));
    for (effects.slice()) |effect| if (effect == .read_archived) {
        try std.testing.expectEqual(session_list.ArchivedCursor.head, effect.read_archived.from);
        return effect.read_archived;
    };
    unreachable;
}

test "Archived empty copy settles only from its current window read" {
    for ([_]bool{ false, true }) |roster_listed| {
        var state = if (roster_listed) try opened(&.{}) else try testState();
        defer testRelease(&state);
        var page: ArchivedPage = .{ .since = testToken(1), .rows = &.{}, .first = null, .last = null, .more_above = false, .more_below = false };
        const first = try expectArchivedHead(try step(&state, .{ .clicked = .{ .target = .archived } }));
        try expectArchivedEmpty(&state, "Loading…", "Loading...");

        var foreign = page;
        foreign.since.instance = @splat(0xcd);
        const before_foreign = state.presentation_revision;
        try expectEffects(&.{}, try step(&state, .{ .archived = .{ .read = first, .page = foreign } }));
        try std.testing.expectEqual(before_foreign, state.presentation_revision);
        try expectArchivedEmpty(&state, "Loading…", "Loading...");

        const first_retry = try expectArchivedHead(try step(&state, .{ .tick = state.now_ms + list_interval_ms }));
        _ = try step(&state, .{ .archived = .{ .read = first_retry, .page = null } });
        try expectArchivedEmpty(&state, "Couldn't load archived chats.", "Couldn't load archived chats.");
        const before_retry = state.presentation_revision;
        const second_retry = try expectArchivedHead(try step(&state, .{ .tick = state.now_ms + list_interval_ms }));
        try std.testing.expect(state.presentation_revision != before_retry);
        try expectArchivedEmpty(&state, "Loading…", "Loading...");
        _ = try step(&state, .{ .archived = .{ .read = second_retry, .page = page } });
        try expectArchivedEmpty(&state, "No archived chats.", "No archived chats.");

        _ = try step(&state, .{ .clicked = .{ .target = .sessions } });
        try std.testing.expectEqual(@as(usize, 0), countReads(try step(&state, .{ .clicked = .{ .target = .archived } })));
        try expectArchivedEmpty(&state, "No archived chats.", "No archived chats.");

        var host: Host = .{ .instance = @splat(0x11), .started_at = test_now_s + 1, .slots = 2, .slots_in_use = 0 };
        const replaced = try expectArchivedHead(try step(&state, .{ .host = host }));
        try expectArchivedEmpty(&state, "Loading…", "Loading...");
        host.instance = @splat(0x22);
        try std.testing.expectEqual(@as(usize, 0), countReads(try step(&state, .{ .host = host })));
        const current = try expectArchivedHead(try step(&state, .{ .archived = .{ .read = replaced, .page = null } }));
        try expectArchivedEmpty(&state, "Loading…", "Loading...");
        page.since.instance = host.instance;
        _ = try step(&state, .{ .archived = .{ .read = current, .page = page } });
        try expectArchivedEmpty(&state, "No archived chats.", "No archived chats.");
    }
}

test "archive filter switch keeps the roster and reads the window once per entry" {
    const row = session("aaaaaa", .{ .idle = ago(1) }, .{ .label = "private active title" });
    const archived = session("bbbbbb", .{ .stopped = .{ .since = test_now_s - 1, .cause = .stop } }, .{ .label = "saved title", .archive_state = .archived, .archive_seq = 7 });
    var state = try opened(&.{row});
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    try std.testing.expectEqual(@as(usize, 1), effects.len);
    const read = effects.slice()[0].read_archived;
    try std.testing.expect(read.from == .head);
    try std.testing.expect(state.archived.inflight != null);
    try expectArchivedEmpty(&state, "Loading…", "Loading...");
    var stale = read;
    stale.epoch +%= 1;
    const revision = state.presentation_revision;
    const ignored = try step(&state, .{ .archived = .{ .read = stale, .page = .{ .since = testToken(0), .rows = &.{archived}, .first = 7, .last = 7, .more_above = false, .more_below = false } } });
    try std.testing.expect(state.find(archived.reference) == null);
    try expectEffects(&.{}, ignored);
    try std.testing.expectEqual(revision, state.presentation_revision);
    try expectArchivedEmpty(&state, "Loading…", "Loading...");
    _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(0), .rows = &.{archived}, .first = 7, .last = 7, .more_above = false, .more_below = false } } });
    try std.testing.expect(state.find(archived.reference) != null);
    try std.testing.expect(state.archived.inflight == null);
    effects = .{};
    try changeArchiveView(&state, .active, &effects);
    try std.testing.expectEqual(@as(usize, 0), effects.len);
    try std.testing.expectEqual(@as(usize, 1), state.order.items.len);
    effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try std.testing.expectEqual(@as(usize, 0), effects.len);
    try std.testing.expectEqual(@as(usize, 1), state.order.items.len);
}

test "paged session edges stay directional across archive reads and trims" {
    var refs: [1200][6]u8 = undefined;
    var host: [1200]Listed = undefined;
    var state = try archivedWheelFixture(&refs, &host);
    defer testRelease(&state);
    try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, .above, 0));
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .below, @intCast(Lines.sessionsFrom(&state, 10))));
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .below, 0));
    var first = refs[0];
    for (0..50) |_| _ = try wheelRows(&state, &host, &first, true);
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .above, 0));
    for (0..50) |_| _ = try wheelRows(&state, &host, &first, false);
    try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, .above, 0));
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .below, @intCast(Lines.sessionsFrom(&state, 10))));
}

test "paged session edges resize leaves archive reads for the next tick" {
    for ([_]bool{ true, false }) |whole| {
        var refs: [1200][6]u8 = undefined;
        var host: [1200]Listed = undefined;
        var state = try archivedWheelFixture(&refs, &host);
        defer testRelease(&state);
        const size: Size = .{ .width = 80, .height = 58 };
        for (0..2) |_| {
            if (whole) try expectEffects(&.{}, try step(&state, .{ .launch_size = .{ .size = size, .wide = false } }));
            try expectEffects(&.{}, try step(&state, .{ .layout = .{ .size = size } }));
            try std.testing.expect(state.archived.inflight == null);
        }
        const asked = try step(&state, .{ .tick = state.now_ms });
        try std.testing.expectEqual(@as(usize, 1), countReads(asked));
        try serveWindowWith(archived_page_rows, &state, host[0..41], asked);
        try std.testing.expectEqual(@as(usize, 41), state.order.items.len);
        try std.testing.expect(!state.archived.more_below);
        try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, .below, 0));
        try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .above, 1));
        try expectEffects(&.{}, try step(&state, .{ .layout = .{ .size = size } }));
        try std.testing.expectEqual(@as(usize, 0), countReads(try step(&state, .{ .tick = state.now_ms })));
    }
}

test "archived window stays bounded when scrolled far down and back up" {
    try scrollArchiveWindow(false);
    try scrollArchiveWindow(true);
}

fn scrollArchiveWindow(sidebar: bool) !void {
    var refs: [600][6]u8 = undefined;
    var host: [600]Listed = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "b{d:0>5}", .{if (sidebar) refs.len - at else at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = host.len - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = if (sidebar) test_now_s else test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    const margin: usize = archived_page_rows;
    state.size = .{ .width = 80, .height = 2 };
    if (sidebar) state.sidebar = test_sidebar_days;
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);
    state.pointer_over = sidebar;
    const bound = 6 * margin + 2 * window_test_page;
    var most: usize = 0;
    for (0..host.len + 8) |i| {
        const at = selectedAt(&state);
        state.cursor.selected = .{ .session = state.rows.items[state.order.items[@min(at + 1, state.order.items.len - 1)]].reference };
        try serveWindow(&state, &host, try step(&state, .{ .tick = state.now_ms }));
        try std.testing.expectEqualStrings(&host[@min(i + 1, host.len - 1)].reference, &state.cursor.selected.session);
        most = @max(most, heldArchived(&state));
    }
    try std.testing.expect(!state.archived.more_below);
    state.pointer_over = false;
    try releaseOrder(&state);
    try std.testing.expect(most <= bound);
    for (0..host.len + 8) |i| {
        const at = selectedAt(&state);
        state.cursor.selected = .{ .session = state.rows.items[state.order.items[at -| 1]].reference };
        try serveWindow(&state, &host, try step(&state, .{ .tick = state.now_ms }));
        try std.testing.expectEqualStrings(&host[(host.len - 1) -| (i + 1)].reference, &state.cursor.selected.session);
        most = @max(most, heldArchived(&state));
    }
    try std.testing.expect(state.archived.at_head);
    try std.testing.expect(most <= bound);
    try expectWindowMatchesHost(&state, &host);
}

fn archiveSeqOf(state: *const State, ref: Reference) u64 {
    return archiveSeqAt(state, position(state, ref) orelse return 0);
}

fn archiveSeqAt(state: *const State, at: usize) u64 {
    return state.rows.items[state.order.items[at]].archive_seq orelse 0;
}

fn heldArchived(state: *const State) usize {
    var count: usize = 0;
    for (state.rows.items) |row| {
        if (row.listed and row.archive_state == .archived) count += 1;
    }
    return count;
}

test "a full roster walk re-anchors the Archived window at the head and shows a newer archive" {
    var old: [4]Listed = undefined;
    var old_refs: [4][6]u8 = undefined;
    for (&old_refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "o{d:0>5}", .{at}) catch unreachable;
    for (0..old.len) |index| {
        const key: u64 = 40 - 10 * index;
        old[index] = session(&old_refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &old, effects);
    try std.testing.expect(state.archived.at_head);
    const epoch = state.archived.epoch;

    const newer = session("xxxxxx", .{ .stopped = .{ .since = test_now_s - 50, .cause = .stop } }, .{ .label = "newer", .archive_state = .archived, .archive_seq = 50 });
    var host: [5]Listed = undefined;
    host[0] = newer;
    @memcpy(host[1..], &old);
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    const walked = try answerWalk(&state, .full, testToken(2), &.{});
    var reads: usize = 0;
    for (walked.slice()) |effect| switch (effect) {
        .read_archived => |read| {
            reads += 1;
            try std.testing.expect(read.from == .head);
            try std.testing.expectEqual(epoch +% 1, read.epoch);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), reads);
    try serveWindow(&state, &host, walked);
    try std.testing.expect(state.find(newer.reference) != null);
    try expectWindowMatchesHost(&state, &host);
}

test "archive tab flips keep one Archived read in flight and drop its stale answer" {
    var host: [3]Listed = undefined;
    var refs: [3][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "f{d:0>5}", .{at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = 30 - 10 * index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try std.testing.expectEqual(@as(usize, 1), effects.len);
    const read = effects.slice()[0].read_archived;

    var flipped: usize = 0;
    for (0..6) |_| {
        var flip: Effects = .{};
        try changeArchiveView(&state, .active, &flip);
        try changeArchiveView(&state, .archived, &flip);
        for (flip.slice()) |effect| switch (effect) {
            .read_archived => flipped += 1,
            else => {},
        };
    }
    try std.testing.expectEqual(@as(usize, 0), flipped);
    try std.testing.expect(state.archived.inflight != null);

    var buffer: [window_test_page]Listed = undefined;
    const landed = try step(&state, .{ .archived = .{ .read = read, .page = hostPage(&host, .head, &buffer) } });
    var outstanding: usize = 0;
    for (landed.slice()) |effect| switch (effect) {
        .read_archived => |next| {
            outstanding += 1;
            try std.testing.expect(next.from == .head and next.epoch == state.archived.epoch);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), outstanding);
    try std.testing.expect(state.archived.inflight != null);
    try serveWindow(&state, &host, landed);
    try std.testing.expect(state.archived.inflight == null);
    try expectWindowMatchesHost(&state, &host);
}

test "a failed Archived read keeps its rows and the list interval retries it" {
    var host: [20]Listed = undefined;
    var refs: [20][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "g{d:0>5}", .{at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = 20 - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);
    const held = heldArchived(&state);
    try std.testing.expectEqual(window_test_page, held);

    state.cursor.selected = .{ .session = state.rows.items[state.order.items[state.order.items.len - 1]].reference };
    const asked = try step(&state, .{ .tick = state.now_ms });
    var read: ?ArchivedRead = null;
    for (asked.slice()) |effect| switch (effect) {
        .read_archived => |next| read = next,
        else => {},
    };
    try std.testing.expect(read != null and read.?.from == .below);
    _ = try step(&state, .{ .archived = .{ .read = read.?, .page = null } });
    try std.testing.expect(state.archived.retry != null);
    try std.testing.expectEqual(held, heldArchived(&state));

    const quiet = try step(&state, .{ .tick = state.now_ms });
    for (quiet.slice()) |effect| try std.testing.expect(effect != .read_archived);
    const retried = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    var asked_again = false;
    for (retried.slice()) |effect| switch (effect) {
        .read_archived => |next| {
            asked_again = true;
            try std.testing.expect(next.from == .below and next.epoch == read.?.epoch);
        },
        else => {},
    };
    try std.testing.expect(asked_again);
    try serveWindow(&state, &host, retried);
    try std.testing.expect(state.archived.retry == null);
    try std.testing.expect(heldArchived(&state) > held);
    try expectWindowMatchesHost(&state, &host);
}

test "a restored Archived row draws its live mark again" {
    const archived = session("rrrrrr", .{ .stopped = .{ .since = test_now_s - 5, .cause = .stop } }, .{ .label = "restored", .archive_state = .archived, .archive_seq = 5, .first = .{ .position = 0, .admission = 5, .sender = null, .content = null, .line = "restored line" } });
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 24 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &.{archived}, effects);
    try std.testing.expectEqual(ArchiveState.archived, state.find(archived.reference).?.archive_state);

    const live = session("rrrrrr", .{ .failed = .{ .since = test_now_s - 3, .code = bounded(session_work.max_code_bytes, "provider_http_500"), .resets_at = null } }, .{ .label = "restored", .first = .{ .position = 0, .admission = 5, .sender = null, .content = null, .line = "restored line" } });
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    _ = try respond(&state, .changed, testToken(2), &.{live});
    try changeArchiveView(&state, .active, &effects);
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, marks.get(.failed).unicode) != null);
}

test "an archived delta refreshes the window from the Host and is never synthesized into it" {
    var host: [4]Listed = undefined;
    var refs: [4][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "d{d:0>5}", .{at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = 40 - 10 * index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);

    const archived = session("xxxxxx", .{ .stopped = .{ .since = test_now_s - 25, .cause = .stop } }, .{ .label = "newly archived", .archive_state = .archived, .archive_seq = 25 });
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    const walked = try respond(&state, .changed, testToken(2), &.{archived});
    try std.testing.expect(state.find(archived.reference) == null);
    var reads: usize = 0;
    for (walked.slice()) |effect| switch (effect) {
        .read_archived => |read| {
            reads += 1;
            try std.testing.expect(read.from == .below and read.from.below == 26);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), reads);

    var newer: [5]Listed = undefined;
    newer[0] = host[0];
    newer[1] = host[1];
    newer[2] = archived;
    newer[3] = host[2];
    newer[4] = host[3];
    try serveWindow(&state, &newer, walked);
    try std.testing.expect(state.find(archived.reference) != null);
    try expectWindowMatchesHost(&state, &newer);
}

test "a walk stages no archived chat the overview does not hold, and several archived refresh the window from the head" {
    var host: [4]Listed = undefined;
    var refs: [4][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "e{d:0>5}", .{at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = 40 - 10 * index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);

    const outside = session("yyyyyy", .{ .stopped = .{ .since = test_now_s - 5, .cause = .stop } }, .{ .label = "below the window", .archive_state = .archived, .archive_seq = 5 });
    const inside = session("zzzzzz", .{ .stopped = .{ .since = test_now_s - 25, .cause = .stop } }, .{ .label = "inside the window", .archive_state = .archived, .archive_seq = 25 });
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{ outside, inside }, .answer = null } } });
    try std.testing.expectEqual(@as(usize, 0), state.walk.pending.items.len);
    const walked = try respond(&state, .changed, testToken(2), &.{});
    try std.testing.expect(state.find(outside.reference) == null and state.find(inside.reference) == null);
    var reads: usize = 0;
    for (walked.slice()) |effect| switch (effect) {
        .read_archived => |read| {
            reads += 1;
            try std.testing.expect(read.from == .head);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), reads);
}

fn activeRosterFullFallback() !void {
    const live = session("aaaaaa", .{ .idle = ago(1) }, .{ .label = "kept" });
    const archived = session("bbbbbb", .{ .stopped = .{ .since = test_now_s - 9, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = 9 });
    var state = try opened(&.{live});
    defer testRelease(&state);
    const asked = try tickPast(&state, state.now_ms + list_interval_ms);
    try expectEffects(&.{.{ .list = .{ .since = testToken(1), .archive = .active } }}, asked);

    const walked = try answerWalk(&state, .full, testToken(2), &.{archived});
    try expectEffects(&.{.{ .list = .{ .since = null, .archive = .active } }}, walked);
    try std.testing.expect(state.find(archived.reference) == null);
    try std.testing.expectEqual(@as(usize, 0), state.walk.pending.items.len);
    try std.testing.expectEqual(testToken(1), state.walk.token().?);
    try std.testing.expect(state.find(live.reference) != null);
}

test "a failed re-anchor stays owed until a head answer lands" {
    var host: [20]Listed = undefined;
    var refs: [20][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "g{d:0>5}", .{at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = 20 - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 2 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);

    const newer = session("nnnnnn", .{ .stopped = .{ .since = test_now_s - 30, .cause = .stop } }, .{ .label = "newest", .archive_state = .archived, .archive_seq = 30 });
    var grown: [21]Listed = undefined;
    grown[0] = newer;
    @memcpy(grown[1..], &host);
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    const walked = try answerWalk(&state, .full, testToken(2), &.{});
    var head: ?ArchivedRead = null;
    for (walked.slice()) |effect| switch (effect) {
        .read_archived => |read| head = read,
        else => {},
    };
    try std.testing.expect(head != null and head.?.from == .head);
    _ = try step(&state, .{ .archived = .{ .read = head.?, .page = null } });
    try std.testing.expect(state.archived.retry != null);
    try std.testing.expect(state.archived.reanchor);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const retained = (try Lines.at(arena.allocator(), &state, 0, 80, .{}, 0)).?;
    try std.testing.expectEqual(Target{ .open = host[0].reference }, retained.target.?);

    const quiet = try step(&state, .{ .tick = state.now_ms });
    try std.testing.expectEqual(@as(usize, 0), countReads(quiet));
    const retried = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    try std.testing.expectEqual(@as(usize, 1), countReads(retried));
    try serveWindow(&state, &grown, retried);
    try std.testing.expect(state.archived.retry == null and !state.archived.reanchor);
    try std.testing.expect(state.find(newer.reference) != null);
    try expectWindowMatchesHost(&state, &grown);
}

test "at a short height a page of margin keeps a scroll of one margin from reading again" {
    var refs: [200][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "h{d:0>5}", .{at}) catch unreachable;
    var host: [200]Listed = undefined;
    for (0..host.len) |index| {
        const key: u64 = host.len - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 10 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindowWith(archived_page_rows, &state, &host, effects);
    try std.testing.expectEqual(@as(usize, archived_page_rows), heldArchived(&state));

    for (0..archived_page_rows - 11) |_| try std.testing.expectEqual(@as(usize, 0), countReads(try selectRowBelow(&state, 1)));
    const asked = try selectRowBelow(&state, 1);
    try std.testing.expectEqual(@as(usize, 1), countReads(asked));
    try serveWindowWith(archived_page_rows, &state, &host, asked);
    for (0..10) |_| try std.testing.expectEqual(@as(usize, 0), countReads(try selectRowBelow(&state, 1)));
}

test "wheel scrolling through the Archived window reads each page edge, stays bounded and matches the Host" {
    var refs: [1200][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "w{d:0>5}", .{at}) catch unreachable;
    var host: [1200]Listed = undefined;
    for (0..host.len) |index| {
        const key: u64 = host.len - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    const page = archived_page_rows;
    const height: usize = 10;
    state.size = .{ .width = 80, .height = height };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindowWith(page, &state, &host, effects);
    var top_ref = state.rows.items[state.order.items[0]].reference;
    var most: usize = 0;
    var reads: usize = 0;
    for (0..50) |_| {
        const at = position(&state, top_ref) orelse return error.TestExpectedEqual;
        const next = @min(at + 4, state.order.items.len -| 1);
        top_ref = state.rows.items[state.order.items[next]].reference;
        const asked = try step(&state, .{ .viewport = drawnScroll(&state, .{ .first = next, .end = next + height }, .below).? });
        try std.testing.expect(countReads(asked) <= 1);
        reads += countReads(asked);
        try serveWindowWith(page, &state, &host, asked);
        most = @max(most, heldArchived(&state));
    }
    try std.testing.expectEqual(@as(u64, 1200 - 200), archiveSeqOf(&state, top_ref));
    try std.testing.expectEqual(@as(usize, 5), reads);
    try std.testing.expect(state.archived.more_below);
    for (0..50) |_| {
        const at = position(&state, top_ref) orelse return error.TestExpectedEqual;
        const next = at -| 4;
        top_ref = state.rows.items[state.order.items[next]].reference;
        const asked = try step(&state, .{ .viewport = drawnScroll(&state, .{ .first = next, .end = next + height }, .above).? });
        try std.testing.expect(countReads(asked) <= 1);
        try serveWindowWith(page, &state, &host, asked);
        most = @max(most, heldArchived(&state));
    }
    try std.testing.expectEqual(@as(u64, 1200), archiveSeqOf(&state, top_ref));
    try std.testing.expect(state.archived.at_head);
    try std.testing.expect(most <= 6 * page + 2 * height);
    try expectWindowMatchesHost(&state, &host);
}

test "Down past the end of the held Archived rows reads the next page and keeps moving" {
    var refs: [200][6]u8 = undefined;
    for (&refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "d{d:0>5}", .{at}) catch unreachable;
    var host: [200]Listed = undefined;
    for (0..host.len) |index| {
        const key: u64 = host.len - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    const page = archived_page_rows;
    state.size = .{ .width = 80, .height = 10 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindowWith(page, &state, &host, effects);
    for (1..150) |want| {
        try serveWindowWith(page, &state, &host, try selectRowBelow(&state, 1));
        try std.testing.expectEqual(@as(u64, 200 - want), archiveSeqAt(&state, selectedAt(&state)));
    }
    try std.testing.expect(heldArchived(&state) > page);
}

fn archivedWheelFixture(refs: *[1200][6]u8, host: *[1200]Listed) !State {
    for (refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "x{d:0>5}", .{at}) catch unreachable;
    for (0..host.len) |index| {
        const key: u64 = host.len - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    errdefer testRelease(&state);
    state.size = .{ .width = 80, .height = 10 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindowWith(archived_page_rows, &state, host, effects);
    return state;
}

fn wheelRows(state: *State, host: []const Listed, top_ref: *Reference, down: bool) !usize {
    const at = position(state, top_ref.*) orelse return error.TestExpectedEqual;
    const next = if (down) @min(at + 4, state.order.items.len -| 1) else at -| 4;
    top_ref.* = state.rows.items[state.order.items[next]].reference;
    const asked = try step(state, .{ .viewport = drawnScroll(state, .{ .first = next, .end = next + 10 }, if (down) .below else .above).? });
    try serveWindowWith(archived_page_rows, state, host, asked);
    return countReads(asked);
}

test "archived window stays bounded on a terminal taller than the rows it reads around the person" {
    const total = 12 * max_screen_rows;
    const refs = try std.testing.allocator.alloc([6]u8, total);
    defer std.testing.allocator.free(refs);
    const host = try std.testing.allocator.alloc(Listed, total);
    defer std.testing.allocator.free(host);
    for (refs, 0..) |*ref, at| _ = std.fmt.bufPrint(ref, "t{d:0>5}", .{at}) catch unreachable;
    for (0..total) |index| {
        const key: u64 = total - index;
        host[index] = session(&refs[index], .{ .stopped = .{ .since = test_now_s - key, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = key });
    }
    var state = try opened(&.{});
    defer testRelease(&state);
    const height = 2 * max_view_rows;
    state.size = .{ .width = 80, .height = height };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindowRounds(window_test_page, 64, &state, host, effects);
    const bound = max_view_rows + 6 * max_screen_rows + 2 * window_test_page;
    var most: usize = 0;
    var top: Reference = state.rows.items[state.order.items[0]].reference;
    for (0..total / 64 + 8) |_| {
        const at = position(&state, top) orelse return error.TestExpectedEqual;
        const next = @min(at + 64, state.order.items.len -| 1);
        top = state.rows.items[state.order.items[next]].reference;
        const line = Lines.lineOf(&state, next);
        const asked = try step(&state, .{ .viewport = drawnScroll(&state, .{ .first = line, .end = line + height }, .below).? });
        try serveWindowRounds(window_test_page, 64, &state, host, asked);
        most = @max(most, heldArchived(&state));
    }
    try std.testing.expect(!state.archived.more_below);
    try std.testing.expect(most <= bound);
}

test "archived window: a long wheel scroll after a selection holds the shown rows, not every row from the selection down" {
    var refs: [1200][6]u8 = undefined;
    var host: [1200]Listed = undefined;
    var state = try archivedWheelFixture(&refs, &host);
    defer testRelease(&state);
    for (0..4) |_| try serveWindowWith(archived_page_rows, &state, &host, try press(&state, .next));
    var top_ref = state.rows.items[state.order.items[0]].reference;
    var most: usize = 0;
    for (0..250) |_| {
        _ = try wheelRows(&state, &host, &top_ref, true);
        most = @max(most, heldArchived(&state));
    }
    try std.testing.expect(most <= 6 * @as(usize, archived_page_rows) + 2 * 10);
    try std.testing.expect(state.viewport != null);
}

test "archived window: a selection move after a wheel scroll releases the wheel's rows and focuses the selection" {
    var refs: [1200][6]u8 = undefined;
    var host: [1200]Listed = undefined;
    var state = try archivedWheelFixture(&refs, &host);
    defer testRelease(&state);
    for (0..4) |_| try serveWindowWith(archived_page_rows, &state, &host, try press(&state, .next));
    var top_ref = state.rows.items[state.order.items[0]].reference;
    for (0..20) |_| _ = try wheelRows(&state, &host, &top_ref, true);
    try std.testing.expect(state.viewport != null);
    try serveWindowWith(archived_page_rows, &state, &host, try press(&state, .next));
    try std.testing.expectEqual(@as(?Viewport, null), state.viewport);
    const at = selectedAt(&state);
    try std.testing.expectEqual(Focus{ .first = at, .end = at + 1 }, archivedFocus(&state));
}

test "archived window: a trim that drops the selected row, then Down, selects from the shown rows" {
    var refs: [1200][6]u8 = undefined;
    var host: [1200]Listed = undefined;
    var state = try archivedWheelFixture(&refs, &host);
    defer testRelease(&state);
    for (0..4) |_| try serveWindowWith(archived_page_rows, &state, &host, try press(&state, .next));
    var top_ref = state.rows.items[state.order.items[0]].reference;
    for (0..100) |_| _ = try wheelRows(&state, &host, &top_ref, true);
    const span = (state.viewport orelse return error.TestExpectedEqual).archived;
    try std.testing.expectEqual(@as(?usize, null), position(&state, state.cursor.selected.session));
    const shown_top = position(&state, span.first) orelse return error.TestExpectedEqual;
    try serveWindowWith(archived_page_rows, &state, &host, try press(&state, .next));
    try std.testing.expectEqual(shown_top, selectedAt(&state));
}

fn sUI132ArchivedTrimCase() !void {
    var refs: [1200][6]u8 = undefined;
    var host: [1200]Listed = undefined;
    var state = try archivedWheelFixture(&refs, &host);
    defer testRelease(&state);
    for (0..4) |_| try serveWindowWith(archived_page_rows, &state, &host, try press(&state, .next));
    const selected = state.cursor.selected.session;
    const selected_row = state.find(selected) orelse return error.TestExpectedEqual;
    const selected_key = selected_row.archive_seq orelse return error.TestExpectedEqual;
    var top_ref = state.rows.items[state.order.items[0]].reference;
    for (0..100) |_| _ = try wheelRows(&state, &host, &top_ref, true);
    const span = (state.viewport orelse return error.TestExpectedEqual).archived;
    try std.testing.expectEqual(@as(?usize, null), position(&state, selected));
    try std.testing.expect(state.find(selected) != null);

    _ = try step(&state, .{ .conversation = span.first });
    try std.testing.expectEqualSlices(u8, &selected, &state.cursor.selected.session);
    try std.testing.expectEqualSlices(u8, &span.first, &state.conversing.?);
    try commit(std.testing.allocator, &state, .{ .delta = .changed, .since = testToken(2) });
    try std.testing.expectEqualSlices(u8, &selected, &state.cursor.selected.session);
    try std.testing.expectEqual(state.find(selected).?.archive_seq, selected_key);

    var changed = false;
    for (&host) |*row| if (std.mem.eql(u8, &row.reference, &selected)) {
        row.archive_state = .active;
        row.archive_seq = null;
        changed = true;
        break;
    };
    try std.testing.expect(changed);
    var head_rows: [archived_page_rows]Listed = undefined;
    var head_count: usize = 0;
    for (host) |row| if (row.archive_state == .archived and head_count < head_rows.len) {
        head_rows[head_count] = row;
        head_count += 1;
    };
    try std.testing.expect(head_count != 0);
    var effects: Effects = .{};
    readArchived(&state, &effects, .head);
    const read = effects.slice()[0].read_archived;
    const head = ArchivedPage{
        .since = testToken(0),
        .rows = head_rows[0..head_count],
        .first = head_rows[0].archive_seq,
        .last = head_rows[head_count - 1].archive_seq,
        .more_above = false,
        .more_below = true,
    };
    _ = try step(&state, .{ .archived = .{ .read = read, .page = head } });
    try std.testing.expect(state.cursor.selected == .none);
    try std.testing.expectEqualSlices(u8, &span.first, &state.conversing.?);
    try std.testing.expect(selected_key >= head.last.?);
}

test "archived window: a viewport's lines map to rows past a pinned gap" {
    var refs: [1200][6]u8 = undefined;
    var host: [1200]Listed = undefined;
    var state = try archivedWheelFixture(&refs, &host);
    defer testRelease(&state);
    for (state.order.items[0..3], 0..) |index, i| state.rows.items[index].pin_order = 3 - i;
    try arrange(&state);
    try std.testing.expectEqual(@as(?usize, 3), Lines.gapAt(&state));
    _ = try step(&state, .{ .viewport = drawnScroll(&state, .{ .first = 2, .end = 6 }, .below).? });
    try std.testing.expectEqual(Focus{ .first = 2, .end = 5 }, archivedFocus(&state));
}

test "the Archived view lists Sessions flat in the Host's order, with no nesting and no pins first" {
    const parent = session("p00001", .{ .stopped = .{ .since = test_now_s - 30, .cause = .stop } }, .{ .label = "parent", .archive_state = .archived, .archive_seq = 30 });
    const pinned = session("q00002", .{ .stopped = .{ .since = test_now_s - 20, .cause = .stop } }, .{ .label = "pinned", .archive_state = .archived, .archive_seq = 20 });
    const child = session("c00003", .{ .stopped = .{ .since = test_now_s - 10, .cause = .stop } }, .{ .label = "child", .archive_state = .archived, .archive_seq = 10 });
    const host = [_]Listed{ parent, pinned, child };
    var state = try opened(&.{});
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 24 };
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &host, effects);
    try std.testing.expectEqual(host.len, state.order.items.len);
    for (host, 0..) |want, at| {
        const index = state.order.items[at];
        try std.testing.expectEqualSlices(u8, &want.reference, &state.rows.items[index].reference);
        try std.testing.expectEqual(@as(?u32, null), state.nodes.items[index].logical_parent);
    }
}

test "archive failure and unconfirmed requests stay visible and surface recoverable errors" {
    const row = session("aaaaaa", .{ .idle = ago(1) }, .{ .label = "kept" });
    var state = try opened(&.{row});
    defer testRelease(&state);
    const archive: Event = .{ .conversed = .{ .reference = row.reference, .work = .idle, .input = .{ .archive = .active } } };
    var effects = try step(&state, archive);
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    _ = try step(&state, .{ .mutation = .{ .origin = effects.slice()[0].archive.origin, .outcome = .{ .failed = "archive_pending" } } });
    try std.testing.expect(std.mem.indexOf(u8, state.notice.?.text(), "not archived: archive_pending") != null);
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    effects = try step(&state, archive);
    _ = try step(&state, .{ .mutation = .{ .origin = effects.slice()[0].archive.origin, .outcome = .{ .unconfirmed = "saved-handle" } } });
    try expectNotice(&state, "! aaaaaa archive unconfirmed · details on exit");
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    effects = try step(&state, archive);
    for (effects.slice()) |effect| try std.testing.expect(effect != .archive);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeDeparture(&state, null, &output.writer);
    try std.testing.expectEqualStrings("rui: Archive for aaaaaa is unconfirmed. Check with rui request inspect saved-handle\n" ++
        "Resending can stop newer work. To resend, run rui request recover saved-handle\n", output.written());
}

test "archive tab switches keep the roster traversal and its pages" {
    var rows: [max_page_rows + 1]Listed = undefined;
    for (&rows, 0..) |*row, at| row.* = session(&.{ 'a', 'a', 'a', 'a', 'a', '0' + @as(u8, @intCast(at)) }, .{ .idle = ago(1) }, .{ .label = "kept" });
    var state = try opened(&rows);
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = rows[0..max_page_rows], .answer = null } } });
    try std.testing.expectEqual(max_page_rows, state.walk.pending.items.len);
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try changeArchiveView(&state, .active, &effects);
    _ = try respond(&state, .full, testToken(2), &rows);
    try std.testing.expectEqual(rows.len, state.rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.walk.pending.items.len);
    for (rows) |row| try std.testing.expect(state.find(row.reference) != null);
    try std.testing.expectEqual(testToken(2), state.walk.token().?);
}

test "archive tab switches keep an unanswered not_modified roster walk" {
    const row = session("aaaaaa", .{ .idle = ago(1) }, .{ .label = "kept" });
    var state = try opened(&.{row});
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try changeArchiveView(&state, .active, &effects);
    _ = try respond(&state, .not_modified, testToken(1), &.{});
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    try std.testing.expectEqual(testToken(1), state.walk.token().?);
    _ = try refresh(&state, .full, testToken(2), &.{row});
    try std.testing.expect(state.find(row.reference) != null);
    try std.testing.expectEqual(testToken(2), state.walk.token().?);
}

test "overview mutations settle once by origin across duplicate delivery and replacement" {
    const ref = "k7m2qx".*;
    for ([_]struct { input: ConversationInput, kind: RequestKind }{
        .{ .input = .{ .pin = true }, .kind = .pin },
        .{ .input = .{ .pin = false }, .kind = .unpin },
        .{ .input = .{ .archive = .active }, .kind = .archive },
        .{ .input = .unarchive, .kind = .unarchive },
        .{ .input = .{ .stop = true }, .kind = .stop },
        .{ .input = .{ .stop_action = 9 }, .kind = .stop_action },
    }) |case| {
        var state = try testState();
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        const ask: Event = .{ .conversed = .{ .reference = ref, .work = .working, .input = case.input } };
        var previous: ?Event = null;
        for (0..2) |_| {
            const issued = (try step(&state, ask)).slice()[0];
            const origin = switch (issued) {
                inline .pin, .archive, .stop, .stop_action => |command| command.origin,
                else => return error.MissingAction,
            };
            try std.testing.expectEqual(testToken(0).instance, origin.instance.?);
            try std.testing.expectEqual(@as(u64, 1), origin.visit);
            var other_host = origin;
            other_host.instance = @splat(2);
            var other_visit = origin;
            other_visit.visit += 1;
            for ([_]RequestOrigin{ other_host, other_visit }) |wrong| {
                const skipped = try step(&state, .{ .mutation = .{ .origin = wrong, .outcome = .{ .failed = "wrong" } } });
                try expectEffects(&.{}, skipped);
                try std.testing.expect(skipped.archive_answered == null and state.noticeShown() == null);
            }
            if (previous) |old| {
                try std.testing.expect(old.mutation.origin.serial != origin.serial);
                const skipped = try step(&state, old);
                try expectEffects(&.{}, skipped);
                try std.testing.expect(skipped.archive_answered == null);
            }
            try std.testing.expect(requestStatus(&state, case.kind, ref) == .pending);
            const result: Event = .{ .mutation = .{ .origin = origin, .outcome = .completed } };
            const settled = try step(&state, result);
            try std.testing.expectEqual(issued == .archive, settled.archive_answered != null);
            try std.testing.expect(requestStatus(&state, case.kind, ref) == null);
            const twice = try step(&state, result);
            try expectEffects(&.{}, twice);
            try std.testing.expect(twice.archive_answered == null);
            previous = result;
        }
    }
}

test "an admitted archive keeps its origin through a new Host, a new visit and departure" {
    const ref = "k7m2qx".*;
    for ([_]bool{ false, true }) |left| {
        var state = try testState();
        defer testRelease(&state);
        _ = try step(&state, .{ .composer_admitted = ref });
        const ask: Event = .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .archive = .active } } };
        const origin = try expectCommand(.archive, .{ .reference = ref }, try step(&state, ask));
        try std.testing.expectEqual(@as(u64, 1), origin.visit);
        _ = try step(&state, .{ .host = .{ .instance = @splat(2), .started_at = test_now_s, .slots = 2, .slots_in_use = 0 } });
        _ = try step(&state, .{ .conversation = null });
        _ = try step(&state, .{ .conversation = ref });
        try std.testing.expect(state.resident_visit != origin.visit);
        if (left) _ = try step(&state, .leave);
        const result: Event = .{ .mutation = .{ .origin = origin, .outcome = .{ .accepted = "archive-receipt" } } };
        const settled = try step(&state, result);
        try std.testing.expect(settled.archive_answered == null);
        try std.testing.expectEqual(if (left) @as(?RequestStatus, .accepted) else null, requestStatus(&state, .archive, ref));
        try expectEffects(&.{}, try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .failed = "duplicate" } } }));
        if (left) {
            var receipt: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer receipt.deinit();
            try writeDeparture(&state, null, &receipt.writer);
            try std.testing.expectEqualStrings("rui: Archive for k7m2qx was accepted and is pending. Check with rui request inspect archive-receipt\n", receipt.written());
        }
    }
}

test "configure completion only settles its own reservation and remembers that choice once" {
    var state = try testState();
    defer testRelease(&state);
    const ref = "k7m2qx".*;
    const provider = connection.Name.parse("codex").?;
    const reserve: Event = .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .reserve = .{ .text = "effort: high", .remember = .{ .connection = provider, .revision = 8 } } } } } };
    const first = (try step(&state, reserve)).intent_admission.reserved;
    var result: Event = .{ .conversed = .{ .reference = ref, .work = .idle, .input = .{ .configure = .{ .completed = .{ .origin = first, .completion = .{ .outcome = .{ .accepted = .{ .store = try .from("/store-a"), .choice = .{ .connection = provider, .model = try .from("example"), .effort = .high } } } } } } } } };
    try std.testing.expect((try step(&state, result)).remember_chat != null);
    const second = (try step(&state, reserve)).intent_admission.reserved;
    try std.testing.expect((try step(&state, result)).remember_chat == null);
    _ = try step(&state, .{ .mutation = .{ .origin = second, .outcome = .completed } });
    try std.testing.expect(requestStatus(&state, .configure, ref) == .pending);
    result.conversed.input.configure.completed.origin = second;
    _ = try step(&state, .leave);
    try std.testing.expect((try step(&state, result)).remember_chat != null);
    try std.testing.expect((try step(&state, result)).remember_chat == null);
    try std.testing.expect(requestStatus(&state, .configure, ref) == .done);
}

test "conversation archive uses exact unlisted Session at once and shares guards and ledger" {
    const ref = "k7m2qx".*;
    for ([_]Kind{ .idle, .working, .approval }) |work| {
        var state = try testState();
        defer testRelease(&state);
        const archive: Event = .{ .conversed = .{ .reference = ref, .work = work, .input = .{ .archive = .active } } };
        const origin = try expectCommand(.archive, .{ .reference = ref }, try step(&state, archive));
        try expectEffects(&.{}, try step(&state, archive));
        try std.testing.expectEqual(@as(usize, 1), state.request_count);
        _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "saved-handle" } } });
        try expectEffects(&.{}, try step(&state, archive));
        try std.testing.expectEqual(@as(usize, 1), state.request_count);
    }
    for ([_]ArchiveState{ .archived, .archiving }) |archive| {
        var state = try testState();
        defer testRelease(&state);
        try expectEffects(&.{}, try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .archive = archive } } }));
        try std.testing.expect(state.notice == null);
        try std.testing.expectEqual(@as(usize, 0), state.request_count);
    }
}

test "upgrade holds settle accepted archive restore and stop completions without readmission" {
    const ref = "aaaaaa".*;
    const cases = [_]struct { outcome: MutationOutcome, status: RequestStatus }{
        .{ .outcome = .{ .accepted = "saved-handle" }, .status = .accepted },
        .{ .outcome = .completed, .status = .done },
        .{ .outcome = .{ .failed = "refused" }, .status = .failed },
        .{ .outcome = .{ .unconfirmed = "saved-handle" }, .status = .unknown },
        .{ .outcome = .{ .not_sent = "saved-handle" }, .status = .not_sent },
    };
    for ([_]bool{ false, true }) |blocked| for ([_]bool{ false, true }) |left| {
        for ([_]RequestKind{ .archive, .unarchive, .stop }) |kind| for (cases) |case| {
            var state = try testState();
            defer testRelease(&state);
            const origin = state.request(kind, ref).?;
            state.left = left;
            state.upgrade.after = if (blocked) .blocked else .reobserving;
            try expectEffects(&.{}, try step(&state, .{ .mutation = .{ .origin = origin, .outcome = case.outcome } }));
            const retained = left or case.outcome == .unconfirmed or case.outcome == .not_sent;
            try std.testing.expectEqual(@as(usize, @intFromBool(retained)), state.request_count);
            if (retained) {
                try std.testing.expectEqual(case.status, state.requests[0].status);
                if (case.outcome == .unconfirmed or case.outcome == .not_sent or case.outcome == .accepted)
                    try std.testing.expectEqualStrings("saved-handle", state.requests[0].text.slice());
            }
        };
    };
}

test "a model list Rui cannot read says so; any other failure is no answer" {
    try std.testing.expectEqual(ModelsRead.invalid, ModelsRead.failed(error.InvalidModelList));
    try std.testing.expectEqual(ModelsRead.invalid, ModelsRead.failed(error.ResponseTooLarge));
    try std.testing.expectEqual(ModelsRead.invalid, ModelsRead.failed(error.InvalidResponse));
    try std.testing.expectEqual(ModelsRead.unanswered, ModelsRead.failed(error.ConnectionResetByPeer));
}

test "an Upgrade's end lists again at once, whatever it leaves Host intents" {
    var state: State = undefined;
    try testInit(&state, .{ .home = "/h" });
    defer testRelease(&state);
    for ([_]session_upgrade.Outcome{ .unchanged, .incompatible, .unchanged, .compatible }, [_]session_upgrade.After{ .reobserving, .blocked, .blocked, .reobserving }) |outcome, after| {
        _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        try std.testing.expect(state.link.link == .held);
        _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = outcome } } });
        try std.testing.expect(state.upgrade.after == after and state.link.link != .held);
    }
}

test "a saved MCP running line fits overview rows without narrowing its saved bound" {
    const description = "a" ++ comptime repeated("é", 99) ++ "z";
    const running: WorkState = .{ .tool = .{
        .since = test_now_s - 75,
        .call = 0,
        .description = bounded(session_work.max_description_bytes, description),
        .running = 1,
        .approvals = 0,
    } };
    var state = try opened(&.{session("k7m2qx", running, .{ .label = "Fetch the page" })});
    defer testRelease(&state);
    for (20..241) |width| {
        const text = try screenText(&state, @intCast(width), 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try std.testing.expect(session_line.cells(line, .unicode) <= width);
    }
    try std.testing.expectEqualStrings(description, state.rows.items[0].state.tool.description.?.slice());
}

fn projectionCase0() !void {
    var rows: [kind_cases.len * 2 + 4]Listed = undefined;
    for (kind_cases, 0..) |case, at| {
        for (0..2) |owner| {
            const ref: Reference = .{ 'k', '0' + @as(u8, @intCast(at)), '0', '0', '0', '0' + @as(u8, @intCast(owner)) };
            var work = case.state;
            switch (work) {
                .retrying => |*retry| {
                    retry.since = test_now_s - 60;
                    retry.due_at_ms = (test_now_s + 10) * 1000;
                },
                inline else => |*value| value.since = test_now_s - 60,
            }
            rows[at * 2 + owner] = session(&ref, work, .{ .label = "row", .yours = owner == 1 });
        }
    }
    rows[20] = session("newwrk", .{ .working = ago(1) }, .{ .label = "new work" });
    rows[21] = session("newend", .{ .idle = ago(1) }, .{ .label = "new end" });
    rows[22] = session("oldque", .{ .pending = ago(120) }, .{ .label = "old queue" });
    rows[23] = session("dueque", .{ .retrying = .{ .since = test_now_s - 120, .due_at_ms = (test_now_s - 2) * 1000, .cause = .{}, .attempt = 1 } }, .{ .label = "due queue" });
    var state = try opened(&rows);
    defer testRelease(&state);
    const expected = [_][]const u8{
        "newend", "newwrk",
        "k00000", "k00001",
        "k10000", "k10001",
        "k20000", "k20001",
        "k30000", "k30001",
        "k40000", "k40001",
        "k50000", "k50001",
        "k60000", "k60001",
        "k70000", "k70001",
        "k80000", "k80001",
        "k90000", "k90001",
        "dueque", "oldque",
    };
    try std.testing.expectEqual(expected.len, state.order.items.len);
    for (expected, state.order.items) |ref, at| try std.testing.expectEqualStrings(ref, &state.rows.items[at].reference);
    var waiting = rows[8];
    waiting.state.tool.approvals = 1;
    waiting.actions.decide = 1;
    _ = try refresh(&state, .changed, testToken(2), &.{waiting});
    try std.testing.expectEqualStrings("newend", &state.rows.items[state.order.items[0]].reference);
}

fn sUI132RefreshCase() !void {
    const a = session("aaaaaa", .{ .working = ago(1) }, .{ .label = "A" });
    const b = session("bbbbbb", .{ .working = ago(2) }, .{ .label = "B" });
    const c = session("cccccc", .{ .working = ago(3) }, .{ .label = "C" });
    var state = try opened(&.{ a, b, c });
    defer testRelease(&state);
    _ = try press(&state, .next);
    _ = try refresh(&state, .full, testToken(2), &.{ a, c });
    try std.testing.expect(state.cursor.selected == .none);
    _ = try refresh(&state, .full, testToken(3), &.{a});
    try std.testing.expect(state.cursor.selected == .none);
    _ = try refresh(&state, .full, testToken(4), &.{ a, b });
    try std.testing.expect(state.cursor.selected == .none);
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .next } } });
    try expectSelected(&state, &a.reference);
    _ = try press(&state, .first);
    try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
    _ = try press(&state, .last);
    try std.testing.expectEqual(Selection.settings, state.cursor.selected);
    var empty = try opened(&.{});
    defer testRelease(&empty);
    try std.testing.expectEqual(Selection.new_session, empty.cursor.selected);
}

fn projectionCase1() !void {
    var listed = session("asking", .{ .approval = ago(1) }, .{ .first_action = 7, .label = "Superseded" });
    listed.actions = .{ .stop = false, .decide = null };
    const genuine = session("real00", .{ .approval = ago(100) }, .{ .first_action = 8, .label = "Genuine" });
    var state = try opened(&.{ listed, genuine });
    defer testRelease(&state);
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Superseded").? < std.mem.indexOf(u8, text, "Genuine").?);
    const row = state.find("asking".*).?;
    try std.testing.expectEqual(session_work.Standing.needs_you, session_work.standing(row.state, false));
    state.cursor.selected = .{ .session = row.reference };
    try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .{ .action = .stop } } }));
    try std.testing.expect(!conversation(&state, row.reference, row.actions.stop).stoppable);
}

fn projectionCase2() !void {
    const protocol = @import("protocol.zig");
    var source: protocol.SessionRow = .{};
    try source.reference.set("k7m2qx");
    try source.workspace.set("/work/rui/");
    source.read_version = testToken(1);
    source.work = .{ .state = .{ .approval = ago(1) }, .turn = 1, .operation = 2, .actions = .{ .stop = true, .interrupt = .{ .turn = 1, .operation = 2 }, .decide = null } };
    var state = try opened(&.{Listed.of(&source)});
    defer testRelease(&state);
    const row = @constCast(state.find("k7m2qx".*).?);
    try std.testing.expect(std.meta.eql(source.work.core(), row.work()));
    var observed = source.work.core();
    observed.actions.interrupt = null;
    settleRow(&state, row, .{ .read_version = testToken(2), .work = observed });
    try std.testing.expect(std.meta.eql(observed, row.work()));
}

test "overview quiet rows: a chat never written in recedes unless it needs you, in every kind, stop, selection, width and depth" {
    const Stop = enum { none, pending, unconfirmed };
    const cases = .{
        .{ kind_cases[0].state, false },
        .{ kind_cases[1].state, false },
        .{ kind_cases[2].state, false },
        .{ kind_cases[3].state, false },
        .{ kind_cases[4].state, false },
        .{ kind_cases[5].state, true },
        .{ kind_cases[6].state, false },
        .{ kind_cases[7].state, false },
        .{ kind_cases[8].state, true },
        .{ kind_cases[9].state, false },
        .{ WorkState{ .tool = .{ .since = test_now_s, .call = 0, .description = null, .running = 1, .approvals = 1 } }, true },
    };
    comptime std.debug.assert(cases.len == std.enums.values(Kind).len + 1);
    inline for (cases) |case| for (std.enums.values(Stop)) |stop| for ([_]bool{ false, true }) |wrote| for ([_]bool{ false, true }) |selected| for ([_]u16{ 46, 140 }) |width| for ([_]Caps.Depth{ .direct, .indexed, .none }) |depth| {
        const caps: Caps = .{ .depth = depth };
        const listed = session("k7m2qx", case[0], .{ .label = "Quiet row", .yours = wrote });
        var state = try opened(&.{listed});
        defer testRelease(&state);
        const stoppable_kind = switch (std.meta.activeTag(case[0])) {
            .pending, .working, .retrying, .tool, .approval => true,
            else => false,
        };
        if (stop != .none) {
            if (!stoppable_kind) continue;
            state.cursor.selected = .{ .session = listed.reference };
            const origin = try expectCommand(.stop, listed.reference, try press(&state, .stop));
            if (stop == .unconfirmed) _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "stop-handle" } } });
            try std.testing.expect(state.openStop(listed.reference) != null);
        }
        state.cursor.selected = if (selected) .{ .session = listed.reference } else .new_session;
        const quiet = !wrote and !case[1];
        try std.testing.expectEqual(quiet, classOf(&state, state.find(listed.reference).?).quiet);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const first = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), width, caps, 0)).?;
        const name = try styleOf(first.segments, "Quiet row");
        try std.testing.expect(!name.bold);
        try std.testing.expectEqual(Colour.normal, name.colour);
        for (first.segments) |segment| try std.testing.expectEqual(quiet, segment.style.dim);
    };
    var empty = try opened(&.{session("newone", .{ .idle = ago(0) }, .{ .first = null })});
    defer testRelease(&empty);
    _ = try step(&empty, .{ .conversation = "newone".* });
    try std.testing.expect(!classOf(&empty, empty.find("newone".*).?).quiet);
}

test "overview long name truncates while mark and state age remain visible" {
    const name = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij";
    const listed = session("k7m2qx", .{ .finished = ago(19) }, .{ .label = name });
    var state = try opened(&.{listed});
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const first = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), 40, .{}, 0)).?.segments;
    try std.testing.expectEqualStrings("   abcdefghijklmnopqrstuvwxyzABCDE… now ", try segmentText(arena.allocator(), first));
    try testWalkTo(&state, true);
    const faded = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), 40, .{}, 0)).?.segments;
    try std.testing.expectEqual(Colour.normal, (try styleOf(faded, "abcdefghijklmnopqrstuvwxyzABCDE…")).colour);
}

test "overview Footer reserves the Upgrade cancellation key before clipping progress" {
    var state = try opened(&.{});
    defer testRelease(&state);
    const found: upgrade_status.Found = .{ .host = .{ .running = 20 } };
    const cases = [_]struct { run: upgrade_status.Run, right: []const u8 }{
        .{ .run = .checking, .right = "esc cancels" },
        .{ .run = .{ .installing = .{ .found = found, .step = .preparing } }, .right = "esc cancels" },
        .{ .run = .{ .installing = .{ .found = found, .step = .publishing } }, .right = "" },
        .{ .run = .{ .installing = .{ .found = found, .step = .restarting } }, .right = "" },
        .{ .run = .cancelling, .right = "esc cancels" },
        .{ .run = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } }, .right = "" },
    };
    for (cases) |case| {
        state.upgrade.run = case.run;
        try std.testing.expectEqualStrings(case.right, footerRight(&state));
    }
}

const TestModelOpening = enum { settings_click, settings_enter, session_click, session_enter, resumed };

fn openModelConsumer(state: *State, opening: TestModelOpening) !Effects {
    return switch (opening) {
        .settings_click => step(state, .{ .clicked = .{ .target = .settings } }),
        .settings_enter => blk: {
            _ = try press(state, .last);
            break :blk submit(state);
        },
        .session_click => clickRow(state, "models".*),
        .session_enter => blk: {
            _ = try press(state, .first);
            _ = try press(state, .next);
            _ = try press(state, .next);
            break :blk submit(state);
        },
        .resumed => step(state, .{ .open = "models".* }),
    };
}

test "Host facts ticks check the shared catalog without a Session change or another live request" {
    var state = try opened(&.{session("models", .{ .finished = ago(1) }, .{})});
    defer testRelease(&state);
    for ([_]bool{ true, false }) |pending| {
        _ = try step(&state, .{ .models = .{ .menu = .{ .entries = true, .catalog_refreshing = pending } } });
        state.facts_due_ms = state.now_ms;
        const polled = try tickPast(&state, state.now_ms);
        try expectEffects(if (pending) &.{.{ .list_models = .snapshot }} else &.{}, polled);
        try std.testing.expect(models(&state, &.{}).ready);
    }
}

test "shared model reads are admitted by core openings and deduplicated across failed loading and complete answers" {
    for (std.enums.values(TestModelOpening)) |opening| {
        var state = try opened(&.{session("models", .{ .finished = ago(1) }, .{})});
        defer testRelease(&state);
        const show: Effect = switch (opening) {
            .settings_click, .settings_enter => .open_settings,
            else => .{ .open = .{ .reference = "models".* } },
        };
        try expectEffects(&.{ show, .{ .list_models = .list } }, try openModelConsumer(&state, opening));
        try std.testing.expect(!models(&state, &.{}).ready);
        try expectEffects(&.{show}, try openModelConsumer(&state, opening));
        for ([_]ModelsRead{ .invalid, .unanswered }) |answer| {
            try expectEffects(&.{}, try step(&state, .{ .models = answer }));
            try std.testing.expect(models(&state, &.{}).ready);
            try expectEffects(&.{ show, .{ .list_models = .list } }, try openModelConsumer(&state, opening));
            try expectEffects(&.{show}, try openModelConsumer(&state, opening));
        }
        try expectEffects(&.{}, try step(&state, .{ .models = .{ .menu = MenuFacts{ .loading = true } } }));
        try std.testing.expect(models(&state, &.{}).menu != null and !models(&state, &.{}).ready);
        try expectEffects(&.{ show, .{ .list_models = .list } }, try openModelConsumer(&state, opening));
        try expectEffects(&.{show}, try openModelConsumer(&state, opening));
        try expectEffects(&.{}, try step(&state, .{ .models = .{ .menu = MenuFacts{ .loading = true } } }));
        try expectEffects(&.{ .{ .list = .{ .since = testToken(1), .archive = .active } }, .{ .list_models = .snapshot } }, try tickPast(&state, testLinkDue(&state)));
        try expectEffects(&.{show}, try openModelConsumer(&state, opening));
        try expectEffects(&.{}, try step(&state, .{ .models = .{ .menu = MenuFacts{ .entries = true } } }));
        try std.testing.expect(models(&state, &.{}).ready);
        try expectEffects(&.{ show, .{ .list_models = .list } }, try openModelConsumer(&state, opening));
        try expectEffects(&.{show}, try openModelConsumer(&state, opening));
        const revision = models(&state, &.{}).revision;
        try expectEffects(&.{}, try step(&state, .leave));
        try expectEffects(&.{.{ .open = .{ .reference = "models".* } }}, try step(&state, .{ .open = "models".* }));
        try std.testing.expect(models(&state, &.{}).revision > revision);
    }
}

test "shared model reads respect every Upgrade hold for opening and loading retries then resume after reobservation" {
    const Hold = enum { active, checking, reobserving, blocked };
    const ReadState = enum { unread, invalid, unanswered, loading, complete };
    for (std.enums.values(Hold)) |hold| for (std.enums.values(ReadState)) |answer| {
        var state = try opened(&.{});
        defer testRelease(&state);
        switch (answer) {
            .unread => {},
            .invalid => _ = try step(&state, .{ .models = .invalid }),
            .unanswered => _ = try step(&state, .{ .models = .unanswered }),
            .loading, .complete => _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .loading = answer == .loading, .entries = answer != .loading } } }),
        }
        if (hold != .active) {
            try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
            if (hold != .checking) try std.testing.expect(!hasEffect(try step(&state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = if (hold == .blocked) .incompatible else .unchanged } } }), .list_models));
        }
        const wanted = hold == .active;
        try expectEffects(if (wanted) &.{ .open_settings, .{ .list_models = .list } } else &.{.open_settings}, try step(&state, .{ .clicked = .{ .target = .settings } }));
        try expectEffects(&.{.open_settings}, try step(&state, .{ .clicked = .{ .target = .settings } }));
        if (hold == .checking) {
            try std.testing.expect(state.link.link == .held);
            continue;
        }
        const ticked = try testWalk(&state);
        try std.testing.expect(hasEffect(ticked, .list));
        try std.testing.expectEqual(@as(?Token, testToken(1)), state.walk.token());
        if (hold == .reobserving) {
            _ = try respond(&state, .full, testToken(2), &.{});
            try std.testing.expect(!state.holdsHost());
            try expectEffects(&.{ .open_settings, .{ .list_models = .list } }, try step(&state, .{ .clicked = .{ .target = .settings } }));
        }
    };
}

test "list input has no text domain and ignored printable or slash input preserves state" {
    const ignored: Input = .ignored;
    try std.testing.expect(switch (ignored) {
        .action, .enter, .left => false,
        .ignored => true,
    });
    var state = try opened(&.{session("aaaaaa", .{ .idle = ago(1) }, .{})});
    defer testRelease(&state);
    state.say(.quiet, "retained notice", .{});
    const selected = state.cursor.selected;
    try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .ignored } }));
    try std.testing.expectEqual(selected, state.cursor.selected);
    try std.testing.expect(state.notice != null);
    try say_text.expect("retained notice", state.notice.?.said());
    try std.testing.expectEqual(@as(usize, 0), state.request_count);
}

fn expectOnlyListing(effects: Effects) !void {
    for (effects.slice()) |effect| try std.testing.expect(effect == .list);
}

fn hasEffect(effects: Effects, tag: std.meta.Tag(Effect)) bool {
    for (effects.slice()) |effect| if (effect == tag) return true;
    return false;
}

test "New chat Enter and click open a composer with a copied default and no request" {
    for ([_]bool{ false, true }) |click| {
        var state = try opened(&.{});
        defer testRelease(&state);
        state.default = Default.of("openai", "gpt-6-sol");
        const input: Event = if (click) .{ .clicked = .{ .target = .new_session } } else .{ .input = .{ .key = .enter } };
        const effects = try step(&state, input);
        try expectEffects(&.{.{ .compose = state.default }}, effects);
        try state.default.?.model.set("changed-after-opening");
        state.default.?.provider = pn(.codex);
        try std.testing.expect(pn(.openai).eql(effects.slice()[0].compose.?.provider));
        try std.testing.expectEqualStrings("gpt-6-sol", effects.slice()[0].compose.?.model.slice());
        try std.testing.expectEqual(@as(usize, 0), state.request_count);
        try std.testing.expectEqual(@as(?Reference, null), state.conversing);
    }
}

test "startup offers its pending Model choice only before a default or named launch" {
    const provider = connection.Name.parse("loopback").?;
    for (std.enums.values(LaunchIntent)) |intent| for ([_]bool{ false, true }) |conversing| {
        var state = try opened(&.{});
        defer testRelease(&state);
        if (conversing) _ = try step(&state, .{ .conversation = "b0pen1".* });
        state.default = .{ .provider = provider, .model = .{} };
        const expected: []const Effect = if (!conversing and (intent == .defaults or intent == .named))
            &.{.{ .choose_startup_model = provider }}
        else
            &.{};
        try expectEffects(expected, try step(&state, .{ .launch_start = intent }));
        try expectEffects(&.{}, try step(&state, .{ .launch_size = .{ .size = .{ .width = 140, .height = 40 }, .wide = true } }));
        try expectEffects(&.{}, try step(&state, .launch_poll));
        try std.testing.expect(!state.hidesOverview());
        try std.testing.expectEqual(@as(usize, 0), state.request_count);
    };
}

test "startup model opens the chosen draft independently of the next default" {
    for ([_]LaunchIntent{ .defaults, .named }) |intent| {
        var state = try opened(&.{});
        defer testRelease(&state);
        const provider = connection.Name.parse("loopback").?;
        state.default = .{ .provider = provider, .model = .{} };
        try expectEffects(&.{.{ .choose_startup_model = provider }}, try step(&state, .{ .launch_start = intent }));
        const model = try Bounded(model_capability.max_model_bytes).from("loopback-model");
        const next = Default.of("openai", "for-later");
        try expectEffects(&.{}, try step(&state, .{ .defaults_saved = next }));
        try expectEffects(&.{}, try step(&state, .{ .startup_model_picked = .{ .provider = provider, .model = .{} } }));
        const choice: Default = .{ .provider = provider, .model = model };
        try expectEffects(&.{.{ .compose = choice }}, try step(&state, .{ .startup_model_picked = choice }));
        try std.testing.expectEqual(@as(usize, 0), state.request_count);
        try std.testing.expect(state.default.?.eql(&next.?));
    }
}

test "first Message receipt updates Overview interest without another open effect" {
    var state = try opened(&.{});
    defer testRelease(&state);
    try expectEffects(&.{.{ .compose = null }}, try submit(&state));
    const reference: Reference = "n3w5es".*;
    const effects = try step(&state, .{ .composer_admitted = reference });
    try std.testing.expectEqual(reference, state.conversing.?);
    try std.testing.expect(!hasEffect(effects, .open));
    try std.testing.expect(hasEffect(effects, .list));
    try std.testing.expectEqual(@as(usize, 0), state.request_count);
}

test "New chat obeys Host holds and does not reserve a request ledger slot" {
    for ([_]bool{ false, true }) |full| {
        var state = try opened(&.{});
        defer testRelease(&state);
        if (full) {
            while (state.request_count < max_requests) {
                try std.testing.expect(state.request(.stop, "aaaaaa".*) != null);
            }
            try expectEffects(&.{.{ .compose = null }}, try submit(&state));
        } else {
            state.upgrade.after = .blocked;
            try expectEffects(&.{}, try submit(&state));
        }
        state.cursor.selected = .settings;
        const effects = try submit(&state);
        try std.testing.expect(effects.slice()[0] == .open_settings);
    }
}

test "overview footer slot follows only visible notices and upgrade cancellation" {
    var state = try opened(&.{});
    defer testRelease(&state);
    for ([_]bool{ false, true }) |notice| for ([_]bool{ false, true }) |upgrading| {
        state.notice = null;
        state.upgrade.run = if (upgrading) .checking else null;
        if (notice) state.say(.normal, "Copied 3 lines", .{});
        try std.testing.expectEqual(notice or upgrading, footerShown(&state));
    };
}

test "a busy Session archives at once, asking nothing, and never hides before settled server state" {
    var row = session("aaaaaa", .{ .working = ago(1) }, .{ .label = "busy" });
    var state = try opened(&.{row});
    defer testRelease(&state);
    const effects = try step(&state, .{ .conversed = .{ .reference = row.reference, .work = .working, .input = .{ .archive = .active } } });
    const origin = try expectCommand(.archive, .{ .reference = row.reference }, effects);
    const asked = try screenText(&state, 100, 24, .{});
    defer std.testing.allocator.free(asked);
    try std.testing.expect(std.mem.indexOf(u8, asked, "Stop and archive") == null);
    try std.testing.expectEqual(ArchiveState.active, state.find(row.reference).?.archive_state);
    _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .accepted = "archive-handle" } } });
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    row.archive_state = .archiving;
    row.state = .{ .stopping = ago(0) };
    _ = try refresh(&state, .changed, testToken(2), &.{row});
    const settling = try screenText(&state, 100, 24, .{});
    defer std.testing.allocator.free(settling);
    try std.testing.expect(std.mem.indexOf(u8, settling, "[Archiving] busy") != null);
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    row.archive_state = .archived;
    row.state = .{ .stopped = .{ .since = test_now_s, .cause = .stop } };
    _ = try refresh(&state, .changed, testToken(3), &.{row});
    try std.testing.expectEqual(@as(usize, 0), state.rows.items.len);
    try std.testing.expect(state.notice == null);
}

test "a chat's archive input archives its row at once, busy or not, without a composer" {
    const a = session("aaaaaa", .{ .working = ago(1) }, .{});
    const b = session("bbbbbb", .{ .idle = ago(2) }, .{});
    for ([_]struct { ref: Reference, work: Kind }{ .{ .ref = a.reference, .work = .working }, .{ .ref = b.reference, .work = .idle } }) |case| {
        const ref = case.ref;
        var state = try opened(&.{ a, b });
        defer testRelease(&state);
        state.cursor.selected = .{ .session = ref };
        const origin = try expectCommand(.archive, .{ .reference = ref }, try step(&state, .{ .conversed = .{ .reference = ref, .work = case.work, .input = .{ .archive = .active } } }));
        try std.testing.expectEqual(ArchiveState.active, state.find(ref).?.archive_state);
        _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .failed = "archive_pending" } } });
        try std.testing.expect(state.find(ref) != null);
    }
}

fn stopCase4() !void {
    const ref = "aaaaaa".*;
    const events = [_]Event{
        .{ .input = .{ .key = .{ .action = .stop } } },
        .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .stop = true } } },
    };
    for ([_]bool{ false, true }) |blocked| {
        for (events) |event| {
            var state = try opened(&.{session(&ref, .{ .working = ago(1) }, .{})});
            defer testRelease(&state);
            state.upgrade.after = if (blocked) .blocked else .reobserving;
            try expectEffects(&.{}, try step(&state, event));
            try std.testing.expectEqual(@as(usize, 0), state.request_count);
            try say_text.expect(state_marks.attention_sign ++ upgrade_recovery, state.notice.?.said());
            state.upgrade.after = .open;
            _ = try expectCommand(.stop, ref, try step(&state, event));
        }
    }
}

test "archive admission reports only a new ledger request across every surface capacity duplicate and Host guard" {
    const Held = enum { none, pending, unknown, not_sent };
    const Hold = enum { active, checking, reobserving, blocked };
    const ref = "archiv".*;
    for ([_]bool{ false, true }) |full| for (std.enums.values(Held)) |held| for (std.enums.values(Hold)) |hold| for ([_]ArchiveState{ .active, .archiving, .archived }) |archive| {
        const cases = [_]struct { event: Event, restore: bool = false }{
            .{ .event = .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .archive = archive } } } },
            .{ .event = .{ .conversed = .{ .reference = ref, .work = .working, .input = .unarchive } }, .restore = true },
        };
        for (cases) |case| {
            var state = try testState();
            defer testRelease(&state);
            state.archive = .all;
            _ = try step(&state, .{ .tick = test_now_s * 1000 });
            if (archive == .archived) {
                _ = try respond(&state, .full, testToken(1), &.{});
                var effects: Effects = .{};
                try changeArchiveView(&state, .archived, &effects);
                const read = effects.slice()[0].read_archived;
                _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(0), .rows = &.{session(&ref, .{ .working = ago(1) }, .{ .archive_state = .archived, .archive_seq = 5 })}, .first = 5, .last = 5, .more_above = false, .more_below = false } } });
                try changeArchiveView(&state, .all, &effects);
                state.cursor.selected = .{ .session = ref };
            } else _ = try respond(&state, .full, testToken(1), &.{session(&ref, .{ .working = ago(1) }, .{ .archive_state = archive })});
            if (held != .none) {
                try std.testing.expect(state.request(if (case.restore) .archive else .unarchive, ref) != null);
                if (held != .pending) state.answer(0, if (held == .unknown) .unknown else .not_sent, "01234567-89ab-4cde-8012-0123456789ab");
            }
            if (full) while (state.request_count < max_requests) {
                try std.testing.expect(state.request(.stop, "other0".*) != null);
            };
            if (hold != .active) {
                _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
                if (hold != .checking) _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = if (hold == .blocked) .incompatible else .unchanged } } });
            }
            const before = state.request_count;
            const retained = state.requests;
            const effects = try step(&state, case.event);
            const admitted = hold == .active and !full and held == .none and (case.restore or archive == .active);
            try std.testing.expectEqual(admitted, effects.intent_admission == .admitted);
            var requests: usize = 0;
            for (effects.slice()) |effect| if (effect == .archive) {
                requests += 1;
                try std.testing.expectEqual(ref, effect.archive.target.reference);
                try std.testing.expectEqual(!case.restore, effect.archive.target.archived);
            };
            try std.testing.expectEqual(@as(usize, @intFromBool(admitted)), requests);
            try std.testing.expectEqual(before + @intFromBool(admitted), state.request_count);
            for (retained[0..before], state.requests[0..before]) |expected_request, actual_request| {
                try std.testing.expectEqual(expected_request.kind, actual_request.kind);
                try std.testing.expectEqual(expected_request.session, actual_request.session);
                try std.testing.expectEqual(expected_request.status, actual_request.status);
                try std.testing.expectEqualStrings(expected_request.text.slice(), actual_request.text.slice());
                try std.testing.expectEqual(expected_request.sent, actual_request.sent);
            }
            if (hold != .active) {
                try say_text.expect(state_marks.attention_sign ++ upgrade_recovery, state.notice.?.said());
            } else if (!case.restore and archive != .active) {
                try std.testing.expect(state.notice == null);
            } else if (held != .none) {
                const status = switch (held) {
                    .pending => "pending",
                    .unknown => "unconfirmed",
                    .not_sent => "not sent",
                    .none => unreachable,
                };
                var buffer: [96]u8 = undefined;
                try expectNotice(&state, try std.fmt.bufPrint(&buffer, "! archiv {s} {s} · details on exit", .{ if (case.restore) "archive" else "restore", status }));
            } else if (full) {
                try say_text.expect("! Busy; try again shortly.", state.notice.?.said());
            }
            try std.testing.expect(((try step(&state, .{ .layout = .{ .size = .{ .width = 46, .height = 18 } } })).intent_admission) == .refused);
        }
    };
}

test "Upgrade runs inline: Esc cancels it before the draft, checking or preparing, and its end sets the Host hold" {
    var state = try opened(&.{});
    defer testRelease(&state);
    var buffer: [upgrade_status.max_line_bytes]u8 = undefined;
    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    try std.testing.expectEqualStrings("Checking for updates…", upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);

    try expectEffects(&.{.cancel_upgrade}, try press(&state, .clear));

    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } } });
    try std.testing.expect(state.notice == null);
    try std.testing.expectEqualStrings("Upgrade cancelled; nothing changed", upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);
    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });

    try expectEffects(&.{.cancel_upgrade}, try press(&state, .clear));

    try std.testing.expectEqualStrings("Preparing Upgrade · no Hosts running · esc cancels", upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);
    _ = try step(&state, .{ .upgrade = .cancelling });

    try expectEffects(&.{.cancel_upgrade}, try press(&state, .clear));
    try std.testing.expectEqualStrings("Cancelling…", upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } } });
    try std.testing.expectEqual(session_upgrade.After.reobserving, state.upgrade.after);

    try expectEffects(&.{}, try press(&state, .clear));

    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .{ .running = 1 } }, .step = .publishing } } });
    try expectEffects(&.{}, try press(&state, .clear));
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } } });
    try std.testing.expectEqual(session_upgrade.After.blocked, state.upgrade.after);
    try std.testing.expectEqual(upgrade_status.Lasts.persistent, upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).lasts);

    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .up_to_date = .{ .schema = 61, .patch = 0 } }, .outcome = .unchanged } } });
    try std.testing.expectEqual(session_upgrade.After.blocked, state.upgrade.after);
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .up_to_date = .{ .schema = 61, .patch = 0 } }, .outcome = .compatible } } });
    try std.testing.expect(state.upgrade.after == .reobserving);

    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } } });
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .{ .running = 0 } } } } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 61, .patch = 1 }, .restarted = true } }, .outcome = .compatible } } });
    try std.testing.expect(state.upgrade.after == .reobserving);
}

test "every place an Upgrade run can stand decides the hold, Esc and another Upgrade from that one value" {
    const found: upgrade_status.Found = .{ .host = .{ .running = 2 } };
    const Case = struct { run: ?upgrade_status.Run, going: bool, escape: bool };
    const cases = [_]Case{
        .{ .run = null, .going = false, .escape = false },
        .{ .run = .checking, .going = true, .escape = true },
        .{ .run = .{ .installing = .{ .found = found, .step = .preparing } }, .going = true, .escape = true },
        .{ .run = .{ .installing = .{ .found = found, .step = .publishing } }, .going = true, .escape = false },
        .{ .run = .{ .installing = .{ .found = found, .step = .restarting } }, .going = true, .escape = false },
        .{ .run = .cancelling, .going = true, .escape = true },
        .{ .run = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } }, .going = false, .escape = false },
        .{ .run = .{ .ended = .{ .how = .{ .superseded = upgrade_status.Version{ .schema = 60, .patch = 0 } }, .outcome = .unchanged } }, .going = false, .escape = false },
        .{ .run = .{ .ended = .{ .how = .{ .incompatible = upgrade_status.Version{ .schema = 60, .patch = 0 } }, .outcome = .incompatible } }, .going = false, .escape = false },
    };
    for (cases) |case| {
        var state = try opened(&.{});
        defer testRelease(&state);
        state.upgrade.run = case.run;

        try std.testing.expectEqual(case.going, state.upgrading());
        try std.testing.expectEqual(case.going, state.holdsHost());

        try expectEffects(if (case.escape) &.{.cancel_upgrade} else &.{}, try press(&state, .clear));
        try std.testing.expectEqual(case.run, state.upgrade.run);

        try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
        if (case.going) try std.testing.expectEqual(case.run, state.upgrade.run) else try std.testing.expect(state.upgrade.run.? == .checking);
        try std.testing.expect(state.holdsHost());
    }
}

test "another Upgrade while one runs changes nothing: its progress and Esc stay" {
    var state = try opened(&.{});
    defer testRelease(&state);
    var buffer: [upgrade_status.max_line_bytes]u8 = undefined;
    _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });
    const preparing = try std.testing.allocator.dupe(u8, upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);
    defer std.testing.allocator.free(preparing);
    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    try std.testing.expectEqualStrings(preparing, upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none }, .step = .publishing } } });
    const publishing = try std.testing.allocator.dupe(u8, upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);
    defer std.testing.allocator.free(publishing);
    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    try std.testing.expectEqualStrings(publishing, upgrade_status.line(state.upgrade.run.?, &buffer, .unicode).text);

    try expectEffects(&.{}, try press(&state, .clear));
}

test "Upgrade is never refused as a Host request: the status bar shows its run at first, while it runs and after a hold" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    try expectStatus(&state, "Checking for updates…", .normal);

    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    try expectStatus(&state, "Checking for updates…", .normal);
    _ = try step(&state, .{ .upgrade = .{ .installing = .{ .found = .{ .host = .none } } } });
    _ = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } } });
    try std.testing.expectEqual(session_upgrade.After.blocked, state.upgrade.after);

    try expectEffects(&.{}, try submit(&state));
    try say_text.expect(state_marks.attention_sign ++ upgrade_recovery, footerNotice(&state).?);
    try expectEffects(&.{}, try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }));
    try expectStatus(&state, "Checking for updates…", .normal);
}

test "every line fits the screen as the terminal measures it" {
    const rockets = comptime repeated("🚀", 50);
    var state = try opened(&.{
        session("k7m2qx", .{ .working = ago(1) }, .{ .label = rockets[0..max_label_bytes] }),
        session("r4t9vw", .{ .idle = ago(60) }, .{ .label = "修复存储测试在第二次运行时失败的原因并说明哪些是新问题" }),
        session("h8q2mz", .{ .finished = ago(90) }, .{ .label = comptime repeated("👨‍👩‍👧‍👦", 4) }),
        session("m3n8pd", .{ .failed = .{ .since = test_now_s - 120, .code = bounded(session_work.max_code_bytes, "provider_output_invalid"), .resets_at = null } }, .{ .label = comptime repeated("Cafe\u{301} ", 14) }),
    });
    defer testRelease(&state);
    for ([_]Caps{ .{ .width = .unicode }, .{ .width = .wcwidth }, .{ .unicode = false } }) |caps| for ([_]u16{ 80, 41, 24 }) |width| {
        var shown: Frame = try .of(&state, width, 24, caps, 0);
        defer shown.deinit();
        const text = try shown.text();
        defer std.testing.allocator.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try std.testing.expect(gwidth.gwidth(line, caps.width) <= width);
    };
}
test "Enter opens the selected Session and Settings rather than creating" {
    var state = try opened(&.{session("aaaaaa", .{ .idle = ago(1) }, .{})});
    defer testRelease(&state);
    try expectEffects(&.{ .{ .open = .{ .reference = "aaaaaa".* } }, .{ .list_models = .list } }, try submit(&state));
    state.cursor.selected = .settings;
    try expectEffects(&.{.open_settings}, try submit(&state));
    try std.testing.expectEqual(@as(usize, 0), state.request_count);
}

test "empty overview rows state only the empty archive filter without removed input or commands" {
    const cases = [_]struct { filter: ArchiveFilter, text: []const u8 }{
        .{ .filter = .active, .text = "No chats yet." },
        .{ .filter = .all, .text = "No chats yet." },
    };
    for (cases) |case| {
        var state = try opened(&.{});
        defer testRelease(&state);
        state.archive = case.filter;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const row = (try Lines.at(arena.allocator(), &state, 0, 80, .{}, 0)).?;
        const text = try segmentText(arena.allocator(), row.segments);
        try std.testing.expectEqualStrings(case.text, std.mem.trim(u8, text, " "));
        try std.testing.expect(std.mem.indexOf(u8, text, "What shall we work on?") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "/sessions") == null);
    }
}

test "empty Session projection retains full and delta metadata until any sender's first admission" {
    for ([_]?Reference{ null, "sender".* }) |sender| {
        var empty = session("empty1", .{ .idle = ago(10) }, .{ .first = null, .label = "Configured" });
        var state = try opened(&.{empty});
        defer testRelease(&state);
        try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
        try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
        try std.testing.expect(state.cursor.selected == .new_session);
        empty.label = "Renamed";
        empty.provider = pn(.openai);
        _ = try refresh(&state, .changed, testToken(2), &.{empty});
        const row = state.find(empty.reference).?;
        try std.testing.expectEqualStrings("Renamed", row.label.?.slice());
        try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
        _ = try refresh(&state, .not_modified, testToken(2), &.{});
        try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
        empty.first = .{ .position = 8, .admission = 9, .sender = sender, .content = test_first };
        _ = try refresh(&state, .changed, testToken(3), &.{empty});
        try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
        try expectOrder(&state, &.{"Renamed"});
        try std.testing.expectEqual(empty.first, state.find(empty.reference).?.first);
        empty.first = null;
        _ = try refresh(&state, .full, testToken(4), &.{empty});
        try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
        try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
    }
}

test "empty Session projection shows only the current open empty and reconciles selection on leave" {
    var state = try opened(&.{
        session("empty1", .{ .idle = ago(1) }, .{ .first = null, .label = "First empty" }),
        session("empty2", .{ .idle = ago(2) }, .{ .first = null, .label = "Second empty" }),
        session("filled", .{ .idle = ago(3) }, .{ .label = "Admitted" }),
    });
    defer testRelease(&state);
    try expectOrder(&state, &.{"Admitted"});
    _ = try step(&state, .{ .conversation = "empty1".* });
    try expectOrder(&state, &.{ "First empty", "Admitted" });
    state.cursor.selected = .{ .session = "empty1".* };
    _ = try step(&state, .{ .conversation = "empty2".* });
    try expectOrder(&state, &.{ "Second empty", "Admitted" });
    try expectSelected(&state, "empty2");
    _ = try step(&state, .{ .conversation = null });
    try expectOrder(&state, &.{"Admitted"});
    try expectSelected(&state, "filled");
    try std.testing.expectEqual(@as(usize, 3), state.rows.items.len);
    state.cursor.selected = .{ .session = "empty1".* };
    try std.testing.expect(state.selectedRow() == null);
    try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .enter } }));
}

test "empty Session projection keeps archive membership independent of the open exception" {
    var state = try opened(&.{});
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = "empty1".* });
    _ = try refresh(&state, .full, testToken(2), &.{session("empty1", .{ .idle = ago(1) }, .{ .first = null, .label = "Active empty" })});
    try expectOrder(&state, &.{"Active empty"});
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    const read = effects.slice()[0].read_archived;
    _ = try step(&state, .{ .archived = .{ .read = read, .page = .{
        .since = testToken(0),
        .rows = &.{
            session("empty2", .{ .stopped = .{ .since = test_now_s - 2, .cause = .stop } }, .{ .first = null, .label = "Archived empty", .archive_state = .archived, .archive_seq = 9 }),
            session("filled", .{ .stopped = .{ .since = test_now_s - 3, .cause = .stop } }, .{ .label = "Archived admitted", .archive_state = .archived, .archive_seq = 8 }),
        },
        .first = 9,
        .last = 8,
        .more_above = false,
        .more_below = false,
    } } });
    try expectOrder(&state, &.{"Archived admitted"});
    _ = try step(&state, .{ .conversation = "empty2".* });
    try expectOrder(&state, &.{ "Archived empty", "Archived admitted" });
}

test "empty Session projection promotes listing metadata without rolling newer observed work back" {
    var empty = session("empty1", .{ .idle = ago(5) }, .{ .first = null, .label = "Promotion" });
    var state = try opened(&.{empty});
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = empty.reference });
    const newest: session_work.Work = fixtureWork(.{ .state = .{ .working = ago(1) }, .turn = 7 });
    _ = try step(&state, .{ .observed = .{ .reference = empty.reference, .read_version = testToken(4), .work = newest, .opening = false } });
    _ = try step(&state, .{ .conversation = null });
    try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
    empty.first = .{ .position = 8, .admission = 9, .sender = null, .content = test_first };
    _ = try refresh(&state, .changed, testToken(3), &.{empty});
    try expectOrder(&state, &.{"Promotion"});
    const row = state.find(empty.reference).?;
    try std.testing.expectEqual(testToken(4), row.read_version.?);
    try std.testing.expectEqual(newest, row.work());
    try std.testing.expectEqual(empty.first, row.first);
}

test "empty Session projection counts and provider bands share visible rows" {
    var failed = failedRow("empty1", 1, "provider_http_401", null);
    failed.first = null;
    var state = try opened(&.{
        failed,
        session("empty2", .{ .working = ago(2) }, .{ .first = null }),
        session("empty3", .{ .pending = ago(3) }, .{ .first = null }),
        session("empty4", .{ .approval = ago(4) }, .{ .first = null }),
        session("filled", .{ .working = ago(5) }, .{ .label = "Admitted" }),
    });
    defer testRelease(&state);
    try std.testing.expectEqual(Counts{ .working = 1 }, state.summary.counts);
    try std.testing.expect(band(&state) == null);
    _ = try step(&state, .{ .conversation = "empty1".* });
    try std.testing.expectEqual(Counts{ .working = 1, .failed = 1 }, state.summary.counts);
    try std.testing.expect(band(&state) != null);
    _ = try step(&state, .{ .conversation = "empty4".* });
    try std.testing.expectEqual(Counts{ .working = 1, .needs_you = 1 }, state.summary.counts);
    try std.testing.expect(band(&state) == null);
    _ = try step(&state, .{ .conversation = null });
    try std.testing.expectEqual(Counts{ .working = 1 }, state.summary.counts);
}

test "empty chat name and selection agree across listing arrival orders and first admission" {
    for ([_]bool{ false, true }) |listed_first| for ([_]?[]const u8{ null, "Configured name" }) |label| {
        const empty = session("empty1", .{ .idle = ago(1) }, .{ .first = null, .label = label });
        var state = try opened(if (listed_first) &.{empty} else &.{});
        defer testRelease(&state);
        _ = try step(&state, .{ .open = empty.reference });
        _ = try step(&state, .{ .conversation = empty.reference });
        if (!listed_first) {
            try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
            try std.testing.expect(Lines.named(&state) == null);
            _ = try step(&state, .{ .observed = .{ .reference = empty.reference, .read_version = testToken(2), .work = fixtureWork(.{ .state = failedRow("empty1", 1, "provider_http_401", null).state }), .opening = false } });
            try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
            try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
            try std.testing.expect(band(&state) == null);
            _ = try refresh(&state, .changed, testToken(3), &.{empty});
        }
        for ([_]Selection{ .new_session, .settings, .{ .session = "other1".* } }) |navigation| {
            state.cursor.selected = navigation;
            try std.testing.expectEqual(@as(?usize, 0), Lines.named(&state));
            try std.testing.expectEqualStrings("New chat", title(&state, &state.rows.items[state.order.items[0]]).text);
            for ([_]u16{ 46, 140 }) |width| {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const built = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), width, .{}, 0)).?;
                var name_found = false;
                for (built.segments) |segment| {
                    try std.testing.expect(std.mem.indexOf(u8, segment.text, &empty.reference) == null);
                    if (std.mem.indexOf(u8, segment.text, "New chat") != null) {
                        name_found = true;
                        try std.testing.expect(!segment.style.bold);
                        try std.testing.expectEqual(Colour.strong, segment.style.colour);
                    }
                }
                try std.testing.expect(name_found);
            }
        }
        _ = try step(&state, .{ .conversation = null });
        try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
        try std.testing.expect(Lines.named(&state) == null);
        var admitted = empty;
        admitted.first = .{ .position = 1, .admission = 4, .sender = null, .content = test_first };
        _ = try refresh(&state, .changed, testToken(4), &.{admitted});
        state.rows.items[0].line = .requested;
        _ = try step(&state, .{ .first_line = .{ .reference = admitted.reference, .admission = 4, .line = "The first admitted task" } });
        try std.testing.expectEqualStrings(label orelse "The first admitted task", title(&state, &state.rows.items[0]).text);
        try std.testing.expectEqual(@as(usize, 1), state.order.items.len);
    };
}

test "semantic list admission owns covered Settings paste and Upgrade precedence" {
    const phases = [_]struct { upgrade: session_upgrade.Upgrade, escape: bool = false, held: bool = false }{
        .{ .upgrade = .{} },
        .{ .upgrade = .{ .run = .checking }, .escape = true, .held = true },
        .{ .upgrade = .{ .run = .{ .installing = .{ .found = .{ .host = .none }, .step = .preparing } } }, .escape = true, .held = true },
        .{ .upgrade = .{ .run = .{ .installing = .{ .found = .{ .host = .none }, .step = .publishing } } }, .held = true },
        .{ .upgrade = .{ .run = .{ .installing = .{ .found = .{ .host = .none }, .step = .restarting } } }, .held = true },
        .{ .upgrade = .{ .run = .cancelling }, .escape = true, .held = true },
        .{ .upgrade = .{ .run = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } } } },
        .{ .upgrade = .{ .after = .reobserving }, .held = true },
        .{ .upgrade = .{ .after = .blocked }, .held = true },
    };
    var inputs: [std.enums.values(Action).len + 3]Input = undefined;
    for (std.enums.values(Action), 0..) |action, at| inputs[at] = .{ .action = action };
    inputs[inputs.len - 3] = .left;
    inputs[inputs.len - 2] = .enter;
    inputs[inputs.len - 1] = .ignored;
    for ([_]bool{ false, true }) |sidebar| for ([_]bool{ false, true }) |under| for ([_]bool{ false, true }) |pasted| for (phases) |phase| for (inputs) |key| {
        var state = try opened(&.{});
        defer testRelease(&state);
        state.conversing = if (sidebar) "aaaaaa".* else null;
        state.upgrade = phase.upgrade;
        state.say(.quiet, "Kept notice", .{});
        const before_notice = state.notice;
        const before_requests = state.request_count;
        const effects = try step(&state, .{ .input = .{ .key = key, .under = under, .pasted = pasted } });
        try std.testing.expect(std.meta.eql(phase.upgrade, state.upgrade));
        if (pasted or key == .ignored) {
            try expectEffects(&.{}, effects);
            try std.testing.expect(std.meta.eql(before_notice, state.notice));
            try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
            try std.testing.expectEqual(before_requests, state.request_count);
        } else if (key == .action and key.action == .exit) {
            try expectEffects(&.{.exit}, effects);
            try std.testing.expect(std.meta.eql(before_notice, state.notice));
            try std.testing.expectEqual(before_requests, state.request_count);
        } else if (key == .action and key.action == .clear and phase.escape) {
            try expectEffects(&.{.cancel_upgrade}, effects);
            try std.testing.expect(std.meta.eql(before_notice, state.notice));
            try std.testing.expectEqual(before_requests, state.request_count);
        } else if (under) {
            try expectEffects(&.{}, effects);
            try std.testing.expect(std.meta.eql(before_notice, state.notice));
            try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
            try std.testing.expectEqual(before_requests, state.request_count);
        } else if (key == .action and key.action == .search) {
            try expectEffects(&.{.open_search}, effects);
            try std.testing.expect(std.meta.eql(before_notice, state.notice));
            try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
            try std.testing.expectEqual(before_requests, state.request_count);
        } else if (key == .action and key.action == .new_session) {
            if (phase.held) {
                try expectEffects(&.{}, effects);
                try expectNotice(&state, state_marks.attention_sign ++ upgrade_recovery);
            } else try expectEffects(if (sidebar) &.{.new_session} else &.{.{ .compose = null }}, effects);
            try std.testing.expectEqual(before_requests, state.request_count);
        } else switch (key) {
            .ignored => unreachable,
            .left => {
                try expectEffects(&.{}, effects);
                try std.testing.expect(std.meta.eql(before_notice, state.notice));
                try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
            },
            .enter => {
                if (phase.held) {
                    try expectEffects(&.{}, effects);
                    try expectNotice(&state, state_marks.attention_sign ++ upgrade_recovery);
                    try std.testing.expectEqual(before_requests, state.request_count);
                } else {
                    try expectEffects(if (sidebar) &.{.new_session} else &.{.{ .compose = null }}, effects);
                    try std.testing.expectEqual(before_requests, state.request_count);
                }
            },
            .action => |action| {
                try expectEffects(&.{}, effects);
                try std.testing.expectEqual(before_requests, state.request_count);
                switch (action) {
                    .exit, .search, .new_session => unreachable,
                    .toggle_row, .restore, .bulk_archive, .bulk_pin, .bulk_stop, .open_session, .collapse_tree, .expand_tree => {
                        try std.testing.expect(std.meta.eql(before_notice, state.notice));
                        try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
                    },
                    .previous_session, .next_session, .next_question => {
                        try std.testing.expect(std.meta.eql(before_notice, state.notice));
                        try std.testing.expectEqual(Selection.new_session, state.cursor.selected);
                    },
                    .clear => try expectNotice(&state, null),
                    .stop => try expectNotice(&state, if (phase.held) state_marks.attention_sign ++ upgrade_recovery else state_marks.attention_sign ++ no_selection),
                    .previous, .next, .first, .last, .select_previous, .select_next => {
                        const expected: Selection = if (action == .last) .settings else if (action == .next or action == .select_next) .sessions else .new_session;
                        try std.testing.expectEqual(expected, state.cursor.selected);
                        if (action == .select_previous or action == .select_next) {
                            try std.testing.expect(std.meta.eql(before_notice, state.notice));
                        } else try expectNotice(&state, null);
                    },
                }
            },
        }
    };
}

test "Overview list activation resumes same or opens other chat at wide and narrow widths" {
    for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |same| for ([_]Input{ .enter, .{ .action = .open_session } }) |key| {
        var state = try opened(&mixed);
        defer testRelease(&state);
        _ = try step(&state, .{ .layout = .{ .size = .{ .width = width, .height = 30 } } });
        _ = try step(&state, .{ .conversation = "b2c3d4".* });
        state.cursor.selected = .{ .session = if (same) "b2c3d4".* else "g7h8j9".* };
        const effects = try step(&state, .{ .input = .{ .key = key } });
        var opens: usize = 0;
        var resumes: usize = 0;
        for (effects.slice()) |effect| switch (effect) {
            .open => |reference| {
                opens += 1;
                try std.testing.expectEqualStrings("g7h8j9", &reference.reference);
            },
            .focus_chat => resumes += 1,
            .compose => return error.UnexpectedCreate,
            else => {},
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(!same)), opens);
        try std.testing.expectEqual(@as(usize, @intFromBool(same)), resumes);
    };
}

test "Overview list Right does not create or open Settings and clicks share resume owner" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    for ([_]Selection{ .new_session, .settings }) |selection| {
        state.cursor.selected = selection;
        const effects = try step(&state, .{ .input = .{ .key = .{ .action = .open_session } } });
        for (effects.slice()) |effect| try std.testing.expect(effect != .compose and effect != .open_settings);
    }
    _ = try step(&state, .{ .conversation = "b2c3d4".* });
    const effects = try clickRow(&state, "b2c3d4".*);
    var resumes: usize = 0;
    for (effects.slice()) |effect| {
        if (effect == .focus_chat) resumes += 1;
        try std.testing.expect(effect != .open);
    }
    try std.testing.expectEqual(@as(usize, 1), resumes);
}

test "a list move only moves the highlight; Enter, Right, a click and Alt+arrows open" {
    const rows = [_]Listed{
        session("aaaaaa", .{ .idle = ago(1) }, .{ .label = "One" }),
        session("bbbbbb", .{ .idle = ago(2) }, .{ .label = "Two" }),
        session("cccccc", .{ .idle = ago(3) }, .{ .label = "Three" }),
    };
    const moves = [_]Action{ .next, .previous, .first, .last, .select_next, .select_previous };
    const starts = [_]Selection{ .new_session, .sessions, .{ .session = "aaaaaa".* }, .{ .session = "bbbbbb".* }, .{ .session = "cccccc".* }, .settings };
    for ([_]?Reference{ null, "aaaaaa".* }) |conversing| for (starts) |start| for (moves) |action| {
        var state = try opened(&rows);
        defer testRelease(&state);
        if (conversing) |open| _ = try step(&state, .{ .conversation = open });
        state.cursor.selected = start;
        for (0..3) |_| {
            const moved = try press(&state, action);
            for (moved.slice()) |effect| try std.testing.expect(effect != .open and effect != .compose and effect != .open_settings and effect != .focus_chat and effect != .new_session);
        }
        if (conversing) |open| try std.testing.expectEqualStrings(&open, &state.conversing.?);
    };
    const Opener = enum { enter, right, click, next_session };
    for (std.enums.values(Opener)) |opener| {
        var state = try opened(&rows);
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = "aaaaaa".* });
        state.cursor.selected = .{ .session = "aaaaaa".* };
        _ = try press(&state, .next);
        try expectSelected(&state, "bbbbbb");
        const effects = switch (opener) {
            .enter => try submit(&state),
            .right => try press(&state, .open_session),
            .click => try clickRow(&state, "bbbbbb".*),
            .next_session => try press(&state, .next_session),
        };
        try expectEffects(&.{ .{ .open = .{ .reference = "bbbbbb".* } }, .{ .list_models = .list } }, effects);
    }
    for ([_]Input{ .enter, .{ .action = .open_session } }) |key| for ([_]Selection{ .new_session, .settings, .{ .session = "aaaaaa".* } }) |selection| {
        var state = try opened(&rows);
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = "aaaaaa".* });
        state.cursor.selected = selection;
        const effects = try step(&state, .{ .input = .{ .key = key } });
        const expected: ?std.meta.Tag(Effect) = switch (selection) {
            .new_session => if (key == .enter) .new_session else null,
            .settings => if (key == .enter) .open_settings else null,
            .session => .focus_chat,
            else => unreachable,
        };
        var count: usize = 0;
        for (effects.slice()) |effect| if (expected != null and std.meta.activeTag(effect) == expected.?) {
            count += 1;
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(expected != null)), count);
    };
}

test "the shared row fitter translates source marks through normalization and clipping" {
    const Case = struct {
        text: []const u8,
        source: ?ByteSpan,
        room: usize = 40,
        keep: Keep = .head,
        unicode: bool = true,
        shown: []const u8,
        span: ?ByteSpan = null,
    };
    const cases = [_]Case{
        .{ .text = "Verify", .source = .{ .start = 0, .len = 6 }, .shown = "Verify", .span = .{ .start = 0, .len = 6 } },
        .{ .text = "界 Verify the project", .source = .{ .start = 4, .len = 6 }, .shown = "界 Verify the project", .span = .{ .start = 4, .len = 6 } },
        .{ .text = "界 Verify the project", .source = .{ .start = 4, .len = 6 }, .unicode = false, .shown = "? Verify the project", .span = .{ .start = 2, .len = 6 } },
        .{ .text = "Verify 界", .source = .{ .start = 0, .len = 6 }, .shown = "Verify 界", .span = .{ .start = 0, .len = 6 } },
        .{ .text = "Verify 界", .source = .{ .start = 0, .len = 6 }, .unicode = false, .shown = "Verify ?", .span = .{ .start = 0, .len = 6 } },
        .{ .text = "界Verify", .source = .{ .start = 0, .len = 9 }, .shown = "界Verify", .span = .{ .start = 0, .len = 9 } },
        .{ .text = "界Verify", .source = .{ .start = 0, .len = 9 }, .unicode = false, .shown = "?Verify", .span = .{ .start = 0, .len = 7 } },
        .{ .text = "\tVerify", .source = .{ .start = 1, .len = 6 }, .shown = " Verify", .span = .{ .start = 1, .len = 6 } },
        .{ .text = "\tVerify", .source = .{ .start = 1, .len = 6 }, .unicode = false, .shown = " Verify", .span = .{ .start = 1, .len = 6 } },
        .{ .text = "\x01 Verify", .source = .{ .start = 2, .len = 6 }, .shown = "? Verify", .span = .{ .start = 2, .len = 6 } },
        .{ .text = "\xff Verify", .source = .{ .start = 2, .len = 6 }, .shown = "? Verify", .span = .{ .start = 2, .len = 6 } },
        .{ .text = "Ver\tify", .source = .{ .start = 0, .len = 7 }, .shown = "Ver ify", .span = .{ .start = 0, .len = 7 } },
        .{ .text = "Ver\nify", .source = .{ .start = 0, .len = 7 }, .shown = "Ver↵ify", .span = .{ .start = 0, .len = 9 } },
        .{ .text = "Ver\nify", .source = .{ .start = 0, .len = 7 }, .unicode = false, .shown = "Ver|ify", .span = .{ .start = 0, .len = 7 } },
        .{ .text = "界 Verify the project", .source = .{ .start = 4, .len = 6 }, .room = 9, .shown = "界 Verif…", .span = .{ .start = 4, .len = 5 } },
        .{ .text = "界 Verify the project", .source = .{ .start = 4, .len = 6 }, .room = 9, .unicode = false, .shown = "? Veri...", .span = .{ .start = 2, .len = 4 } },
        .{ .text = "界 Verify the project", .source = .{ .start = 4, .len = 6 }, .room = 3, .shown = "界…" },
        .{ .text = "界 Verify the project", .source = .{ .start = 4, .len = 6 }, .room = 3, .unicode = false, .shown = "..." },
        .{ .text = "Verify", .source = .{ .start = 0, .len = 6 }, .room = 0, .shown = "" },
        .{ .text = "Verify", .source = .{ .start = 0, .len = 6 }, .room = 1, .shown = "…" },
        .{ .text = "Verify", .source = .{ .start = 0, .len = 6 }, .room = 1, .unicode = false, .shown = "." },
        .{ .text = "Verify", .source = .{ .start = 0, .len = 6 }, .room = 1, .keep = .tail, .shown = "…" },
        .{ .text = "Verify", .source = .{ .start = 0, .len = 6 }, .room = 1, .keep = .tail, .unicode = false, .shown = "." },
        .{ .text = "界 Verify", .source = .{ .start = 4, .len = 6 }, .room = 6, .keep = .tail, .shown = "…erify", .span = .{ .start = 3, .len = 5 } },
        .{ .text = "界 Verify", .source = .{ .start = 4, .len = 6 }, .room = 6, .keep = .tail, .unicode = false, .shown = "...ify", .span = .{ .start = 3, .len = 3 } },
        .{ .text = "界 Verify", .source = .{ .start = 0, .len = 3 }, .room = 6, .keep = .tail, .shown = "…erify" },
        .{ .text = "界 Verify", .source = .{ .start = 0, .len = 3 }, .room = 6, .keep = .tail, .unicode = false, .shown = "...ify" },
        .{ .text = "Verify 界", .source = .{ .start = 0, .len = 10 }, .room = 4, .keep = .tail, .shown = "… 界", .span = .{ .start = 3, .len = 4 } },
        .{ .text = "Verify 界", .source = .{ .start = 0, .len = 10 }, .room = 4, .keep = .tail, .unicode = false, .shown = "...?", .span = .{ .start = 3, .len = 1 } },
        .{ .text = "e\u{301}clair", .source = .{ .start = 0, .len = 1 }, .room = 5, .shown = "e\u{301}cla…", .span = .{ .start = 0, .len = 3 } },
        .{ .text = "e\u{301}clair", .source = .{ .start = 0, .len = 1 }, .room = 5, .unicode = false, .shown = "e?...", .span = .{ .start = 0, .len = 1 } },
        .{ .text = "e\u{301}clair", .source = .{ .start = 1, .len = 2 }, .room = 5, .shown = "e\u{301}cla…", .span = .{ .start = 0, .len = 3 } },
        .{ .text = "e\u{301}clair", .source = .{ .start = 1, .len = 2 }, .room = 5, .unicode = false, .shown = "e?...", .span = .{ .start = 1, .len = 1 } },
        .{ .text = "Verify", .source = null, .shown = "Verify" },
        .{ .text = "Verify", .source = .{ .start = 0, .len = 0 }, .shown = "Verify" },
        .{ .text = "Verify", .source = .{ .start = 99, .len = 1 }, .shown = "Verify" },
        .{ .text = "Verify", .source = .{ .start = 5, .len = std.math.maxInt(usize) }, .shown = "Verify", .span = .{ .start = 5, .len = 1 } },
    };
    for (std.enums.values(gwidth.Method)) |method| for (cases) |case| {
        errdefer std.debug.print("source={s} unicode={} room={} keep={t} method={t}\n", .{ case.text, case.unicode, case.room, case.keep, method });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const caps: Caps = .{ .unicode = case.unicode, .width = method };
        const shown = try fittedMarked(arena.allocator(), caps, case.text, case.room, case.keep, case.source);
        try std.testing.expectEqualStrings(case.shown, shown.piece.bytes);
        try std.testing.expectEqualDeep(case.span, shown.span);
        const plain = try fitted(arena.allocator(), caps, case.text, case.room, case.keep);
        try std.testing.expectEqualDeep(plain, shown.piece);
    };
}

test "the shared row fitter handles no description cells without allocating or underflowing" {
    for ([_]Keep{ .head, .tail }) |keep| {
        var storage: [0]u8 = .{};
        var fixed: std.heap.FixedBufferAllocator = .init(&storage);
        const shown = try fitted(fixed.allocator(), .{}, "description", 0, keep);
        try std.testing.expectEqualStrings("", shown.bytes);
        try std.testing.expectEqual(@as(usize, 0), shown.cells);
        const marked = try fittedMarked(fixed.allocator(), .{}, "description", 0, keep, .{ .start = 0, .len = 6 });
        try std.testing.expectEqualDeep(shown, marked.piece);
        try std.testing.expectEqual(@as(?ByteSpan, null), marked.span);
    }
}

test "Option session navigation opens adjacent projected chats anchored to conversation" {
    for ([_]u16{ 46, 140 }) |width| for ([_]Action{ .previous_session, .next_session }) |action| {
        var state = try opened(&mixed);
        defer testRelease(&state);
        _ = try step(&state, .{ .layout = .{ .size = .{ .width = width, .height = 30 } } });
        for (0..state.order.items.len) |at| {
            const open = state.rows.items[state.order.items[at]].reference;
            _ = try step(&state, .{ .conversation = open });
            state.cursor.selected = .settings;
            const target = if (action == .previous_session) at -| 1 else @min(at + 1, state.order.items.len - 1);
            const reference = state.rows.items[state.order.items[target]].reference;
            const effects = try step(&state, .{ .input = .{ .key = .{ .action = action } } });
            var navigations: usize = 0;
            for (effects.slice()) |effect| switch (effect) {
                .focus_chat => {
                    try std.testing.expectEqual(at, target);
                    navigations += 1;
                },
                .open => |actual| {
                    try std.testing.expect(target != at);
                    try std.testing.expectEqual(reference, actual.reference);
                    navigations += 1;
                },
                .compose, .new_session, .open_settings => return error.UnexpectedNavigation,
                else => {},
            };
            try std.testing.expectEqual(@as(usize, 1), navigations);
            try std.testing.expectEqual(Selection{ .session = reference }, state.cursor.selected);
            try std.testing.expectEqual(@as(?Reference, open), state.conversing);
        }
        _ = try step(&state, .{ .conversation = "zzzzzz".* });
        try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .{ .action = action } } }));
    };
}

test "Option session navigation respects a Host upgrade" {
    for ([_]Action{ .previous_session, .next_session }) |action| {
        var state = try opened(&mixed);
        defer testRelease(&state);
        state.upgrade = .{ .after = .blocked };
        const open = state.rows.items[state.order.items[1]].reference;
        _ = try step(&state, .{ .conversation = open });
        const effects = try step(&state, .{ .input = .{ .key = .{ .action = action } } });
        for (effects.slice()) |effect| try std.testing.expect(effect != .open and effect != .compose and effect != .open_settings);
        try std.testing.expectEqual(@as(?Reference, open), state.conversing);
        try expectNotice(&state, state_marks.attention_sign ++ upgrade_recovery);
    }
}

test "Option session navigation skips paired New Session Archived and Settings controls" {
    for ([_]u16{ 46, 140 }) |width| for ([_]Action{ .previous_session, .next_session }) |action| for ([_]Selection{ .new_session, .sessions, .archived, .settings }) |control| for ([_]bool{ false, true }) |chat_open| {
        var state = try opened(&mixed);
        defer testRelease(&state);
        _ = try step(&state, .{ .layout = .{ .size = .{ .width = width, .height = 30 } } });
        const anchor: usize = state.order.items.len / 2;
        if (chat_open) _ = try step(&state, .{ .conversation = state.rows.items[state.order.items[anchor]].reference });
        state.cursor.selected = control;
        const target = if (chat_open) (if (action == .previous_session) anchor - 1 else anchor + 1) else (if (action == .previous_session) state.order.items.len - 1 else 0);
        const expected = state.rows.items[state.order.items[target]].reference;
        const effects = try step(&state, .{ .input = .{ .key = .{ .action = action } } });
        var opens: usize = 0;
        for (effects.slice()) |effect| switch (effect) {
            .open => |reference| {
                try std.testing.expectEqual(expected, reference.reference);
                opens += 1;
            },
            .compose, .new_session, .open_settings => return error.UnexpectedNavigation,
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), opens);
        try std.testing.expectEqual(Selection{ .session = expected }, state.cursor.selected);
    };
    for ([_]Action{ .previous_session, .next_session }) |action| for ([_]Selection{ .new_session, .sessions, .archived, .settings }) |control| {
        var empty = try opened(&.{});
        defer testRelease(&empty);
        empty.cursor.selected = control;
        const effects = try step(&empty, .{ .input = .{ .key = .{ .action = action } } });
        try expectEffects(&.{}, effects);
        try std.testing.expectEqual(control, empty.cursor.selected);
    };
}

fn projectionCase8() !void {
    var baseline = try opened(&mixed);
    defer testRelease(&baseline);
    var rows = mixed;
    rows[0].pin_order = 7;
    rows[1].pin_order = std.math.maxInt(i64);
    var state = try opened(&rows);
    defer testRelease(&state);
    try std.testing.expectEqual(rows[1].reference, state.rows.items[state.order.items[0]].reference);
    try std.testing.expectEqual(rows[0].reference, state.rows.items[state.order.items[1]].reference);
    var remaining: usize = 2;
    for (baseline.order.items) |index| {
        const reference = baseline.rows.items[index].reference;
        if (std.mem.eql(u8, &reference, &rows[0].reference) or std.mem.eql(u8, &reference, &rows[1].reference)) continue;
        try std.testing.expectEqual(reference, state.rows.items[state.order.items[remaining]].reference);
        remaining += 1;
    }
    try std.testing.expectEqual(mixed.len, remaining);
    rows[0].state = .{ .working = ago(0) };
    rows[1].state = .{ .idle = ago(100) };
    _ = try refresh(&state, .changed, testToken(3), rows[0..2]);
    try std.testing.expectEqual(rows[1].reference, state.rows.items[state.order.items[0]].reference);
    try std.testing.expectEqual(rows[0].reference, state.rows.items[state.order.items[1]].reference);
    try std.testing.expectEqual(mixed.len, state.order.items.len);
}

test "Session pin empty visibility keeps archive membership and never counts a row twice" {
    for (std.enums.values(ArchiveFilter)) |filter| for (std.enums.values(ArchiveState)) |archive| {
        const row = session("k7m2qx", .{ .idle = ago(1) }, .{ .first = null, .pin_order = 1, .archive_state = archive });
        var state = try opened(&.{});
        defer testRelease(&state);
        state.archive = filter;
        state.archived.at_head = true;
        state.archived.reanchor = false;
        _ = try refresh(&state, .full, testToken(1), &.{row});
        const shown = @intFromBool(filter.includes(archive) and archive != .archived);
        try std.testing.expectEqual(shown, state.order.items.len);
        _ = try step(&state, .{ .conversation = row.reference });
        _ = try step(&state, .{ .conversation = null });
        try std.testing.expectEqual(shown, state.order.items.len);
    };
}

test "Session pin captured intent changes no selection or conversation and awaits canonical listing" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = mixed[1].reference });
    state.cursor.selected = .{ .session = mixed[1].reference };
    const selected = state.cursor.selected;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const captured = (try Lines.at(arena.allocator(), &state, 0, 80, .{}, 0)).?.alternate.?;
    const target = captured.pin.reference;
    const row = state.find(target).?;
    try std.testing.expect(row.pin_order == null);
    state.cursor.selected = .settings;
    const effects = try step(&state, .{ .clicked = .{ .target = captured } });
    const origin = try expectCommand(.pin, .{ .reference = target, .pinned = true }, effects);
    try std.testing.expect(effects.intent_admission == .admitted);
    try std.testing.expectEqual(Selection.settings, state.cursor.selected);
    try std.testing.expectEqual(mixed[1].reference, state.conversing.?);
    try std.testing.expect(state.find(target).?.pin_order == null);
    try std.testing.expect(((try step(&state, .{ .clicked = .{ .target = captured } })).intent_admission) == .refused);
    _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "pin-handle" } } });
    try std.testing.expect(((try step(&state, .{ .conversed = .{ .reference = target, .work = .idle, .input = .{ .pin = false } } })).intent_admission) == .refused);
    try std.testing.expect(state.find(target).?.pin_order == null);
    state.cursor.selected = selected;
}

test "session list tabs have explicit destinations active no-op and one selection owner" {
    for ([_]bool{ false, true }) |sidebar| for ([_]bool{ false, true }) |some| {
        var state = try opened(if (some) &mixed else &.{});
        defer testRelease(&state);
        if (sidebar) state.conversing = mixed[0].reference;
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = .sessions } }));
        try std.testing.expectEqual(Selection.sessions, state.cursor.selected);
        try std.testing.expectEqual(ArchiveFilter.active, state.archive);
        try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .enter } }));
        _ = try step(&state, .{ .input = .{ .key = .{ .action = .open_session } } });
        try std.testing.expectEqual(Selection.archived, state.cursor.selected);
        try std.testing.expectEqual(ArchiveFilter.active, state.archive);
        try std.testing.expect(hasEffect(try step(&state, .{ .input = .{ .key = .enter } }), .read_archived));
        try std.testing.expectEqual(Selection.archived, state.cursor.selected);
        try std.testing.expectEqual(ArchiveFilter.archived, state.archive);
        _ = try refresh(&state, .full, testToken(2), &.{});
        try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = .archived } }));
        try expectEffects(&.{}, try step(&state, .{ .input = .{ .key = .enter } }));
        _ = try step(&state, .{ .input = .{ .key = .left } });
        try std.testing.expectEqual(Selection.sessions, state.cursor.selected);
        try std.testing.expectEqual(ArchiveFilter.archived, state.archive);
        try std.testing.expect(!hasEffect(try step(&state, .{ .input = .{ .key = .enter } }), .list));
        try std.testing.expectEqual(ArchiveFilter.active, state.archive);
        try std.testing.expectEqual(@as(usize, 0), state.request_count);
        try std.testing.expectEqual(@as(?Reference, if (sidebar) mixed[0].reference else null), state.conversing);
    };
}

test "session list state ages are compact stable against redraw and reset on state transition" {
    const cases = .{ .{ @as(u64, 120), "2m" }, .{ @as(u64, 18 * 3600), "18h" }, .{ @as(u64, 86400), "1d" }, .{ @as(u64, 3 * 86400), "3d" } };
    inline for (cases) |case| for (kind_cases) |kind| {
        var work = kind.state;
        switch (work) {
            inline else => |*value| value.since = test_now_s - case[0],
        }
        if (work == .retrying) work.retrying.due_at_ms = (test_now_s + 60) * 1000;
        var state = try opened(&.{session("aaaaaa", work, .{ .label = "A useful session" })});
        defer testRelease(&state);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const first = try segmentText(arena.allocator(), (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), 46, .{}, 0)).?.segments);
        try std.testing.expect(std.mem.endsWith(u8, first, try std.fmt.allocPrint(arena.allocator(), "{s} ", .{if (rules.get(work).spins) "" else rules.get(work).held orelse case[1]})));
        const again = try segmentText(arena.allocator(), (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), 46, .{}, 9)).?.segments);
        try std.testing.expect(std.mem.endsWith(u8, again, try std.fmt.allocPrint(arena.allocator(), "{s} ", .{if (rules.get(work).spins) "" else rules.get(work).held orelse case[1]})));
        const now = state.now_ms;
        _ = try step(&state, .{ .conversation = "aaaaaa".* });
        _ = try step(&state, .{ .observed = .{ .reference = "aaaaaa".*, .read_version = testToken(2), .work = fixtureWork(.{ .state = .{ .finished = .{ .since = test_now_s - 1 } } }), .opening = false } });
        const changed = try segmentText(arena.allocator(), (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), 46, .{}, 0)).?.segments);
        try std.testing.expectEqualStrings("now ", changed[changed.len - 4 ..]);
        try std.testing.expectEqual(now, state.now_ms);
    };
}

test "approval rows require no command reads across waiting Action and conversation changes" {
    const states = [_]WorkState{
        .{ .approval = ago(10) },
        .{ .tool = .{ .since = test_now_s - 10, .call = 0, .description = null, .running = 1, .approvals = 1 } },
    };
    for (states) |work| for ([_]?Reference{ null, "asking".*, "other1".* }) |open| {
        var state = try testState();
        defer testRelease(&state);
        _ = try step(&state, .{ .tick = test_now_s * 1000 });
        state.conversing = open;
        var waiting = session("asking", work, .{ .label = "Waiting", .first_action = 41 });
        try expectEffects(&.{}, try respond(&state, .full, testToken(1), &.{waiting}));
        waiting.first_action = 42;
        waiting.actions.decide = 42;
        try expectEffects(&.{}, try refresh(&state, .changed, testToken(2), &.{waiting}));
        state.conversing = null;
        try expectEffects(&.{}, try refresh(&state, .not_modified, testToken(2), &.{}));
    };
}

test "OVM-1 overview marks and ages across states and spinner frames" {
    {
        var state = try opened(&spinning);
        defer testRelease(&state);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var changed: usize = 0;
        for (0..Lines.count(&state)) |line| {
            const two = (try Lines.at(arena.allocator(), &state, line, 80, .{}, 2)).?;
            const three = (try Lines.at(arena.allocator(), &state, line, 80, .{}, 3)).?;
            try std.testing.expectEqual(two.segments.len, three.segments.len);
            for (two.segments, three.segments) |a, b| if (!std.mem.eql(u8, a.text, b.text)) {
                try std.testing.expectEqualStrings(spinner[2], a.text);
                try std.testing.expectEqualStrings(spinner[3], b.text);
                try std.testing.expect(Lines.spins(&state, line, .{}));
                changed += 1;
            };
            try std.testing.expect(!Lines.spins(&state, line, .{ .depth = .none }));
        }
        try std.testing.expectEqual(@as(usize, 3), changed);
    }

    {
        comptime std.debug.assert(kind_cases.len == std.enums.values(Kind).len);
        for (kind_cases, std.enums.values(Kind)) |case, kind| {
            try std.testing.expectEqual(kind, std.meta.activeTag(case.state));
            var state = try opened(&.{session("k7m2qx", case.state, .{ .label = "Write the notes" })});
            defer testRelease(&state);
            for ([_]Caps{ .{}, .{ .unicode = false } }, [_][]const u8{ case.unicode, case.ascii }) |caps, expected| {
                const text = try screenText(&state, 80, 24, caps);
                defer std.testing.allocator.free(text);
                var lines = std.mem.splitScalar(u8, text, '\n');
                try std.testing.expectEqualStrings(if (caps.unicode) tab_row_80 else tab_row_80_ascii, lines.next().?);
                try std.testing.expectEqualStrings(expected, lines.next().?);
            }
            state.cursor.selected = .new_session;
            var unselected = try Frame.of(&state, 80, 24, .{}, 0);
            defer unselected.deinit();
            try std.testing.expectEqual(case.colour, unselected.styleAt(1, 1).?.colour);
        }
    }
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const later: WorkState = .{ .retrying = .{ .since = test_now_s - 30, .due_at_ms = (test_now_s + 18) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_http_429"), .attempt = 2 } };
        const beside_bash: WorkState = .{ .tool = .{ .since = test_now_s - 60, .call = 0, .description = bounded(session_work.max_description_bytes, "Run the logic tests"), .running = 1, .approvals = 1 } };
        const started = First{ .position = 1, .admission = 4, .sender = "a5k1ng".*, .content = test_first };
        var state = try opened(&.{
            session("a5k1ng", .{ .approval = ago(120) }, .{ .label = "Fix flaky store test" }),
            session("b4sh01", beside_bash, .{ .label = "Asking beside Bash" }),
            session("q00001", .{ .pending = ago(10) }, .{ .label = "Check install script" }),
            session("r3try0", later, .{ .label = "Investigate retry storm" }),
            session("f4iled", .{ .failed = .{ .since = test_now_s - 20 * 60, .code = bounded(session_work.max_code_bytes, "provider_http_401"), .resets_at = null } }, .{ .label = "Benchmark memory", .first = started }),
            session("0ther0", .{ .failed = .{ .since = test_now_s - 60, .code = bounded(session_work.max_code_bytes, "provider_output_invalid"), .resets_at = null } }, .{ .label = "Odd failure", .first = started }),
            session("s70pd0", .{ .stopped = .{ .since = test_now_s - 90, .cause = .stop } }, .{ .label = "Stopped by me", .first = started }),
        });
        defer testRelease(&state);
        state.cursor.selected = .new_session;
        const a = arena.allocator();
        try expectRow(try rowOf(a, &state, "Fix flaky store test", 100, .{}), 100, &.{ .{ "●", .attention }, .{ "Fix flaky store test", .normal }, .{ "2m", .quiet } });
        try expectRow(try rowOf(a, &state, "Asking beside Bash", 100, .{}), 100, &.{ .{ "●", .attention }, .{ "Asking beside Bash", .normal }, .{ "1m", .quiet } });
        try expectRow(try rowOf(a, &state, "Check install script", 100, .{}), 100, &.{ .{ "◌", .quiet }, .{ "Check install script", .normal }, .{ "now", .quiet } });
        try expectRow(try rowOf(a, &state, "Investigate retry storm", 100, .{}), 100, &.{ .{ "◝", .attention }, .{ "Investigate retry storm", .normal }, .{ "retrying", .quiet } });
        try expectRow(try rowOf(a, &state, "Benchmark memory", 100, .{}), 100, &.{ .{ "×", .failure }, .{ "Benchmark memory", .normal }, .{ "20m", .quiet } });
        try expectRow(try rowOf(a, &state, "Odd failure", 100, .{}), 100, &.{ .{ "×", .failure }, .{ "Odd failure", .normal }, .{ "1m", .quiet } });
        try expectRow(try rowOf(a, &state, "Stopped by me", 100, .{}), 100, &.{ .{ "▪", .normal }, .{ "Stopped by me", .normal }, .{ "1m", .quiet } });
    }
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var state = try opened(&.{
            session("f4iled", .{ .failed = .{ .since = test_now_s - 20 * 60, .code = bounded(session_work.max_code_bytes, "provider_http_401"), .resets_at = null } }, .{ .label = "Benchmark memory" }),
        });
        defer testRelease(&state);
        state.cursor.selected = .new_session;
        try expectRow(try rowOf(arena.allocator(), &state, "Benchmark memory", 40, .{}), 40, &.{ .{ "×", .failure }, .{ "Benchmark memory", .normal }, .{ "20m", .quiet } });
    }
    {
        for (kind_cases, 0..) |case, index| for ([_]u16{ 40, 140 }) |width| {
            var listed = session("k7m2qx", case.state, .{ .label = "A useful Session name", .first_action = 7 });
            var state = try opened(&.{listed});
            defer testRelease(&state);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const first = (try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), width, .{}, 0)).?.segments;
            const prefix = try std.fmt.allocPrint(arena.allocator(), "{s}A useful Session name", .{([_][]const u8{ "○ ", "◌ ", "◜ ", "◝ ", "◜ ", "● ", "◝ ", "", "× ", "▪ " })[index]});
            var buffer: [8]u8 = undefined;
            const shown = rules.get(classOf(&state, &state.rows.items[0]).kind);
            const age_text = if (shown.spins) "" else shown.held orelse (Age{ .elapsed = listed.state.since() }).text(&buffer, state.now_ms);
            const expected = [_][]const u8{ prefix, age_text };
            try expectLine(first, width, if (age_text.len == 0) expected[0..1] else expected[0..]);
            try std.testing.expectEqual(Colour.normal, (try styleOf(first, "A useful Session name")).colour);
            try std.testing.expect(!(try styleOf(first, "A useful Session name")).bold);
            const first_text = try segmentText(arena.allocator(), first);
            try std.testing.expect(std.mem.startsWith(u8, first_text, " "));
            try std.testing.expect(std.mem.endsWith(u8, first_text, " "));
            try std.testing.expect(std.mem.indexOf(u8, first_text, "drift") == null);
            try std.testing.expect(std.mem.indexOf(u8, first_text, "All tests pass.") == null);
            state.cursor.selected = .new_session;
            try std.testing.expectEqual(Colour.normal, (try styleOf((try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), width, .{}, 0)).?.segments, "A useful Session name")).colour);
        };
    }
    {
        var state = try opened(&spinning);
        defer testRelease(&state);
        state.cursor.selected = .new_session;
        for (0..spinner.len + 1) |frame| {
            const text = try frameText(&state, 80, 24, .{}, frame);
            defer std.testing.allocator.free(text);
            const turn = spinner[frame % spinner.len];
            try std.testing.expectEqualStrings(turn, markOf(text, "Mine, thinking"));
            try std.testing.expectEqualStrings(turn, markOf(text, "Mine, running"));
            try std.testing.expectEqualStrings("●", markOf(text, "Mine, asking"));
            try std.testing.expectEqualStrings("◌", markOf(text, "Mine, queued"));
            try std.testing.expectEqualStrings("◝", markOf(text, "Mine, retrying"));
            try std.testing.expectEqualStrings("◝", markOf(text, "Mine, stopping"));
            try std.testing.expectEqualStrings(turn, markOf(text, "Theirs, thinking"));
            try std.testing.expectEqualStrings("", markOf(text, "Theirs, finished"));
            var screen = try Frame.of(&state, 80, 24, .{}, frame);
            defer screen.deinit();
            try std.testing.expect(anySpins(&state, .{}));
            const mine = std.mem.count(u8, text[0..std.mem.indexOf(u8, text, "Mine, thinking").?], "\n");
            try std.testing.expectEqual(Style{ .colour = .ink }, screen.styleAt(mine, 1).?);
        }
        state.cursor.selected = .{ .session = "y0urs1".* };
        _ = try press(&state, .stop);
        _ = try press(&state, .stop);
        try std.testing.expect(state.openStop("y0urs1".*) != null);
        const asked = try frameText(&state, 80, 24, .{}, 1);
        defer std.testing.allocator.free(asked);
        try std.testing.expectEqualStrings(spinner[1], markOf(asked, "Mine, thinking"));
        for ([_]Caps{ .{ .unicode = false }, .{ .depth = .none }, .{ .unicode = false, .depth = .none }, .{} }, 0..) |caps, at| {
            if (at == 3) try testWalkTo(&state, true);
            const first = try screenText(&state, 80, 24, caps);
            defer std.testing.allocator.free(first);
            for (1..spinner.len + 1) |frame| {
                const text = try frameText(&state, 80, 24, caps, frame);
                defer std.testing.allocator.free(text);
                try std.testing.expectEqualStrings(first, text);
                try std.testing.expect(!anySpins(&state, caps));
            }
        }
    }
    const ages = [_]struct { seconds: u64, text: []const u8 }{
        .{ .seconds = 0, .text = "now" },
        .{ .seconds = 59, .text = "now" },
        .{ .seconds = 60, .text = "1m" },
        .{ .seconds = 119, .text = "1m" },
        .{ .seconds = 120, .text = "2m" },
        .{ .seconds = 3599, .text = "59m" },
        .{ .seconds = 3600, .text = "1h" },
        .{ .seconds = 7200, .text = "2h" },
        .{ .seconds = 86399, .text = "23h" },
        .{ .seconds = 86400, .text = "1d" },
    };
    const expected_marks = [_][]const u8{ "○", "◌", "◝", "◝", "◝", "●", "◝", " ", "×", "▪" };
    const expected_ascii = [_][]const u8{ "o", ":", "*", "*", "*", "?", "*", " ", "x", "#" };
    for (kind_cases, 0..) |case, kind| for (ages) |age| for ([_]u16{ 46, 140 }) |width| for ([_]bool{ false, true }) |conversing| for ([_]bool{ false, true }) |unicode_marks| {
        var work = case.state;
        switch (work) {
            inline else => |*value| value.since = test_now_s - age.seconds,
        }
        if (work == .retrying) work.retrying.due_at_ms = (test_now_s + 120) * 1000;
        var state = try opened(&.{session("aaaaaa", work, .{ .label = "Domain row", .yours = true })});
        defer testRelease(&state);
        if (conversing) state.conversing = "aaaaaa".*;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const caps: Caps = .{ .unicode = unicode_marks };
        const segments = ((try Lines.at(arena.allocator(), &state, Lines.lineOf(&state, 0), width, caps, 1)).?).segments;
        const text = try segmentText(arena.allocator(), segments);
        const mark = if (unicode_marks) expected_marks[kind] else expected_ascii[kind];
        const prefix = try std.fmt.allocPrint(arena.allocator(), " {s} Domain row", .{mark});
        try std.testing.expectEqualStrings(prefix, text[0..prefix.len]);
        const is_spinning = unicode_marks and (work == .working or work == .tool);
        const held: ?[]const u8 = switch (work) {
            .working, .tool => "working",
            .retrying => "retrying",
            .stopping => "stopping",
            else => null,
        };
        if (is_spinning) {
            try std.testing.expectEqualStrings(prefix, std.mem.trimEnd(u8, text, " "));
        } else if (held) |word| {
            const suffix = try std.fmt.allocPrint(arena.allocator(), "{s} ", .{word});
            try std.testing.expectEqualStrings(suffix, text[text.len - suffix.len ..]);
        } else {
            const suffix = try std.fmt.allocPrint(arena.allocator(), "{s} ", .{age.text});
            try std.testing.expectEqualStrings(suffix, text[text.len - suffix.len ..]);
        }
        try std.testing.expect(std.mem.indexOf(u8, text, "✓") == null);
        try std.testing.expectEqual(@as(usize, width), measured(caps, unicode_glyphs, text));
        for ([_]bool{ false, true }) |sidebar| {
            state.sidebar = if (sidebar) test_sidebar_days else null;
            const tabs = try segmentText(arena.allocator(), (try controls(arena.allocator(), &state, true, width, caps)).segments);
            try std.testing.expectEqual(@as(usize, text_column), std.mem.indexOf(u8, tabs, "Chats").?);
            try std.testing.expect(std.mem.endsWith(u8, tabs, if (!sidebar and width >= 37) (if (caps.unicode) "✚ New " else "+ New ") else if (caps.unicode) "✚ " else "+ "));
            try std.testing.expectEqual(@as(usize, width), measured(caps, unicode_glyphs, tabs));
            try std.testing.expect(std.mem.indexOf(u8, tabs, "New chat") == null);
        }
    };
}

test "OVM-2 overview redraw deadlines follow visible changing content" {
    try std.testing.expectEqual(@as(u64, 120), spin_interval_ms);
    {
        var rows: [31]Listed = undefined;
        rows[0] = session("w0rk00", .{ .working = ago(0) }, .{ .label = "Write the notes", .yours = true });
        for (rows[1..], 1..) |*row, at| {
            var ref: [6]u8 = "idle00".*;
            _ = std.fmt.bufPrint(ref[4..], "{d:0>2}", .{at}) catch unreachable;
            row.* = session(&ref, .{ .idle = ago(7200 + at) }, .{ .label = "Wait for a reply" });
        }
        {
            var state = try opened(&rows);
            defer testRelease(&state);
            try std.testing.expect(anySpins(&state, .{}));
            _ = try refresh(&state, .changed, testToken(2), &.{session("w0rk00", .{ .finished = ago(0) }, .{ .label = "Write the notes", .yours = true })});
            try std.testing.expect(!anySpins(&state, .{}));
        }
        rows[0] = session("w0rk00", .{ .working = ago(0) }, .{ .label = "Write the notes" });
        var state = try opened(&rows);
        defer testRelease(&state);
        try std.testing.expect(anySpins(&state, .{}));
    }
    const Case = struct { remaining: ?u64, text: []const u8, delay: ?u64 };
    const cases = [_]Case{
        .{ .remaining = null, .text = "Quota used up.", .delay = null },
        .{ .remaining = 0, .text = "", .delay = null },
        .{ .remaining = 1, .text = "Quota used up. Resets in under a minute.", .delay = 750 },
        .{ .remaining = 59, .text = "Quota used up. Resets in under a minute.", .delay = 58_750 },
        .{ .remaining = 60, .text = "Quota used up. Resets in 1m.", .delay = 750 },
        .{ .remaining = 61, .text = "Quota used up. Resets in 1m.", .delay = 1_750 },
        .{ .remaining = 119, .text = "Quota used up. Resets in 1m.", .delay = 59_750 },
        .{ .remaining = 120, .text = "Quota used up. Resets in 2m.", .delay = 750 },
        .{ .remaining = 180, .text = "Quota used up. Resets in 3m.", .delay = 750 },
        .{ .remaining = 200, .text = "Quota used up. Resets in 3m.", .delay = 20_750 },
        .{ .remaining = 3599, .text = "Quota used up. Resets in 59m.", .delay = 59_750 },
        .{ .remaining = 3600, .text = "Quota used up. Resets in 1h.", .delay = 750 },
        .{ .remaining = 86399, .text = "Quota used up. Resets in 23h.", .delay = 3_599_750 },
        .{ .remaining = 86400, .text = "Quota used up. Resets in 1d.", .delay = 750 },
    };
    const Screen = enum { unicode, indexed, ascii, colourless, stale, peer };
    for (cases) |case| for ([_]bool{ false, true }) |header| for ([_]bool{ false, true }) |ages| for ([_]bool{ false, true }) |working| for (std.enums.values(Screen)) |screen| for ([_]u64{ 1000, 1199 }) |awake_ms| for ([_]u16{ 46, 140 }) |width| {
        var state = try opened(&.{
            failedRow("quota0", 120, "provider_quota", if (case.remaining) |seconds| test_now_s + seconds else null),
            session("age000", .{ .idle = ago(50) }, .{ .label = "Age row", .yours = true }),
            session("work00", .{ .working = ago(10) }, .{ .label = "Working row", .yours = screen != .peer }),
        });
        defer testRelease(&state);
        state.now_ms += 250;
        try testWalkTo(&state, screen == .stale);
        const caps: Caps = .{ .unicode = screen != .ascii, .depth = if (screen == .colourless) .none else if (screen == .indexed) .indexed else .direct };
        const row_age = position(&state, "age000".*).?;
        const row_work = position(&state, "work00".*).?;
        const drawn: Drawn = .{
            .first = if (working) row_work else if (ages) row_age else 0,
            .end = if (ages) row_age + 1 else if (working) row_work + 1 else 0,
            .header = header,
        };
        try std.testing.expect(position(&state, "quota0".*).? >= drawn.end);
        var expected: ?u64 = if (header) case.delay else null;
        if (ages) expected = @min(expected orelse 9_750, 9_750);
        if (working and (screen == .unicode or screen == .indexed or screen == .peer)) {
            const delay: u64 = if (awake_ms == 1000) 80 else 1;
            expected = @min(expected orelse delay, delay);
        }
        try std.testing.expectEqual(if (expected) |delay| @as(?u64, awake_ms + delay) else null, nextRedrawAt(&state, drawn, caps, awake_ms));
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const text = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &state, width, caps));
        try std.testing.expectEqualStrings(case.text, std.mem.trim(u8, text, " "));
        if (header and !ages and !working) if (case.delay) |delay| {
            state.now_ms += delay;
            const changed = try segmentText(arena.allocator(), try headerSegments(arena.allocator(), &state, width, caps));
            try std.testing.expect(!std.mem.eql(u8, text, changed));
        };
    };
}

test "presentation age owner shares minute hour and day text boundaries without seconds" {
    const cases = [_]struct { age: u64, text: []const u8, delay: ?u64 }{
        .{ .age = 0, .text = "now", .delay = 59_750 },
        .{ .age = 59, .text = "now", .delay = 750 },
        .{ .age = 60, .text = "1m", .delay = 59_750 },
        .{ .age = 3599, .text = "59m", .delay = 750 },
        .{ .age = 3600, .text = "1h", .delay = 3_599_750 },
        .{ .age = 86399, .text = "23h", .delay = 750 },
        .{ .age = 86400, .text = "1d", .delay = 86_399_750 },
        .{ .age = 999 * 86400, .text = "999d", .delay = null },
    };
    const now_ms = test_now_s * 1000 + 250;
    for (cases) |case| {
        const age: Age = .{ .elapsed = test_now_s - case.age };
        var buffer: [8]u8 = undefined;
        try std.testing.expectEqualStrings(case.text, age.text(&buffer, now_ms));
        try std.testing.expectEqual(if (case.delay) |delay| @as(?u64, now_ms + delay) else null, age.nextAt(now_ms));
    }
}

test "sidebar update admission binds drawn availability run and frontend readiness" {
    const versions = [_]?upgrade_status.Version{ null, .{ .schema = 76, .patch = 0 }, .{ .schema = 77, .patch = 0 } };
    const failed: upgrade_status.Run = .{ .ended = .{ .how = .{ .failed = .download }, .outcome = .unchanged } };
    for (versions) |drawn| for (versions) |current| for ([_]?upgrade_status.Run{ null, failed, .checking }) |drawn_run| for ([_]?upgrade_status.Run{ null, failed, .checking }) |current_run| for ([_]bool{ false, true }) |admitted| {
        var state: State = undefined;
        try testInit(&state, .{ .home = "/h" });
        defer testRelease(&state);
        _ = try step(&state, .{ .release = .{ .latest = if (current) |version| .{ .newer = version } else .unknown } });
        state.upgrade.run = current_run;
        const expected = admitted and std.meta.eql(drawn, current) and std.meta.eql(drawn_run, current_run) and (current_run == null or !current_run.?.going());
        _ = try step(&state, .{ .clicked = .{ .target = .{ .update = .{ .available = drawn, .run = drawn_run } }, .upgrade = .{ .switching = !admitted, .busy = .{} } } });
        if (expected) try std.testing.expect(state.upgrade.run.? == .checking) else try std.testing.expect(std.meta.eql(current_run, state.upgrade.run));
    };
}

test "initial presentation core releases for live answer deadline failure and Host loss" {
    const Outcome = enum { early, late, failed, empty, host_lost, host_unavailable };
    for ([_]u16{ 46, 140 }) |width| for (std.enums.values(Outcome)) |outcome| {
        var state = try testState();
        defer testRelease(&state);
        _ = try step(&state, .{ .launch_start = .defaults });
        _ = try step(&state, .{ .presentation_start = 1000 });
        try std.testing.expect(state.initialPresentation(true) == .held);
        _ = try step(&state, .{ .launch_size = .{ .size = .{ .width = width, .height = 30 }, .wide = width >= 100 } });
        _ = try step(&state, .{ .tick = test_now_s * 1000 });
        const held_unknown = state.presentation_revision;
        _ = try step(&state, .{ .presentation_tick = .{ .now_ms = 1001, .list_visible = null, .host_unavailable = false } });
        try std.testing.expectEqual(held_unknown, state.presentation_revision);
        const held_before = state.presentation_revision;
        _ = try step(&state, .{ .presentation_tick = .{ .now_ms = 1149, .list_visible = true, .host_unavailable = false } });
        try std.testing.expectEqual(held_before, state.presentation_revision);
        try std.testing.expect(state.initialPresentation(true) == .held);
        const revision = state.presentation_revision;
        switch (outcome) {
            .early, .empty => {
                const held_partial = state.presentation_revision;
                _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{}, .answer = null } } });
                try std.testing.expectEqual(held_partial, state.presentation_revision);
                try std.testing.expect(state.initialPresentation(true) == .held);
                const rows = [_]Listed{session("live01", .{ .idle = ago(1) }, .{ .label = "Live Session" })};
                const held_answer = state.presentation_revision;
                _ = try respond(&state, .full, testToken(1), if (outcome == .empty) &.{} else &rows);
                try std.testing.expect(state.presentation_revision != held_answer);
                try std.testing.expect(state.listedOnce());
                const text = try screenText(&state, width, 30, .{});
                defer std.testing.allocator.free(text);
                try std.testing.expect(std.mem.indexOf(u8, text, "Loading") == null);
                try std.testing.expect(std.mem.indexOf(u8, text, if (outcome == .empty) "No chats yet." else "Live Session") != null);
            },
            .late => {
                const held_deadline = state.presentation_revision;
                _ = try step(&state, .{ .presentation_tick = .{ .now_ms = 1150, .list_visible = true, .host_unavailable = false } });
                try std.testing.expect(state.presentation_revision != held_deadline);
                try std.testing.expect(if (width >= 100) state.launchPhase() == .waiting else state.launchPhase() == .done);
                try std.testing.expect(!state.listedOnce());
                const fallback = try screenText(&state, width, 30, .{});
                defer std.testing.allocator.free(fallback);
                try std.testing.expect(std.mem.indexOf(u8, fallback, "Loading") != null);
                const rows = [_]Listed{session("live01", .{ .idle = ago(1) }, .{ .label = "Live Session" })};
                _ = try respond(&state, .full, testToken(1), &rows);
                try std.testing.expect(state.listedOnce());
            },
            .failed => {
                const held_failed = state.presentation_revision;
                _ = try step(&state, .{ .list = .failed });
                try std.testing.expect(state.presentation_revision != held_failed);
                try std.testing.expect(state.walk.stale);
                try std.testing.expectEqual(.done, state.launchPhase());
            },
            .host_lost => {
                const held_lost = state.presentation_revision;
                _ = try step(&state, .{ .host = null });
                try std.testing.expect(state.presentation_revision != held_lost);
                try std.testing.expectEqual(.done, state.launchPhase());
            },
            .host_unavailable => {
                const held_unavailable = state.presentation_revision;
                _ = try step(&state, .{ .presentation_tick = .{ .now_ms = 1001, .list_visible = true, .host_unavailable = true } });
                try std.testing.expect(state.presentation_revision != held_unavailable);
                try std.testing.expect(if (width >= 100) state.launchPhase() == .waiting else state.launchPhase() == .done);
                try std.testing.expect(!state.hidesOverview());
            },
        }
        try std.testing.expect(state.initialPresentation(true) != .held);
        try std.testing.expect(state.presentation_revision > revision);
        try std.testing.expectEqual(.released, state.initialPresentation(true));
        _ = try step(&state, .presentation_presented);
        try std.testing.expectEqual(.done, state.initialPresentation(true));
        const held_again = state.presentation_revision;
        _ = try step(&state, .{ .presentation_tick = .{ .now_ms = 1200, .list_visible = true, .host_unavailable = false } });
        try std.testing.expectEqual(held_again, state.presentation_revision);
    };
}

test "launch core handles late list after presentation release" {
    const Release = enum { deadline, hidden, unavailable };
    const Listing = enum { empty, sessions };
    for ([_]u16{ 46, 140 }) |width| for (std.enums.values(Release)) |release| for (std.enums.values(Listing)) |listing| for ([_]bool{ false, true }) |size_first| {
        var state = try testState();
        defer testRelease(&state);
        _ = try step(&state, .{ .launch_start = .defaults });
        _ = try step(&state, .{ .presentation_start = 1000 });
        if (size_first) _ = try step(&state, .{ .launch_size = .{ .size = .{ .width = width, .height = 30 }, .wide = width >= 100 } });
        _ = try step(&state, .{ .tick = test_now_s * 1000 });
        _ = try step(&state, .{ .presentation_tick = .{
            .now_ms = if (release == .deadline) 1150 else 1001,
            .list_visible = release != .hidden,
            .host_unavailable = release == .unavailable,
        } });
        try std.testing.expectEqual(.released, state.initialPresentation(true));
        if (!size_first) _ = try step(&state, .{ .launch_size = .{ .size = .{ .width = width, .height = 30 }, .wide = width >= 100 } });
        var older = session("aaaaaa", .{ .idle = ago(1) }, .{ .first = null });
        var newest = session("bbbbbb", .{ .idle = ago(1) }, .{ .first = null });
        older.created_at = 1;
        newest.created_at = 2;
        const rows = [_]Listed{ older, newest };
        _ = try respond(&state, .full, testToken(1), if (listing == .empty) &.{} else &rows);
        const effects = try step(&state, .launch_poll);
        if (width < 100) {
            try expectEffects(&.{}, effects);
        } else if (listing == .empty) {
            try expectEffects(&.{.{ .compose = null }}, effects);
        } else {
            try expectEffects(&.{ .{ .open = .{ .reference = "bbbbbb".* } }, .{ .list_models = .list } }, effects);
        }
        try expectEffects(&.{}, try step(&state, .launch_poll));
    };
}

test "wide launch opens one prospective composer then reveals the overview" {
    var state = try opened(&.{});
    defer testRelease(&state);
    _ = try step(&state, .{ .launch_start = .defaults });
    try expectEffects(&.{}, try step(&state, .{ .launch_size = .{ .size = .{ .width = 140, .height = 40 }, .wide = true } }));
    try std.testing.expect(state.hidesOverview());
    try expectEffects(&.{.{ .compose = null }}, try step(&state, .launch_poll));
    try std.testing.expect(!state.hidesOverview());
    try std.testing.expectEqual(.done, state.launchPhase());
    try std.testing.expectEqual(@as(usize, 0), state.request_count);
    try expectEffects(&.{}, try step(&state, .launch_poll));
}

test "launch core reopens newest active empty Session" {
    var older = session("aaaaaa", .{ .idle = ago(1) }, .{ .first = null });
    var newest = session("bbbbbb", .{ .idle = ago(1) }, .{ .first = null });
    var archived = session("cccccc", .{ .idle = ago(1) }, .{ .first = null, .archive_state = .archived });
    var populated = session("dddddd", .{ .idle = ago(1) }, .{});
    older.created_at = 1;
    newest.created_at = 2;
    archived.created_at = 3;
    populated.created_at = 4;
    var state = try opened(&.{ older, newest, archived, populated });
    defer testRelease(&state);
    _ = try step(&state, .{ .launch_start = .defaults });
    _ = try step(&state, .{ .launch_size = .{ .size = .{ .width = 140, .height = 40 }, .wide = true } });
    const held_opened = state.presentation_revision;
    const opened_effect = try step(&state, .launch_poll);
    try expectEffects(&.{ .{ .open = .{ .reference = "bbbbbb".* } }, .{ .list_models = .list } }, opened_effect);
    try std.testing.expect(state.presentation_revision != held_opened);
    try std.testing.expectEqual(@as(usize, 0), state.request_count);
    try std.testing.expect(!state.hidesOverview());
    try expectEffects(&.{}, try step(&state, .launch_poll));
}

const LaunchStore = enum { none, same, other_provider, other_model, behind_newer_other, archived_and_populated };

fn launchStoreRows(store: LaunchStore, buffer: *[2]Listed) []const Listed {
    switch (store) {
        .none => return buffer[0..0],
        .same => {
            buffer[0] = session("bbbbbb", .{ .idle = ago(1) }, .{ .first = null, .provider = pn(.codex), .model = "gpt-6-luna" });
            return buffer[0..1];
        },
        .other_provider => {
            buffer[0] = session("bbbbbb", .{ .idle = ago(1) }, .{ .first = null, .provider = pn(.openai), .model = "gpt-6-luna" });
            return buffer[0..1];
        },
        .other_model => {
            buffer[0] = session("bbbbbb", .{ .idle = ago(1) }, .{ .first = null, .provider = pn(.codex), .model = "gpt-6-sol" });
            return buffer[0..1];
        },
        .behind_newer_other => {
            buffer[0] = session("aaaaaa", .{ .idle = ago(1) }, .{ .first = null, .provider = pn(.codex), .model = "gpt-6-luna" });
            buffer[0].created_at = 1;
            buffer[1] = session("bbbbbb", .{ .idle = ago(1) }, .{ .first = null, .provider = pn(.openai), .model = "gpt-6-luna" });
            buffer[1].created_at = 2;
            return buffer[0..2];
        },
        .archived_and_populated => {
            buffer[0] = session("cccccc", .{ .idle = ago(1) }, .{ .first = null, .archive_state = .archived, .provider = pn(.codex), .model = "gpt-6-luna" });
            buffer[0].created_at = 3;
            buffer[1] = session("dddddd", .{ .idle = ago(1) }, .{ .provider = pn(.codex), .model = "gpt-6-luna" });
            buffer[1].created_at = 4;
            return buffer[0..2];
        },
    }
}

const LaunchKind = enum { defaults, named };

fn launchReopen(store: LaunchStore, intent: LaunchKind) ?Reference {
    if (intent == .named) return null;
    return switch (store) {
        .none, .archived_and_populated => null,
        .same, .other_provider, .other_model, .behind_newer_other => "bbbbbb".*,
    };
}

test "bare launch reopens the newest empty Session and named launch composes with the binding at poll time" {
    const luna = Default.of("codex", "gpt-6-luna").?;
    const sol = Default.of("codex", "gpt-6-sol").?;
    const at_starts = [_]?Default{ null, sol };
    const at_polls = [_]?Default{ null, luna, sol };
    for (std.enums.values(LaunchKind)) |intent| for (at_starts) |at_start| for (at_polls) |at_poll| for (std.enums.values(LaunchStore)) |store| {
        var buffer: [2]Listed = undefined;
        var state = try opened(launchStoreRows(store, &buffer));
        defer testRelease(&state);
        if (at_start) |start| _ = try step(&state, .{ .defaults_saved = start });
        _ = try step(&state, .{ .launch_start = switch (intent) {
            .defaults => .defaults,
            .named => .named,
        } });
        _ = try step(&state, .{ .launch_size = .{ .size = .{ .width = 140, .height = 40 }, .wide = true } });
        if (intent == .named and at_start == null) {
            try expectEffects(&.{}, try step(&state, .launch_poll));
            try std.testing.expectEqual(.waiting, state.launchPhase());
            try std.testing.expect(state.hidesOverview());
            _ = try step(&state, .{ .defaults_saved = null });
            try expectEffects(&.{}, try step(&state, .launch_poll));
            try std.testing.expectEqual(.waiting, state.launchPhase());
            try std.testing.expect(state.hidesOverview());
        }
        if (at_poll) |saved| _ = try step(&state, .{ .defaults_saved = saved });
        if (intent == .named and state.default == null) {
            try expectEffects(&.{}, try step(&state, .launch_poll));
            try std.testing.expectEqual(.waiting, state.launchPhase());
            try std.testing.expect(state.hidesOverview());
            continue;
        }
        const binding = state.default;
        const effects = try step(&state, .launch_poll);
        if (launchReopen(store, intent)) |reference| {
            try expectEffects(&.{ .{ .open = .{ .reference = reference } }, .{ .list_models = .list } }, effects);
            try std.testing.expectEqual(@as(usize, 0), state.request_count);
        } else {
            try expectEffects(&.{.{ .compose = binding }}, effects);
            try std.testing.expect(!state.hidesOverview());
        }
        try expectEffects(&.{}, try step(&state, .launch_poll));
    };
}

const StartupSpec = struct {
    const Launch = enum { sizing, waiting, done };
    const Held = enum { done, held, released };

    launch: Launch,
    held: Held,
    fell_back: bool,

    const Fact = union(enum) {
        start: struct { bare: bool, free: bool },
        sized: struct { measured: bool, wide: bool },
        polled: enum { reopen, compose },
        presentation_start,
        tick: struct { now_ms: u64, list_visible: ?bool, host_unavailable: bool },
        presented,
        host_lost,
        listed: struct { listed: bool, stale: bool },
        attended,
        engaged,
    };

    fn apply(self: *StartupSpec, event: Fact) bool {
        var release = false;
        var rebuilt = false;
        switch (event) {
            .start => |start| if (start.bare and start.free) {
                self.launch = .sizing;
            },
            .sized => |frame| if (self.launch == .sizing and frame.measured) {
                self.launch = if (frame.wide) .waiting else .done;
            },
            .polled => if (self.launch == .waiting) {
                self.launch = .done;
                rebuilt = true;
            },
            .presentation_start => self.held = .held,
            .presented => if (self.held == .released) {
                self.held = .done;
            },
            .tick => |frame| if (self.held == .held and (frame.now_ms >= 1150 or frame.host_unavailable or frame.list_visible == false)) {
                self.fell_back = true;
                release = true;
            },
            .host_lost => {
                self.launch = .done;
                release = true;
            },
            .listed => |walk| {
                if (!walk.listed and walk.stale and (self.launch == .sizing or self.launch == .waiting)) self.launch = .done;
                release = walk.listed or walk.stale;
            },
            .attended => if (self.fell_back and self.launch == .waiting) {
                self.launch = .done;
            },
            .engaged => self.launch = .done,
        }
        if (release and self.held == .held) {
            self.held = .released;
            rebuilt = true;
        }
        return rebuilt;
    }

    fn hides(self: StartupSpec) bool {
        return !self.fell_back and self.launch == .waiting;
    }
};

const StartupStimulus = enum {
    start_defaults,
    start_named,
    start_busy,
    start_explicit,
    start_restoring,
    size_unmeasured_wide,
    size_unmeasured_narrow,
    size_narrow,
    size_wide,
    poll,
    list_empty_then_poll,
    list_session_then_poll,
    presentation_start,
    tick_early,
    tick_deadline,
    tick_list_hidden,
    tick_host_unavailable,
    tick_quiet,
    presented,
    host_lost,
    list_failed,
    list_partial,
    list_wrong_instance,
    list_answered,
    input_ignored,
    input_key,
    open,
    leave,
};

const StartupStart = struct { launch: StartupSpec.Launch, named: bool, held: StartupSpec.Held, fell_back: bool };

fn startupReached(start: StartupStart) !?State {
    if (start.fell_back and start.held == .held) return null;
    var state = try testState();
    errdefer testRelease(&state);
    if (start.held != .done or start.fell_back) _ = try step(&state, .{ .presentation_start = 1000 });
    if (start.launch != .done) _ = try step(&state, .{ .launch_start = if (start.named) .named else .defaults });
    if (start.launch == .waiting) _ = try step(&state, .{ .launch_size = .{ .size = .{ .width = 140, .height = 40 }, .wide = true } });
    if (start.fell_back) _ = try step(&state, .{ .presentation_tick = .{ .now_ms = 1150, .list_visible = true, .host_unavailable = false } });
    _ = try step(&state, .{ .tick = test_now_s * 1000 });
    if (start.held == .released and !start.fell_back) {
        _ = try respond(&state, .full, testToken(1), &.{});
    }
    if (start.held == .done and start.fell_back) _ = try step(&state, .presentation_presented);
    return state;
}

fn startupObserved(state: *const State, start: StartupStart) !void {
    try std.testing.expectEqualStrings(@tagName(start.launch), @tagName(state.launchPhase()));
    try std.testing.expectEqual(!start.fell_back and (start.launch == .waiting), state.hidesOverview());
    try std.testing.expectEqualStrings(@tagName(start.held), @tagName(state.initialPresentation(true)));
}

fn startupAsksAgain(state: *State, start: StartupStart) !void {
    if (start.held != .released or start.fell_back) return;
    try std.testing.expect(hasEffect(try step(state, .{ .tick = test_now_s * 1000 + 3_600_000 }), .list));
}

fn startupDrive(state: *State, spec: *StartupSpec, start: StartupStart, stimulus: StartupStimulus) !void {
    const before = state.presentation_revision;
    var only: ?StartupSpec.Fact = null;
    var several: [2]?StartupSpec.Fact = .{ null, null };
    const wrong: Token = .{ .instance = @splat(0xff), .generation = 1 };
    const empty_session = [_]Listed{session("aaaaaa", .{ .idle = ago(1) }, .{ .first = null })};
    switch (stimulus) {
        .start_defaults, .start_named, .start_busy, .start_explicit, .start_restoring => {
            if (stimulus == .start_busy) _ = try step(state, .{ .conversation = "bbbbbb".* });
            _ = try step(state, .{ .launch_start = switch (stimulus) {
                .start_named => .named,
                .start_explicit => .explicit_session,
                .start_restoring => .restoring,
                else => .defaults,
            } });
            _ = spec.apply(.{ .start = .{ .bare = stimulus == .start_defaults or stimulus == .start_named or stimulus == .start_busy, .free = stimulus != .start_busy } });
            return startupSettled(state, spec.*);
        },
        .size_unmeasured_wide, .size_unmeasured_narrow, .size_narrow, .size_wide => {
            const width: u16 = if (stimulus == .size_narrow) 46 else if (stimulus == .size_wide) 140 else 0;
            const wide = stimulus == .size_wide or stimulus == .size_unmeasured_wide;
            _ = try step(state, .{ .launch_size = .{ .size = .{ .width = width, .height = 40 }, .wide = wide } });
            only = .{ .sized = .{ .measured = width != 0, .wide = wide } };
        },
        .poll, .list_empty_then_poll, .list_session_then_poll => {
            if (stimulus != .poll) {
                try startupAsksAgain(state, start);
                _ = try step(state, .{ .list = .{ .page = .{ .rows = if (stimulus == .list_empty_then_poll) &.{} else &empty_session, .answer = .{ .delta = .full, .since = testToken(1) } } } });
                several[0] = .{ .listed = .{ .listed = state.listedOnce(), .stale = state.walk.stale } };
            }
            const trusted = state.listedOnce() and !state.walk.stale;
            if (several[0]) |event| _ = spec.apply(event);
            const waiting = spec.launch == .waiting;
            const mark = state.presentation_revision;
            const effects = try step(state, .launch_poll);
            var chose: ?@FieldType(StartupSpec.Fact, "polled") = null;
            for (effects.slice()) |effect| switch (effect) {
                .open => chose = .reopen,
                .compose => chose = .compose,
                else => {},
            };
            if (chose) |choice| {
                try std.testing.expect(waiting and trusted);
                try std.testing.expect(spec.apply(.{ .polled = choice }));
                try std.testing.expect(state.presentation_revision != mark);
            } else try std.testing.expectEqual(mark, state.presentation_revision);
            return startupSettled(state, spec.*);
        },
        .presentation_start => {
            _ = try step(state, .{ .presentation_start = 1000 });
            only = .presentation_start;
        },
        .tick_early, .tick_deadline, .tick_list_hidden, .tick_host_unavailable, .tick_quiet => {
            const frame: @FieldType(StartupSpec.Fact, "tick") = switch (stimulus) {
                .tick_early => .{ .now_ms = 1149, .list_visible = null, .host_unavailable = false },
                .tick_deadline => .{ .now_ms = 1150, .list_visible = null, .host_unavailable = false },
                .tick_list_hidden => .{ .now_ms = 1000, .list_visible = false, .host_unavailable = false },
                .tick_host_unavailable => .{ .now_ms = 1000, .list_visible = true, .host_unavailable = true },
                else => .{ .now_ms = 1000, .list_visible = true, .host_unavailable = false },
            };
            _ = try step(state, .{ .presentation_tick = .{ .now_ms = frame.now_ms, .list_visible = frame.list_visible, .host_unavailable = frame.host_unavailable } });
            only = .{ .tick = frame };
        },
        .presented => {
            _ = try step(state, .presentation_presented);
            only = .presented;
        },
        .host_lost => {
            _ = try step(state, .{ .host = null });
            several[0] = .host_lost;
        },
        .list_failed, .list_partial, .list_wrong_instance, .list_answered => {
            try startupAsksAgain(state, start);
            _ = try step(state, .{ .list = switch (stimulus) {
                .list_failed => .failed,
                .list_partial => .{ .page = .{ .rows = &.{}, .answer = null } },
                .list_wrong_instance => .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .full, .since = wrong } } },
                else => .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .full, .since = testToken(1) } } },
            } });
            several[0] = .{ .listed = .{ .listed = state.listedOnce(), .stale = state.walk.stale } };
        },
        .input_ignored, .open, .leave => {
            _ = try step(state, switch (stimulus) {
                .input_ignored => .{ .input = .{ .key = .ignored } },
                .open => .{ .open = "aaaaaa".* },
                else => .leave,
            });
            several[0] = .attended;
        },
        .input_key => {
            _ = try press(state, .select_next);
            several = .{ .attended, .engaged };
        },
    }
    if (only) |event| {
        const rebuilt = spec.apply(event);
        if (event != .host_lost) try std.testing.expectEqual(rebuilt, state.presentation_revision != before);
    }
    for (several) |maybe| if (maybe) |event| {
        _ = spec.apply(event);
    };
    try startupSettled(state, spec.*);
}

fn startupSettled(state: *const State, spec: StartupSpec) !void {
    try std.testing.expectEqualStrings(@tagName(spec.launch), @tagName(state.launchPhase()));
    try std.testing.expectEqual(spec.hides(), state.hidesOverview());
    try std.testing.expectEqualStrings(@tagName(spec.held), @tagName(state.initialPresentation(true)));
    const narrow: StartupSpec.Held = if (spec.held == .held) .done else spec.held;
    try std.testing.expectEqualStrings(@tagName(narrow), @tagName(state.initialPresentation(false)));
}

test "A launch hides the overview and a held first frame releases exactly as the startup rules promise" {
    var reached: usize = 0;
    for (std.enums.values(StartupSpec.Launch)) |launch| for ([_]bool{ false, true }) |named| for (std.enums.values(StartupSpec.Held)) |held| for ([_]bool{ false, true }) |fell_back| {
        const start: StartupStart = .{ .launch = launch, .named = named, .held = held, .fell_back = fell_back };
        for (std.enums.values(StartupStimulus)) |stimulus| {
            var state = (try startupReached(start)) orelse break;
            defer testRelease(&state);
            var spec: StartupSpec = .{ .launch = launch, .held = held, .fell_back = fell_back };
            errdefer std.debug.print("from {any} stimulus {s}\n", .{ start, @tagName(stimulus) });
            try startupObserved(&state, start);
            try startupDrive(&state, &spec, start, stimulus);
            reached += 1;
        }
    };
    try std.testing.expect(reached >= 12 * std.enums.values(StartupStimulus).len);
}

fn creatorWidthCase() !void {
    const name = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    for ([_]struct { seconds: u64, text: []const u8 }{
        .{ .seconds = 60, .text = "1m" },
        .{ .seconds = 18 * 3600, .text = "18h" },
        .{ .seconds = 24 * 3600, .text = "1d" },
    }) |age| for ([_]bool{ false, true }) |use_unicode| for ([_]u16{ 5, 8, 9, 30, 32, 36, 40, 46, 140 }) |width| {
        var state = try opened(&.{
            session("a1b2c3", .{ .working = ago(age.seconds) }, .{ .label = "Ancestor" }),
            session("b4n8wd", .{ .finished = ago(age.seconds) }, .{ .label = name, .creator = "a1b2c3".*, .descendant_count = 2, .descendant_needs_you_count = 1 }),
            session("c3d4e5", .{ .approval = ago(1) }, .{ .label = "Question", .creator = "b4n8wd".* }),
            session("d4e5f6", .{ .working = ago(2) }, .{ .label = "Other", .creator = "b4n8wd".* }),
        });
        defer testRelease(&state);
        state.cursor.selected = .{ .session = "b4n8wd".* };
        _ = try press(&state, .collapse_tree);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const row = (try Lines.at(arena.allocator(), &state, 1, width, .{ .unicode = use_unicode }, 0)).?;
        try std.testing.expectEqualStrings("b4n8wd", &row.target.?.open);
        const text = try segmentText(arena.allocator(), row.segments);
        const expected_badges = switch (width) {
            5 => if (use_unicode) "▸" else ">",
            8, 9 => if (use_unicode) "▸ 2" else "> 2",
            else => if (use_unicode) "▸ 2 · 1 ?" else "> 2 - 1 ?",
        };
        const at = std.mem.indexOf(u8, text, if (use_unicode) "▸" else ">") orelse return error.TestExpectedDisclosure;
        if (width > 5) try std.testing.expect(at > 0 and text[at - 1] == ' ');
        try std.testing.expect(std.mem.startsWith(u8, text[at..], expected_badges));
        if (width <= 9) try std.testing.expect(std.mem.indexOfScalar(u8, text, '?') == null);
        try std.testing.expectEqual(width >= 46, std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " "), age.text));
        const minimum_title: usize = switch (width) {
            5, 8 => 1,
            9 => 2,
            30 => 17,
            32 => 19,
            else => 23,
        };
        const ascii_mark_cost: usize = if (use_unicode) 0 else 2;
        try std.testing.expect(std.mem.indexOf(u8, text, name[0..minimum_title -| ascii_mark_cost]) != null);
    };
}

fn creatorActivityWidthCase() !void {
    const root = session("a1b2c3", .{ .finished = ago(8) }, .{ .label = "Root" });
    const first = session("b4n8wd", .{ .finished = ago(7) }, .{ .label = "First", .creator = root.reference });
    const second = session("c3d4e5", .{ .finished = ago(6) }, .{ .label = "Second", .creator = first.reference });
    const changes = [_]struct { work: WorkState, age: []const u8, ascii_age: ?[]const u8 = null }{
        .{ .work = .{ .pending = ago(5) }, .age = "now" },
        .{ .work = .{ .working = ago(4) }, .age = "", .ascii_age = "working" },
        .{ .work = .{ .finished = ago(60) }, .age = "1m" },
        .{ .work = .{ .finished = ago(999 * 86400) }, .age = "999d" },
        .{ .work = .{ .stopping = ago(1) }, .age = "stopping" },
    };
    const widths = [_]struct { width: u16, direct_col: u16, deep_col: u16 }{
        .{ .width = 20, .direct_col = 3, .deep_col = 3 },
        .{ .width = 29, .direct_col = 3, .deep_col = 3 },
        .{ .width = 30, .direct_col = 5, .deep_col = 5 },
        .{ .width = 32, .direct_col = 5, .deep_col = 7 },
        .{ .width = 36, .direct_col = 5, .deep_col = 9 },
        .{ .width = 140, .direct_col = 5, .deep_col = 9 },
    };
    const Placement = enum { alone, direct, deep };
    for ([_]bool{ false, true }) |use_unicode| for (std.enums.values(Placement)) |placement| for ([_][]const u8{
        "Leaf café",
        "Leaf ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
    }) |name| {
        const options: TestSession = .{ .label = name, .creator = switch (placement) {
            .alone => null,
            .direct => root.reference,
            .deep => second.reference,
        } };
        const leaf = session("d4e5f6", changes[0].work, options);
        const rows = [_]Listed{ leaf, root, first, second };
        const leaf_at: usize = switch (placement) {
            .alone => 0,
            .direct => 1,
            .deep => 3,
        };
        var state = try opened(rows[0 .. leaf_at + 1]);
        defer testRelease(&state);
        for (changes, 0..) |change, generation| {
            if (generation != 0) _ = try refresh(&state, .changed, testToken(1 + generation), &.{session("d4e5f6", change.work, options)});
            for (widths) |size| {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const row = (try Lines.at(arena.allocator(), &state, leaf_at, size.width, .{ .unicode = use_unicode }, 0)).?;
                try std.testing.expectEqualStrings("d4e5f6", &row.target.?.open);
                const text = try segmentText(arena.allocator(), row.segments);
                const name_start = std.mem.indexOf(u8, text, "Leaf").?;
                const expected_col: u16 = switch (placement) {
                    .alone => 3,
                    .direct => size.direct_col,
                    .deep => size.deep_col,
                };
                const prefix = text[0..name_start];
                try std.testing.expectEqual(expected_col, gwidth.gwidth(prefix, .unicode));
                const mark_end = std.mem.trimEnd(u8, prefix, " ");
                try std.testing.expectEqual(@as(usize, if (mark_end.len == 0) 0 else expected_col - 1), gwidth.gwidth(mark_end, .unicode));
                try std.testing.expectEqual(@as(usize, if (mark_end.len == 0) 0 else 1), gwidth.gwidth(std.mem.trim(u8, prefix, " "), .unicode));
                const trimmed_row = std.mem.trimEnd(u8, text, " ");
                const age_text = if (use_unicode) change.age else change.ascii_age orelse change.age;
                if (age_text.len == 0) {
                    try std.testing.expect(row.spins);
                    try std.testing.expect(!std.mem.endsWith(u8, trimmed_row, " working"));
                } else {
                    const room = size.width - expected_col - 1;
                    const title_cells = @min(room, 24, gwidth.gwidth(name, .unicode));
                    const show_age = room >= title_cells + age_text.len + 1;
                    try std.testing.expectEqual(show_age, std.mem.endsWith(u8, trimmed_row, age_text));
                    const shown_title = if (show_age) std.mem.trimEnd(u8, trimmed_row[name_start .. trimmed_row.len - age_text.len], " ") else trimmed_row[name_start..];
                    try std.testing.expect(gwidth.gwidth(shown_title, .unicode) >= title_cells);
                }
                if (size.width >= 29 and std.mem.eql(u8, name, "Leaf café")) {
                    const shown = if (use_unicode) name else "Leaf caf?";
                    try std.testing.expect(std.mem.startsWith(u8, text[name_start..], shown));
                }
            }
        }
    };
}

fn creatorSidebarCase() !void {
    const name = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const cases = [_]struct { width: u16, count: u64, attention: u64, last_letter: u8 }{
        .{ .width = 34, .count = 1, .attention = 0, .last_letter = 'Z' },
        .{ .width = 34, .count = 15, .attention = 0, .last_letter = 'Y' },
        .{ .width = 35, .count = 2, .attention = 1, .last_letter = 'V' },
        .{ .width = 36, .count = 2, .attention = 1, .last_letter = 'W' },
        .{ .width = 37, .count = 2, .attention = 1, .last_letter = 'W' },
        .{ .width = 38, .count = 2, .attention = 1, .last_letter = 'X' },
    };
    for ([_]bool{ false, true }) |use_unicode| for (cases) |case| {
        var state = try opened(&.{session("a1b2c3", .{ .finished = ago(999 * 86400) }, .{ .label = name, .descendant_count = case.count, .descendant_needs_you_count = case.attention })});
        defer testRelease(&state);
        state.cursor.selected = .{ .session = "a1b2c3".* };
        _ = try press(&state, .collapse_tree);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const line = (try Lines.at(arena.allocator(), &state, 0, case.width, .{ .unicode = use_unicode }, 0)).?;
        const text = try segmentText(arena.allocator(), line.segments);
        const truncation = try std.fmt.allocPrint(arena.allocator(), "{c}{s} {s} {d}{s}", .{
            if (use_unicode) case.last_letter else case.last_letter - 2,
            if (use_unicode) "…" else "...",
            if (use_unicode) "▸" else ">",
            case.count,
            if (case.attention == 0) "" else if (use_unicode) " · 1 ?" else " - 1 ?",
        });
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " "), truncation));
    };
}

fn creatorPresentationCase() !void {
    const a = session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A", .descendant_count = 1 });
    var b = session("b4n8wd", .{ .working = ago(30) }, .{ .label = "B" });
    var state = try opened(&.{ a, b });
    defer testRelease(&state);
    const unchanged = state.presentation_revision;
    _ = try refresh(&state, .full, testToken(2), &.{ a, b });
    try std.testing.expectEqual(unchanged, state.presentation_revision);
    b.creator = a.reference;
    _ = try refresh(&state, .changed, testToken(3), &.{b});
    try std.testing.expect(state.presentation_revision != unchanged);
    const nesting = state.presentation_revision;
    state.cursor.selected = .{ .session = a.reference };
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .collapse_tree }, .at_ms = state.now_ms } });
    try std.testing.expect(state.presentation_revision != nesting);
    const collapsed = state.presentation_revision;
    _ = try refresh(&state, .full, testToken(4), &.{ a, b });
    try std.testing.expectEqual(collapsed, state.presentation_revision);
    const start = state.now_ms;
    const deadline = nextRedrawAt(&state, .{ .first = 0, .end = 1, .header = true }, .{ .depth = .none }, 1000).?;
    try std.testing.expectEqual(@as(u64, 1000) + state.key_until_ms - start, deadline);
    _ = try step(&state, .{ .tick = start + 3000 });
    try std.testing.expectEqual(collapsed, state.presentation_revision);
}

fn creatorFlashDeadlineCase() !void {
    const a = session("a1b2c3", .{ .working = ago(20) }, .{ .label = "A" });
    var b = session("b4n8wd", .{ .working = ago(30) }, .{ .label = "B" });
    var state = try opened(&.{ a, b });
    defer testRelease(&state);
    const initial = state.presentation_revision;
    _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = true } });
    try std.testing.expectEqual(initial, state.presentation_revision);
    b.state_change_at = test_now_s - 1;
    b.subtree_state_change_at = test_now_s - 1;
    _ = try refresh(&state, .changed, testToken(2), &.{b});
    try expectOrder(&state, &.{ "A", "B" });
    const held = state.presentation_revision;
    _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = false } });
    try expectOrder(&state, &.{ "B", "A" });
    try std.testing.expect(state.presentation_revision != held);
    const released = state.presentation_revision;
    const deadline = nextRedrawAt(&state, .{ .first = 0, .end = 2 }, .{ .depth = .none }, 1000).?;
    try std.testing.expectEqual(@as(u64, 1700), deadline);
    _ = try step(&state, .{ .tick = state.now_ms + 700 });
    try std.testing.expect(state.presentation_revision != released);
    try std.testing.expectEqual(@as(u64, 0), state.find(a.reference).?.flash_until_ms);
}

const LinesDomainBase = struct {
    const Shape = enum { empty, unpinned, pinned, both };
    const Fixture = struct { listed: Listed };
    const Expected = struct { fixture: ?usize = null, gap: bool = false };
    const absent: Reference = "zzzzzz".*;

    fn fixtures() [12]Fixture {
        return .{
            .{ .listed = session("f00000", .{ .approval = ago(1) }, .{ .label = "Approval", .yours = true }) },
            .{ .listed = session("f00001", .{ .working = ago(2) }, .{ .label = "My work", .yours = true }) },
            .{ .listed = session("f00002", .{ .tool = .{ .since = test_now_s - 3, .call = 0, .description = bounded(session_work.max_description_bytes, "Build"), .running = 1, .approvals = 0 } }, .{ .label = "My Bash", .yours = true }) },
            .{ .listed = session("f00003", .{ .working = ago(4) }, .{ .label = "Other work" }) },
            .{ .listed = session("f00004", .{ .tool = .{ .since = test_now_s - 5, .call = 0, .description = bounded(session_work.max_description_bytes, "Build"), .running = 1, .approvals = 0 } }, .{ .label = "Other Bash" }) },
            .{ .listed = session("f00005", .{ .retrying = .{ .since = test_now_s - 6, .due_at_ms = (test_now_s + 60) * 1000, .cause = bounded(session_work.max_code_bytes, "provider_temporary_error"), .attempt = 2 } }, .{ .label = "Retry", .yours = true }) },
            .{ .listed = session("f00006", .{ .stopping = ago(7) }, .{ .label = "Stopping", .yours = true }) },
            .{ .listed = session("f00007", .{ .idle = ago(8) }, .{ .label = "Idle", .yours = true }) },
            .{ .listed = session("f00008", .{ .finished = ago(9) }, .{ .label = "Finished", .yours = true }) },
            .{ .listed = session("f00009", .{ .failed = .{ .since = test_now_s - 10, .code = bounded(session_work.max_code_bytes, "provider_output_invalid"), .resets_at = null } }, .{ .label = "Failed", .yours = true }) },
            .{ .listed = session("f00010", .{ .stopped = .{ .since = test_now_s - 11, .cause = .stop } }, .{ .label = "Stopped", .yours = true }) },
            .{ .listed = session("f00011", .{ .pending = ago(12) }, .{ .label = "Pending", .yours = true }) },
        };
    }

    const WireText = struct {
        text: []const u8,

        fn slice(self: *const WireText) []const u8 {
            return self.text;
        }
    };
    const WireRow = struct {
        reference: WireText,
        archive_seq: u64,
        stopped_at: u64,
        label: ?WireText,
        first: ?struct { position: u64, admission: u64, sender: ?struct { session: WireText }, content: content_value.Available },
        first_prefix: ?WireText,
        unreadable: bool = false,
    };

    fn throughWindow(listed: Listed, seq: u64) Listed {
        const wire: WireRow = .{
            .reference = .{ .text = &listed.reference },
            .archive_seq = seq,
            .stopped_at = test_now_s - seq,
            .label = if (listed.label) |label| WireText{ .text = label } else null,
            .first = .{ .position = 0, .admission = seq, .sender = null, .content = .unavailable },
            .first_prefix = .{ .text = "archived line" },
        };
        return Listed.archived(wire);
    }

    fn selectionRef(selected: Selection) ?Reference {
        return switch (selected) {
            .session => |ref| ref,
            .none, .new_session, .sessions, .archived, .settings => null,
        };
    }

    fn same(a: ?Reference, b: Reference) bool {
        return if (a) |ref| std.mem.eql(u8, &ref, &b) else false;
    }

    fn lineOf(expected: []const Expected, fixture: []const Fixture, ref: ?Reference) ?usize {
        for (expected, 0..) |line, at| {
            if (line.fixture) |index| if (same(ref, fixture[index].listed.reference)) return at;
        }
        return null;
    }

    fn remaining(expected: []const Expected, start: usize) usize {
        var count: usize = 0;
        for (expected[@min(start, expected.len)..]) |line| count += @intFromBool(line.fixture != null);
        return count;
    }

    fn checkMove(state: *State, expected: []const Expected, fixture: []const Fixture, selected: Selection) !void {
        const at = lineOf(expected, fixture, selectionRef(selected)) orelse return;
        move(state, .next);
        var next: ?usize = null;
        for (expected[at + 1 ..], at + 1..) |line, index| {
            if (line.fixture != null) {
                next = index;
                break;
            }
        }
        try std.testing.expectEqual(next, Lines.highlighted(state, true));
        if (next) |index| {
            try std.testing.expect(same(selectionRef(state.cursor.selected), fixture[expected[index].fixture.?].listed.reference));
        } else try std.testing.expect(state.cursor.selected == .settings);
        move(state, .previous);
        try std.testing.expect(std.meta.eql(selected, state.cursor.selected));
        try std.testing.expectEqual(@as(?usize, at), Lines.highlighted(state, true));
    }
    fn checkBoundaries() !void {
        for (0..9) |total| for (0..total + 1) |pins| {
            var rows: [8]Listed = undefined;
            for (rows[0..total], 0..) |*row, index| {
                var ref = "aaaaaa".*;
                ref[5] += @intCast(index);
                row.* = session(&ref, .{ .finished = ago(index + 1) }, .{});
                row.pin_order = if (index < pins) 8 - index else null;
            }
            var state = try opened(rows[0..total]);
            defer testRelease(&state);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const gap = pins > 0 and pins < total;
            const count = @max(1, total + @intFromBool(gap));
            try std.testing.expectEqual(count, Lines.count(&state));
            var before: usize = 0;
            for (0..count) |line| {
                const built = (try Lines.at(arena.allocator(), &state, line, 80, .{}, 0)).?;
                try std.testing.expectEqual(total - before, Lines.sessionsFrom(&state, line));
                if (total == 0 or (gap and line == pins)) {
                    try std.testing.expect(built.target == null);
                    try std.testing.expect(built.alternate == null);
                    try std.testing.expectEqual(total == 0, built.heading);
                } else {
                    const ref = rows[before].reference;
                    try std.testing.expectEqual(ref, built.target.?.open);
                    try std.testing.expectEqual(ref, built.alternate.?.pin.reference);
                    try std.testing.expectEqual(before >= pins, built.alternate.?.pin.pinned);
                    state.cursor.selected = .{ .session = ref };
                    try std.testing.expectEqual(@as(?usize, line), Lines.highlighted(&state, true));
                    try std.testing.expectEqual(@as(?usize, line), Lines.named(&state));
                    before += 1;
                }
            }
            try std.testing.expectEqual(total, before);
            try std.testing.expect((try Lines.at(arena.allocator(), &state, count, 80, .{}, 0)) == null);
            try std.testing.expectEqual(@as(usize, 0), Lines.sessionsFrom(&state, count));
            state.cursor.selected = .sessions;
            for (rows[0..total]) |row| {
                move(&state, .next);
                try std.testing.expectEqual(row.reference, state.cursor.selected.session);
            }
            move(&state, .next);
            try std.testing.expect(state.cursor.selected == .settings);
        };
    }
};

test "OVM-3 overview lines preserve navigation targets and presentation across list states" {
    var bytes_and_styles: u64 = 0;
    const D = LinesDomainBase;
    const caps_domain = [_]Caps{ .{}, .{ .depth = .none }, .{ .unicode = false } };
    for (std.enums.values(D.Shape)) |shape| for (std.enums.values(ArchiveFilter)) |filter| for (std.enums.values(ArchiveState)) |archive| {
        var fixture = D.fixtures();
        const total: usize = if (shape == .empty) 0 else fixture.len;
        const pins: usize = if (archive == .archived) 0 else switch (shape) {
            .empty, .unpinned => 0,
            .pinned => total,
            .both => total / 2,
        };
        for (fixture[0..total], 0..) |*entry, index| {
            entry.listed.archive_state = archive;
            entry.listed.pin_order = if (index < pins) @intCast(100 - index) else null;
            if (archive == .archived) {
                entry.listed = D.throughWindow(entry.listed, total - index);
            }
        }
        if (pins > 1) {
            fixture[1].listed.first = null;
            fixture[1].listed.from_person_at = null;
        }
        const included = switch (filter) {
            .active => archive != .archived,
            .archived => archive == .archived,
            .all => true,
        };
        const visible_count: usize = if (included) total else 0;
        const gap = visible_count != 0 and pins != 0 and pins < total;
        var expected_buffer: [13]D.Expected = undefined;
        var count: usize = 0;
        for (0..visible_count) |index| {
            if (gap and index == pins) {
                expected_buffer[count] = .{ .gap = true };
                count += 1;
            }
            expected_buffer[count] = .{ .fixture = index };
            count += 1;
        }
        if (count == 0) {
            expected_buffer[0] = .{};
            count = 1;
        }
        const expected = expected_buffer[0..count];
        var input: [12]Listed = undefined;
        for (0..total) |index| input[index] = fixture[total - 1 - index].listed;
        var state = try testState();
        defer testRelease(&state);
        state.size = .{ .width = 80, .height = 24 };
        _ = try step(&state, .{ .tick = test_now_s * 1000 });
        _ = try respond(&state, .full, testToken(1), input[0..total]);
        if (archive == .archived or filter == .archived) {
            var host: [12]Listed = undefined;
            const archived_count = if (archive == .archived) total else 0;
            for (0..archived_count) |index| host[index] = fixture[index].listed;
            var window: Effects = .{};
            try changeArchiveView(&state, .archived, &window);
            try serveWindowWith(12, &state, host[0..archived_count], window);
        }
        if (filter != .archived) {
            state.archive = filter;
            try arrange(&state);
        }
        try std.testing.expectEqual(visible_count, state.order.items.len);

        var selections: [17]Selection = undefined;
        selections[0..5].* = .{ .new_session, .sessions, .archived, .settings, .{ .session = D.absent } };
        for (fixture, 5..) |entry, index| selections[index] = .{ .session = entry.listed.reference };
        for (selections) |selected| {
            const selected_ref = D.selectionRef(selected);
            const same_ref = selected_ref orelse fixture[0].listed.reference;
            const other_ref = if (D.same(same_ref, fixture[0].listed.reference)) fixture[1].listed.reference else fixture[0].listed.reference;
            for ([_]?Reference{ null, same_ref, other_ref, D.absent }) |conversing| for ([_]bool{ false, true }) |focused| for (caps_domain) |caps| for ([_]bool{ false, true }) |stale| {
                try testWalkTo(&state, stale);
                state.cursor.selected = selected;
                state.conversing = conversing;
                const named_ref = conversing orelse selected_ref;
                const expected_selected = D.lineOf(expected, &fixture, named_ref);
                const expected_highlight = D.lineOf(expected, &fixture, if (focused) selected_ref else named_ref);
                try std.testing.expectEqual(@max(1, visible_count + @intFromBool(gap)), Lines.count(&state));
                try std.testing.expectEqual(expected_selected, Lines.named(&state));
                const highlight = Lines.highlighted(&state, focused);
                try std.testing.expectEqual(expected_highlight, highlight);
                var highlights: usize = 0;
                var row_at: usize = 0;
                for (expected, 0..) |line, index| {
                    try std.testing.expectEqual(D.remaining(expected, index), Lines.sessionsFrom(&state, index));
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    const row = (try Lines.at(arena.allocator(), &state, index, 80, caps, 3)) orelse return error.TestExpectedDomainLine;
                    for (row.segments) |segment| {
                        bytes_and_styles = std.hash.Wyhash.hash(bytes_and_styles, segment.text);
                        bytes_and_styles = std.hash.Wyhash.hash(bytes_and_styles, &.{ @backingInt(segment.style.colour), @backingInt(segment.style.background), @intFromBool(segment.style.bold), @intFromBool(segment.style.dim), @intFromBool(segment.style.reverse) });
                        try std.testing.expectEqual(Background.ground, segment.style.background);
                    }
                    if (highlight == index) {
                        highlights += 1;
                        try std.testing.expect(line.fixture != null);
                    }
                    if (line.fixture) |fixture_index| {
                        const entry = fixture[fixture_index];
                        row_at += 1;
                        const target = row.target orelse return error.TestExpectedDomainTarget;
                        try std.testing.expect(target == .open);
                        try std.testing.expectEqual(entry.listed.reference, target.open);
                        const alternate = row.alternate orelse return error.TestExpectedDomainAlternate;
                        try std.testing.expect(alternate == .pin);
                        try std.testing.expectEqual(entry.listed.reference, alternate.pin.reference);
                        try std.testing.expectEqual(entry.listed.pin_order == null, alternate.pin.pinned);
                        try std.testing.expectEqual(Lines.spins(&state, index, caps), row.spins);
                        const name = if (entry.listed.first == null) "New chat" else entry.listed.label.?;
                        try std.testing.expectEqual(if (D.same(conversing, entry.listed.reference)) Colour.strong else Colour.normal, (try styleOf(row.segments, name)).colour);
                        try std.testing.expect(!(try styleOf(row.segments, name)).bold);
                        const text = try segmentText(arena.allocator(), row.segments);
                        const marker = if (caps.unicode) " · archived" else " - archived";
                        try std.testing.expectEqual(@as(usize, @intFromBool(archive == .archived and filter != .archived)), std.mem.count(u8, text, marker));
                        try std.testing.expectEqual(@as(usize, @intFromBool(archive == .archiving)), std.mem.count(u8, text, "[Archiving]"));
                        try std.testing.expect(!row.heading);
                    } else {
                        try std.testing.expect(row.target == null);
                        try std.testing.expect(row.alternate == null);
                        try std.testing.expect(!row.spins);
                        try std.testing.expect(!Lines.spins(&state, index, caps));
                        try std.testing.expectEqual(!line.gap, row.heading);
                        const text = try segmentText(arena.allocator(), row.segments);
                        if (line.gap) {
                            try std.testing.expectEqualStrings("", std.mem.trim(u8, text, " "));
                        } else {
                            try std.testing.expect(std.mem.indexOf(u8, text, switch (filter) {
                                .active => "No chats yet",
                                .archived => "No archived chats",
                                .all => "No chats",
                            }) != null);
                        }
                    }
                }
                try std.testing.expect(highlights <= 1);
                try std.testing.expectEqual(@as(usize, @intFromBool(expected_highlight != null)), highlights);
                try std.testing.expectEqual(visible_count, row_at);
                for ([_]usize{ count, count + 1, count + 20 }) |outside| {
                    var outside_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer outside_arena.deinit();
                    try std.testing.expect((try Lines.at(outside_arena.allocator(), &state, outside, 80, caps, 3)) == null);
                    try std.testing.expectEqual(@as(usize, 0), Lines.sessionsFrom(&state, outside));
                }
                if (focused) try D.checkMove(&state, expected, &fixture, selected);
            };
        }
        state.conversing = null;
        state.cursor.selected = .new_session;
        move(&state, .previous);
        try std.testing.expect(state.cursor.selected == .new_session);
        move(&state, .next);
        try std.testing.expect(std.meta.eql(state.cursor.selected, if (filter == .archived) Selection.archived else Selection.sessions));
        for (fixture[0..visible_count]) |entry| {
            move(&state, .next);
            try std.testing.expect(D.same(D.selectionRef(state.cursor.selected), entry.listed.reference));
            try std.testing.expectEqual(D.lineOf(expected, &fixture, entry.listed.reference), Lines.highlighted(&state, true));
        }
        move(&state, .next);
        try std.testing.expect(state.cursor.selected == .settings);
        move(&state, .next);
        try std.testing.expect(state.cursor.selected == .settings);
        var back = visible_count;
        while (back != 0) {
            back -= 1;
            move(&state, .previous);
            try std.testing.expect(D.same(D.selectionRef(state.cursor.selected), fixture[back].listed.reference));
            try std.testing.expectEqual(D.lineOf(expected, &fixture, fixture[back].listed.reference), Lines.highlighted(&state, true));
        }
        move(&state, .previous);
        try std.testing.expect(std.meta.eql(state.cursor.selected, if (filter == .archived) Selection.archived else Selection.sessions));
        move(&state, .previous);
        try std.testing.expect(state.cursor.selected == .new_session);
    };
    try D.checkBoundaries();
    try std.testing.expectEqual(@as(u64, 0x3c3f419d57399b56), bytes_and_styles);
}

fn projectionArchivedFullWalkCase() !void {
    const ref = "b4n8wd".*;
    var state = try testState();
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = test_now_s * 1000 });
    const active = session(&ref, .{ .working = ago(10) }, .{ .label = "Archive target", .read_version = testToken(10) });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{active}, .answer = null } } });
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    const read = effects.slice()[0].read_archived;
    const archived = session(&ref, .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .{ .label = "Archive target", .archive_state = .archived, .archive_seq = 10 });
    _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(11), .rows = &.{archived}, .first = 10, .last = 10, .more_above = false, .more_below = false } } });
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .full, .since = testToken(10) } } } });
    const row = state.find(ref).?;
    try std.testing.expectEqual(ArchiveState.archived, row.archive_state);
    try std.testing.expectEqual(@as(?u64, 10), row.archive_seq);
    try std.testing.expect(std.meta.eql(testToken(10), row.read_version.?));
    try std.testing.expectEqual(Kind.working, std.meta.activeTag(row.state));
}

fn projectionArchivedFoldCase() !void {
    const ref = "b4n8wd".*;
    var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{ .label = "Archive target", .descendant_count = 2, .descendant_needs_you_count = 1 })});
    defer testRelease(&state);
    try expectEffects(&.{}, try press(&state, .collapse_tree));
    const before = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "▸ 2") != null);
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    const read = effects.slice()[0].read_archived;
    const archived = session(&ref, .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .{ .label = "Archive target", .archive_state = .archived, .archive_seq = 10 });
    _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(2), .rows = &.{archived}, .first = 10, .last = 10, .more_above = false, .more_below = false } } });
    const after = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "Archive target") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "▸") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "1 ?") == null);
    try expectEffects(&.{}, try press(&state, .next_question));
}

test "SUI-3 overview_projection" {
    try projectionArchivedFullWalkCase();
    try projectionArchivedFoldCase();
    try projectionCase4();
    try projectionCase5();
    try projectionCase6();
    try projectionCase7();
    try projectionCase8();
    try projectionCase0();
    try projectionCase1();
    try projectionCase2();
    try projectionCase3();
}

fn stopLaterObservationCase() !void {
    const ref = "k7m2qx".*;
    const cases = [_]struct { work: WorkState, mark: []const u8, action: ?u64 }{
        .{ .work = .{ .approval = ago(0) }, .mark = "●", .action = 42 },
        .{ .work = .{ .stopped = .{ .since = test_now_s, .cause = .stop } }, .mark = "▪", .action = null },
    };
    for (cases) |case| for ([_]u16{ 46, 80 }) |width| {
        var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{ .label = "Later work", .turn = 7 })});
        defer testRelease(&state);
        const origin = try expectCommand(.stop, ref, try press(&state, .stop));
        _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "original-stop-key" } } });
        var later = session(&ref, case.work, .{ .label = "Later work", .turn = 8, .first_action = case.action });
        later.read_version = testToken(2);
        _ = try refresh(&state, .changed, testToken(2), &.{later});
        var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer departure.deinit();
        try writeDeparture(&state, null, &departure.writer);
        try std.testing.expect(std.mem.indexOf(u8, departure.written(), "rui request recover original-stop-key") != null);
        const text = try screenText(&state, width, 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.mark, markOf(text, "Later work"));
    };
}

fn stopObservationFreshnessCase() !void {
    const ref = "k7m2qx".*;
    for ([_]bool{ false, true }) |unconfirmed| {
        var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{ .label = "Later work", .turn = 7, .read_version = testToken(10) })});
        defer testRelease(&state);
        _ = try step(&state, .{ .conversation = ref });
        const origin = try expectCommand(.stop, ref, try press(&state, .stop));
        if (unconfirmed) _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "original-stop-key" } } });
        var foreign = testToken(12);
        foreign.instance = @splat(0xcd);
        _ = try step(&state, .{ .observed = .{
            .reference = ref,
            .read_version = foreign,
            .work = fixtureWork(.{ .state = .{ .approval = ago(0) }, .turn = 8, .first_action = 42 }),
            .opening = false,
        } });
        const foreign_text = try screenText(&state, 80, 24, .{});
        defer std.testing.allocator.free(foreign_text);
        try std.testing.expectEqualStrings("◝", markOf(foreign_text, "Later work"));
        const reads = [_]struct { generation: u64, changed: bool, mark: []const u8 }{
            .{ .generation = 9, .changed = true, .mark = "◝" },
            .{ .generation = 10, .changed = true, .mark = "◝" },
            .{ .generation = 11, .changed = false, .mark = "◝" },
            .{ .generation = 12, .changed = true, .mark = "●" },
            .{ .generation = 10, .changed = false, .mark = "●" },
        };
        for (reads) |read| {
            _ = try step(&state, .{ .observed = .{
                .reference = ref,
                .read_version = testToken(read.generation),
                .work = if (read.changed)
                    fixtureWork(.{ .state = .{ .approval = ago(0) }, .turn = 8, .first_action = 42 })
                else
                    fixtureWork(.{ .state = .{ .working = ago(10) }, .turn = 7 }),
                .opening = false,
            } });
            const text = try screenText(&state, 80, 24, .{});
            defer std.testing.allocator.free(text);
            try std.testing.expectEqualStrings(read.mark, markOf(text, "Later work"));
        }
        try std.testing.expect(!conversation(&state, ref, true).stoppable);
        try expectEffects(&.{}, try press(&state, .stop));
        if (unconfirmed) {
            var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer departure.deinit();
            try writeDeparture(&state, null, &departure.writer);
            try std.testing.expect(std.mem.indexOf(u8, departure.written(), "rui request recover original-stop-key") != null);
        }
    }
}

fn stopHostReplacementCase() !void {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{ .label = "Later work", .turn = 7 })});
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = ref });
    const origin = try expectCommand(.stop, ref, try press(&state, .stop));
    _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "original-stop-key" } } });
    const instance: [16]u8 = @splat(0x11);
    _ = try step(&state, .{ .host = .{ .instance = instance, .started_at = test_now_s + 1, .slots = 2, .slots_in_use = 0 } });
    _ = try step(&state, .{ .observed = .{
        .reference = ref,
        .read_version = .{ .instance = instance, .generation = 1 },
        .work = fixtureWork(.{ .state = .{ .working = ago(10) }, .turn = 7 }),
        .opening = false,
    } });
    _ = try step(&state, .{ .observed = .{
        .reference = ref,
        .read_version = testToken(50),
        .work = fixtureWork(.{ .state = .{ .approval = ago(0) }, .turn = 8, .first_action = 42 }),
        .opening = false,
    } });
    const before = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("◝", markOf(before, "Later work"));
    _ = try step(&state, .{ .observed = .{
        .reference = ref,
        .read_version = .{ .instance = instance, .generation = 2 },
        .work = fixtureWork(.{ .state = .{ .approval = ago(0) }, .turn = 8, .first_action = 42 }),
        .opening = false,
    } });
    const after = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("●", markOf(after, "Later work"));
    try std.testing.expect(!conversation(&state, ref, true).stoppable);
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try writeDeparture(&state, null, &departure.writer);
    try std.testing.expect(std.mem.indexOf(u8, departure.written(), "rui request recover original-stop-key") != null);
}

fn stopUnlistedConversationCase() !void {
    const ref = "k7m2qx".*;
    var state = try opened(&.{});
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = ref });
    _ = try step(&state, .{ .observed = .{
        .reference = ref,
        .read_version = testToken(2),
        .work = fixtureWork(.{ .state = .{ .working = ago(10) }, .turn = 7 }),
        .opening = false,
    } });
    const origin = try expectCommand(.stop, ref, try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .stop = true } } }));
    _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "original-stop-key" } } });
    _ = try step(&state, .{ .observed = .{
        .reference = ref,
        .read_version = testToken(3),
        .work = fixtureWork(.{ .state = .{ .approval = ago(0) }, .turn = 8, .first_action = 42 }),
        .opening = false,
    } });
    const later = session(&ref, .{ .approval = ago(0) }, .{ .label = "Later work", .turn = 8, .first_action = 42 });
    _ = try refresh(&state, .changed, testToken(4), &.{later});
    const text = try screenText(&state, 80, 24, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("●", markOf(text, "Later work"));
    try std.testing.expect(!conversation(&state, ref, true).stoppable);
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try writeDeparture(&state, null, &departure.writer);
    try std.testing.expect(std.mem.indexOf(u8, departure.written(), "rui request recover original-stop-key") != null);
}

fn stopRestoredRowCase() !void {
    const ref = "k7m2qx".*;
    for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |changed| {
        const original = session(&ref, .{ .working = ago(10) }, .{ .label = "Later work", .turn = 7 });
        var state = try opened(&.{original});
        defer testRelease(&state);
        const origin = try expectCommand(.stop, ref, try press(&state, .stop));
        _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .unconfirmed = "original-stop-key" } } });
        if (open) _ = try step(&state, .{ .conversation = ref });
        var archived = original;
        archived.archive_state = .archived;
        archived.archive_seq = 10;
        _ = try refresh(&state, .changed, testToken(2), &.{archived});
        var restored = if (changed)
            session(&ref, .{ .approval = ago(0) }, .{ .label = "Later work", .turn = 8, .first_action = 42 })
        else
            original;
        restored.read_version = testToken(3);
        _ = try refresh(&state, .changed, testToken(3), &.{restored});
        const text = try screenText(&state, 80, 24, .{});
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(if (changed) "●" else "◝", markOf(text, "Later work"));
        try std.testing.expect(!conversation(&state, ref, true).stoppable);
        try expectEffects(&.{}, try step(&state, .{ .conversed = .{ .reference = ref, .work = .working, .input = .{ .stop = true } } }));
        var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer departure.deinit();
        try writeDeparture(&state, null, &departure.writer);
        try std.testing.expect(std.mem.indexOf(u8, departure.written(), "rui request recover original-stop-key") != null);
    };
}

test "SUI-5 stop_intent" {
    try stopRestoredRowCase();
    try stopUnlistedConversationCase();
    try stopHostReplacementCase();
    try stopLaterObservationCase();
    try stopObservationFreshnessCase();
    try stopCase2();
    try stopCase3();
    try stopCase4();
    try stopCase1();
}

test "a defaults save keeps how it ended until the next one ends" {
    var state = try opened(&.{});
    defer testRelease(&state);
    try std.testing.expectEqual(null, state.defaultsWritten());
    for ([_]bool{ true, false, true }) |written| {
        try expectEffects(&.{}, try step(&state, .{ .defaults_written = written }));
        try std.testing.expectEqual(@as(?bool, written), state.defaultsWritten());
    }
}

test "signing in records the login, schedules a walk and says only a failed default save" {
    const Case = struct { binding: ?Default, failed: bool, said: ?[]const u8 };
    const saved = Default.of("codex", "m");
    for ([_]Case{
        .{ .binding = saved, .failed = false, .said = null },
        .{ .binding = saved, .failed = true, .said = "Sign-in saved; couldn't save default" },
        .{ .binding = null, .failed = false, .said = null },
        .{ .binding = null, .failed = true, .said = "Sign-in saved; couldn't save default" },
    }) |case| for ([_]bool{ false, true }) |had_notice| {
        var state = try opened(&.{});
        defer testRelease(&state);
        try expectEffects(&.{}, try step(&state, .{ .tick = test_now_s * 1000 }));
        if (had_notice) _ = try step(&state, .{ .conversed = .{ .reference = "k7m2qx".*, .work = .finished, .input = .{ .stop = false } } });
        const before = state.default;
        const revision = state.presentation_revision;
        const signed = try step(&state, .{ .signed_in = .{ .at_s = test_now_s + 5, .binding = case.binding, .default_failed = case.failed } });
        try std.testing.expect(state.presentation_revision != revision);
        try std.testing.expectEqual(@as(?u64, test_now_s + 5), state.login_at);
        try std.testing.expect(std.meta.eql(if (case.binding) |binding| binding else before, state.default));
        try expectNotice(&state, case.said orelse if (had_notice) "k7m2qx is already finished." else null);
        if (case.said != null) try std.testing.expectEqual(Colour.failure, state.notice.?.colour);
        try expectEffects(&.{.{ .list = .{ .since = testToken(1), .archive = .active } }}, signed);
    };
}

test "a walk not yet due starts at once on a sign-in" {
    var state = try opened(&.{});
    defer testRelease(&state);
    try expectEffects(&.{}, try step(&state, .{ .tick = test_now_s * 1000 + 1 }));
    try expectEffects(&.{.{ .list = .{ .since = testToken(1), .archive = .active } }}, try step(&state, .{ .signed_in = .{ .at_s = test_now_s, .binding = null, .default_failed = false } }));
}

test "the model query shows the menu once read, and is ready only when nothing is asked or loading" {
    const Reading = enum { unread, asking, invalid, unanswered, loading, complete, left };
    const codex = provider_route.nameOf(.codex);
    for (std.enums.values(Reading)) |read| for ([_]bool{ false, true }) |limited| {
        var state = try opened(&.{});
        defer testRelease(&state);
        if (limited) {
            var host: Host = .{ .instance = testToken(0).instance, .started_at = test_now_s, .slots = 2, .slots_in_use = 0 };
            try host.limited.insert(codex);
            _ = try step(&state, .{ .host = host });
        }
        switch (read) {
            .unread => {},
            .asking => _ = try step(&state, .{ .clicked = .{ .target = .settings } }),
            .invalid => _ = try step(&state, .{ .models = .invalid }),
            .unanswered => _ = try step(&state, .{ .models = .unanswered }),
            .loading => _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .loading = true } } }),
            .complete, .left => {
                _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .entries = true } } });
                if (read == .left) _ = try step(&state, .leave);
            },
        }
        const shown = models(&state, &.{});
        try std.testing.expectEqual(read == .loading or read == .complete, shown.menu != null);
        try std.testing.expectEqual(read == .invalid or read == .unanswered or read == .complete, shown.ready);
        try std.testing.expectEqual(limited, shown.limited.contains(codex));
        try std.testing.expectEqual(@as(u64, switch (read) {
            .unread, .asking, .invalid, .unanswered => 0,
            .loading, .complete => 1,
            .left => 2,
        }), shown.revision);
    };
}

test "the model menu owner asks once per unanswered need and counts a revision only for a replaced or released menu" {
    const Prior = enum { unread, asking, invalid, unanswered, loading, complete };
    const Next = enum { open, tick, loading_menu, complete_menu, invalid, unanswered, leave };
    for (std.enums.values(Prior)) |prior| for (std.enums.values(Next)) |next| {
        var state = try opened(&.{session("models", .{ .finished = ago(1) }, .{})});
        defer testRelease(&state);
        switch (prior) {
            .unread => {},
            .asking => _ = try step(&state, .{ .clicked = .{ .target = .settings } }),
            .invalid => _ = try step(&state, .{ .models = .invalid }),
            .unanswered => _ = try step(&state, .{ .models = .unanswered }),
            .loading => _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .loading = true } } }),
            .complete => _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .entries = true } } }),
        }
        const revision = models(&state, &.{}).revision;
        const asks = prior != .asking;
        const list: Effect = .{ .list = .{ .since = testToken(1), .archive = .active } };
        switch (next) {
            .open => try expectEffects(if (asks) &.{ .{ .open = .{ .reference = "models".* } }, .{ .list_models = .list } } else &.{.{ .open = .{ .reference = "models".* } }}, try step(&state, .{ .open = "models".* })),
            .tick => try expectEffects(if (prior == .loading) &.{ list, .{ .list_models = .snapshot } } else &.{list}, try tickPast(&state, test_now_s * 1000 + list_interval_ms)),
            .loading_menu, .complete_menu => _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .loading = next == .loading_menu, .entries = next != .loading_menu } } }),
            .invalid => _ = try step(&state, .{ .models = .invalid }),
            .unanswered => _ = try step(&state, .{ .models = .unanswered }),
            .leave => _ = try step(&state, .leave),
        }
        const shown = models(&state, &.{});
        const replaced = next == .loading_menu or next == .complete_menu or next == .leave;
        try std.testing.expectEqual(revision + @intFromBool(replaced), shown.revision);
        switch (next) {
            .loading_menu => try std.testing.expect(shown.menu != null and !shown.ready),
            .complete_menu, .invalid, .unanswered => try std.testing.expect(shown.ready),
            .leave => try std.testing.expect(shown.menu == null and !shown.ready),
            .open => try std.testing.expect(!shown.ready),
            .tick => try std.testing.expectEqual(prior == .invalid or prior == .unanswered or prior == .complete, shown.ready),
        }
    };
}

test "an open asks the model list again whether the menu is unread, held or loading, and a read in flight is not doubled" {
    const Held = enum { unread, held, loading };
    for (std.enums.values(Held)) |held| {
        var shown_models: Models = .{};
        switch (held) {
            .unread => {},
            .held => {
                shown_models.menu = MenuFacts{ .entries = true };
                shown_models.read = .read;
            },
            .loading => {
                shown_models.menu = MenuFacts{ .loading = true };
                shown_models.read = .read;
            },
        }
        const read = shown_models.read;
        const loading = shown_models.menu.loading;
        try std.testing.expect(shown_models.ask(.list));
        try std.testing.expect(shown_models.asking != null);
        try std.testing.expect(!shown_models.ready());
        try std.testing.expect(!shown_models.ask(.list));
        try std.testing.expect(!shown_models.ask(.snapshot));
        try std.testing.expectEqual(read, shown_models.read);
        try std.testing.expectEqual(loading, shown_models.menu.loading);
    }
}

test "a tool stop is sent once per tool while it is out, and its answer settles it, says a refusal and names an unsure one on departure" {
    var state = try testState();
    defer testRelease(&state);
    const ref: Reference = "k7m2qx".*;
    const ask = struct {
        fn of(action: u64) Event {
            return .{ .conversed = .{ .reference = "k7m2qx".*, .work = .working, .input = .{ .stop_action = action } } };
        }
    }.of;
    var effects = try step(&state, ask(7));
    const seven = try expectCommand(.stop_action, .{ .reference = ref, .action = 7 }, effects);
    try std.testing.expect(effects.intent_admission == .admitted);
    effects = try step(&state, ask(7));
    try expectEffects(&.{}, effects);
    try std.testing.expect(effects.intent_admission == .refused);
    const nine = try expectCommand(.stop_action, .{ .reference = ref, .action = 9 }, try step(&state, ask(9)));
    _ = try step(&state, .{ .mutation = .{ .origin = seven, .outcome = .completed } });
    _ = try step(&state, .{ .mutation = .{ .origin = nine, .outcome = .{ .failed = "action_finished" } } });
    try say_text.expect("! k7m2qx tool not stopped: action_finished", state.notice.?.said());
    try std.testing.expectEqual(@as(usize, 0), state.request_count);
    const retried = (try step(&state, ask(7))).slice()[0].stop_action.origin;
    _ = try step(&state, .{ .mutation = .{ .origin = retried, .outcome = .{ .unconfirmed = "stop-handle" } } });
    try say_text.expect("! k7m2qx tool stop unconfirmed · details on exit", state.notice.?.said());
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try writeDeparture(&state, null, &departure.writer);
    try std.testing.expectEqualStrings("rui: Stop for tool 7 in k7m2qx is unconfirmed. Check with rui request inspect stop-handle\n" ++
        "To resend, run rui request recover stop-handle\n", departure.written());
}

test "request status is the newest request of the kind made for the Session" {
    const kinds = [_]enum { archive, stop, unarchive }{ .archive, .stop, .unarchive };
    const mine: Reference = "k7m2qx".*;
    const other: Reference = "b4n8wd".*;
    const Outcome = enum { none, completed, failed, unconfirmed };
    const Made = struct { kind: @TypeOf(kinds[0]), session: Reference, outcome: Outcome };
    const Case = struct { made: []const Made, left: bool, expected: [kinds.len]?RequestStatus };
    for ([_]Case{
        .{ .made = &.{}, .left = false, .expected = .{ null, null, null } },
        .{ .made = &.{.{ .kind = .archive, .session = other, .outcome = .none }}, .left = false, .expected = .{ null, null, null } },
        .{ .made = &.{.{ .kind = .stop, .session = mine, .outcome = .none }}, .left = false, .expected = .{ null, .pending, null } },
        .{ .made = &.{.{ .kind = .stop, .session = mine, .outcome = .unconfirmed }}, .left = false, .expected = .{ null, .unknown, null } },
        .{ .made = &.{.{ .kind = .archive, .session = mine, .outcome = .completed }}, .left = false, .expected = .{ null, null, null } },
        .{ .made = &.{.{ .kind = .archive, .session = mine, .outcome = .completed }}, .left = true, .expected = .{ .done, null, null } },
        .{ .made = &.{.{ .kind = .archive, .session = mine, .outcome = .failed }}, .left = false, .expected = .{ null, null, null } },
        .{ .made = &.{.{ .kind = .archive, .session = mine, .outcome = .failed }}, .left = true, .expected = .{ .failed, null, null } },
        .{ .made = &.{ .{ .kind = .archive, .session = mine, .outcome = .unconfirmed }, .{ .kind = .archive, .session = other, .outcome = .none } }, .left = false, .expected = .{ .unknown, null, null } },
        .{ .made = &.{ .{ .kind = .archive, .session = mine, .outcome = .unconfirmed }, .{ .kind = .unarchive, .session = other, .outcome = .none }, .{ .kind = .stop, .session = mine, .outcome = .completed } }, .left = true, .expected = .{ .unknown, .done, null } },
        .{ .made = &.{ .{ .kind = .unarchive, .session = mine, .outcome = .unconfirmed }, .{ .kind = .stop, .session = mine, .outcome = .none } }, .left = false, .expected = .{ null, .pending, .unknown } },
        .{ .made = &.{.{ .kind = .archive, .session = mine, .outcome = .none }}, .left = false, .expected = .{ .pending, null, null } },
    }) |case| {
        var state = try testState();
        defer testRelease(&state);
        var origins: [max_requests]RequestOrigin = undefined;
        for (case.made, 0..) |made, i| {
            const input: ConversationInput = switch (made.kind) {
                .archive => .{ .archive = .active },
                .stop => .{ .stop = true },
                .unarchive => .unarchive,
            };
            const before = state.request_count;
            const issued = try step(&state, .{ .conversed = .{ .reference = made.session, .work = .working, .input = input } });
            origins[i] = switch (issued.slice()[0]) {
                inline .stop, .archive => |command| command.origin,
                else => return error.MissingAction,
            };
            try std.testing.expectEqual(before + 1, state.request_count);
        }
        if (case.left) _ = try step(&state, .leave);
        for (case.made, 0..) |made, i| {
            const outcome: MutationOutcome = switch (made.outcome) {
                .none => continue,
                .completed => .completed,
                .failed => .{ .failed = "refused" },
                .unconfirmed => .{ .unconfirmed = "saved-handle" },
            };
            _ = try step(&state, .{ .mutation = .{ .origin = origins[i], .outcome = outcome } });
        }
        for (kinds, case.expected) |kind, expected| {
            try std.testing.expectEqual(expected, requestStatus(&state, switch (kind) {
                .archive => .archive,
                .stop => .stop,
                .unarchive => .unarchive,
            }, mine));
        }
    }
}

const Refresh = @import("model_refresh_state.zig");

test "refresh completion retains the last menu for stale host, a newer check, and timeout" {
    const host: @import("protocol.zig").InstanceId = @splat(1);
    for ([_]enum { host, move, timeout }{ .host, .move, .timeout }) |scenario| {
        var state = try opened(&.{session("models", .{ .finished = ago(1) }, .{})});
        defer testRelease(&state);
        state.read_instance = host;
        _ = try step(&state, .{ .open = "models".* });
        _ = try step(&state, .{ .models = .{ .menu = MenuFacts{ .entries = true } } });
        const installed = state.models.revision;
        checkConnection(&state, connection.Name.parse("work").?);
        const work = state.modelRefreshOpportunity(0, false).?;
        if (scenario == .move) {
            checkConnection(&state, connection.Name.parse("other").?);
        }
        _ = try step(&state, .{ .model_refresh = .{ .work = work, .at_ns = if (scenario == .timeout) 20 * 1_000_000_000 else 1, .reply = .{ .ticket = .{ .instance = if (scenario == .host) @splat(2) else host, .generation = 1 }, .status = .succeeded, .cause = .none, .menu = MenuFacts{ .entries = true } } } });
        try std.testing.expectEqual(installed, state.models.revision);
        if (scenario == .timeout) try std.testing.expect(state.modelRefreshOpportunity(21 * 1_000_000_000, false) == null);
    }
}

test "an open search hides the provider band, so its box sits directly above its results" {
    var state = try opened(&.{failedRow("aaaaaa", 60, "provider_quota", test_now_s + 600)});
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try headerSegments(arena.allocator(), &state, 80, .{})).len != 0);
    state.size = .{ .width = 80, .height = 24 };
    var search: @import("overview_search.zig").Search = .{};
    defer search.deinit(std.testing.allocator);
    state.search = &search;
    _ = search.step(.{ .open = false });
    try std.testing.expectEqual(@as(usize, 0), (try headerSegments(arena.allocator(), &state, 80, .{})).len);
    _ = search.step(.close);
    try std.testing.expect((try headerSegments(arena.allocator(), &state, 80, .{})).len != 0);
}

test "overview redraw ignores roster animation while search results are visible" {
    var state = try opened(&.{session("aaaaaa", .{ .working = ago(0) }, .{ .label = "Working" })});
    defer testRelease(&state);
    const search_module = @import("overview_search.zig");
    var search: search_module.Search = .{};
    defer search.deinit(std.testing.allocator);
    state.search = &search;
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .typed = .{ .text = "match", .cursor = 5 } });
    const work = search.step(.take_work).work.?;
    const row: search_module.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = try search_module.Label.from("Example"), .snippet = try search_module.Snippet.from("matching excerpt"), .archived = false };
    _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{row}, .next = null, .catching_up = true } } } });
    try std.testing.expectEqual(@as(?u64, null), nextRedrawAt(&state, .{ .end = Lines.count(&state) }, .{}, 1000));
}

test "overview search edges include continuation, exclude notice lines and stop at the final duplicate" {
    var state = try opened(&.{session("bbbbbb", .{ .finished = ago(1) }, .{})});
    state.older = true;
    state.newer = true;
    defer testRelease(&state);
    const search_module = @import("overview_search.zig");
    var search: search_module.Search = .{};
    defer search.deinit(std.testing.allocator);
    state.search = &search;
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .typed = .{ .text = "match", .cursor = 5 } });
    const row: search_module.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = .{}, .archived = false };
    const cursor = try search_module.Cursor.from("next");
    for ([_]?search_module.Cursor{ cursor, null }) |next| {
        const work = search.step(.take_work).work.?;
        _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{row}, .next = next, .catching_up = true } } } });
        try std.testing.expectEqual(@as(usize, 1), Lines.sessionsFrom(&state, 0));
        try std.testing.expectEqual(@as(usize, 1), Lines.sessionsFrom(&state, 1));
        try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, .above, 0));
        try std.testing.expectEqual(if (next != null) Overflow.directional else Overflow.none, edgeOverflow(&state, .below, 0));
        for (std.enums.values(Edge)) |side| try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, side, 1));
        _ = search.step(.{ .viewport = .{ .generation = work.generation, .end = 1 } });
    }
    _ = search.step(.{ .key = .refresh });
    const work = search.step(.take_work).work.?;
    _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{}, .next = cursor, .catching_up = false } } } });
    for (std.enums.values(Edge)) |side| try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, side, 0));
    const continuation = search.step(.take_work).work.?;
    _ = search.step(.{ .answered = .{ .work = continuation, .answer = .{ .ready = .{ .rows = &.{row}, .next = null, .catching_up = false } } } });
    for (std.enums.values(Edge)) |side| {
        try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, side, 0));
        try std.testing.expectEqual(Overflow.counted, edgeOverflow(&state, side, 1));
    }
}

test "overview search renders result lines and search control" {
    var state: State = undefined;
    try testInit(&state, .{ .home = "/h" });
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const controls_line = try controls(a, &state, true, 40, .{});
    var found = false;
    for (controls_line.regions) |region| if (region.target == .search) {
        found = true;
    };
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(?SearchField, null), searchField(&state));
    const search_module = @import("overview_search.zig");
    var search: search_module.Search = .{};
    defer search.deinit(std.testing.allocator);
    state.search = &search;
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .typed = .{ .text = "match", .cursor = 5 } });
    const work = search.step(.take_work).work.?;
    const row: search_module.Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = try search_module.Label.from("Example"), .snippet = try search_module.Snippet.from("matching excerpt"), .archived = true };
    _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{row}, .next = null, .catching_up = false } } } });
    try std.testing.expectEqual(@as(usize, 1), Lines.count(&state));
    try std.testing.expectEqual(@as(?usize, 0), lineOfReference(&state, "aaaaaa".*));
    _ = search.step(.{ .key = .refresh });
    const indexing = search.step(.take_work).work.?;
    var label = row;
    label.target.session = "bbbbbb".*;
    label.kind = .label;
    var tool = row;
    tool.target.session = "cccccc".*;
    tool.kind = .call;
    _ = search.step(.{ .answered = .{ .work = indexing, .answer = .{ .ready = .{ .rows = &.{ label, row, tool }, .next = null, .catching_up = true } } } });
    try std.testing.expectEqual(@as(usize, 4), Lines.count(&state));
    try std.testing.expectEqual(@as(?usize, 1), selectedLine(&state));
    _ = search.step(.{ .key = .next });
    try std.testing.expectEqual(@as(?usize, 2), selectedLine(&state));
    try std.testing.expectEqual(@as(?usize, 2), lineOfReference(&state, "aaaaaa".*));
    try std.testing.expectEqual(@as(?usize, 3), lineOfReference(&state, "cccccc".*));
    for ([_]usize{ 3, 3, 2, 1, 0 }, 0..) |remaining, index| {
        try std.testing.expectEqual(remaining, sessionsFrom(&state, index));
    }
    const notice = (try Lines.at(a, &state, 0, 40, .{}, 0)).?;
    const first = (try Lines.at(a, &state, 1, 40, .{}, 0)).?;
    const second = (try Lines.at(a, &state, 2, 40, .{}, 0)).?;
    try std.testing.expect((try styleOf(notice.segments, "Indexing · ctrl+r refresh")).colour == .quiet);
    const drawn: Click = .{ .search_result = .{ .generation = indexing.generation, .target = row.target } };
    try std.testing.expect(first.excerpt == null);
    try std.testing.expectEqual(@as(?usize, 2), Lines.searchTarget(&state, drawn.search_result));
    try std.testing.expectEqual(drawn, second.target.?);
    try std.testing.expect((try styleOf(second.segments, " Archived")).colour == .quiet);
    try std.testing.expect((try styleOf(second.excerpt.?, "matching excerpt")).colour == .quiet);
    _ = search.step(.{ .key = .refresh });
    const empty = search.step(.take_work).work.?;
    _ = search.step(.{ .answered = .{ .work = empty, .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } } } });
    const empty_line = (try Lines.at(a, &state, 0, 40, .{}, 0)).?;
    try std.testing.expect((try styleOf(empty_line.segments, "No matching chats")).colour == .quiet);
}

test "a search result centers its matches in the available cells and bolds only the visible query words" {
    const search_module = @import("overview_search.zig");
    const Case = struct {
        width: u16,
        kind: @FieldType(search_module.Row, "kind"),
        text: []const u8 = "a long prefix abcdef ready ghijkl",
        query: []const u8 = "ready",
        bold: []const []const u8 = &.{"ready"},
        shown: []const u8,
        unicode: bool = true,
        archived: bool = false,
    };
    for ([_]Case{
        .{ .kind = .assistant, .width = 19, .shown = "…def ready ghi…" },
        .{ .kind = .label, .width = 28, .archived = true, .shown = "▪ …def ready ghi… Archived" },
        .{ .kind = .label, .width = 17, .unicode = false, .shown = "* ... ready ..." },
        .{ .kind = .label, .width = 9, .shown = "▪ ready" },
        .{ .kind = .label, .width = 7, .shown = "▪ rea", .bold = &.{"rea"} },
        .{ .kind = .label, .width = 4, .shown = "▪", .bold = &.{} },
        .{ .kind = .label, .width = 14, .text = "abcde 界 ready", .shown = "▪ … 界 ready" },
        .{ .kind = .label, .width = 9, .text = "abcde e\u{301} ghijkl", .query = "e", .shown = "▪ … e\u{301} …", .bold = &.{"e\u{301}"} },
        .{ .kind = .label, .width = 40, .text = "Chief of Staff", .query = "chief of staff", .shown = "▪ Chief of Staff", .bold = &.{ "Chief", "of", "Staff" } },
        .{ .kind = .label, .width = 14, .text = "Chief of Staff", .query = "chief of staff", .shown = "▪ Chief of …", .bold = &.{ "Chief", "of" } },
        .{ .kind = .user, .width = 60, .text = "Chief of Staff", .query = "chief of staff", .shown = "Chief of Staff", .bold = &.{ "Chief", "of", "Staff" } },
        .{ .kind = .call, .width = 21, .text = "a long prefix Chief of Staff", .query = "chief of", .shown = "Tool · …Chief of…", .bold = &.{ "Chief", "of" } },
    }) |case| {
        var state: State = undefined;
        try testInit(&state, .{ .home = "/h" });
        defer testRelease(&state);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var search: search_module.Search = .{};
        defer search.deinit(std.testing.allocator);
        state.search = &search;
        _ = search.step(.{ .open = false });
        _ = search.step(.{ .typed = .{ .text = case.query, .cursor = case.query.len } });
        const work = search.step(.take_work).work.?;
        const cursor = @import("session_search_cursor.zig");
        const words = try cursor.Terms.parse(case.query);
        const excerpt = cursor.excerpt(case.text, words.slice()[0], words.slice()).?;
        const row: search_module.Row = .{
            .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 },
            .label = try search_module.Label.from(case.text),
            .snippet = try search_module.Snippet.from(case.text),
            .highlights = excerpt.highlights,
            .kind = case.kind,
            .archived = case.archived,
        };
        _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{row}, .next = null, .catching_up = false } } } });
        const line = (try Lines.at(arena.allocator(), &state, 0, case.width, .{ .unicode = case.unicode }, 0)).?;
        try std.testing.expectEqual(case.kind != .label, line.excerpt != null);
        const marked = line.excerpt orelse line.segments;
        try expectLine(marked, case.width, &.{case.shown});
        var bold: [8][]const u8 = undefined;
        var count: usize = 0;
        for (marked) |segment| if (segment.style.bold) {
            bold[count] = segment.text;
            count += 1;
        };
        try std.testing.expectEqual(case.bold.len, count);
        for (case.bold, bold[0..count]) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

test "a new chat opens on the given defaults, else the first served connection, else none" {
    const codex = connection.Name.parse("codex").?;
    const openai = connection.Name.parse("openai").?;
    var served: connection_names.NameSet = .{};
    try std.testing.expectEqual(@as(?Default, null), Default.orFirstServed(null, &served));
    try served.insert(codex);
    try served.insert(openai);
    const first = Default.orFirstServed(null, &served).?;
    try std.testing.expect(first.provider.eql(codex) and first.needsModel());
    const given = Default.of("openai", "gpt").?;
    try std.testing.expect(std.meta.eql(given, Default.orFirstServed(given, &served).?));
}

test "the overview holds the newest 1,024 chats and never drops one that needs the person" {
    const total = max_rows + 6;
    const rows = try std.testing.allocator.alloc(Listed, total);
    defer std.testing.allocator.free(rows);
    var refs: [total + 1][6]u8 = undefined;
    for (&refs, 0..) |*ref, i| _ = std.fmt.bufPrint(ref, "c{d:0>5}", .{i}) catch unreachable;
    for (rows, 0..) |*row, i| row.* = session(&refs[i], .{ .finished = ago(10 + i) }, .{});
    rows[total - 1] = session(&refs[total - 1], .{ .approval = ago(10 + total) }, .{});
    rows[total - 2] = session(&refs[total - 2], .{ .finished = ago(10 + total) }, .{ .pin_order = 1 });
    var state = try opened(rows);
    defer testRelease(&state);
    var active: usize = 0;
    for (state.rows.items) |*row| active += @intFromBool(row.active());
    try std.testing.expectEqual(@as(usize, max_rows), active);
    try std.testing.expect(state.older);
    try std.testing.expect(state.find(refs[total - 1]) != null);
    try std.testing.expect(state.find(refs[total - 2]) != null);
    for (total - 8..total - 2) |dropped| try std.testing.expect(state.find(refs[dropped]) == null);
    try std.testing.expect(state.find(refs[total - 9]) != null);

    _ = try refresh(&state, .changed, testToken(2), &.{session(&refs[total], .{ .working = ago(1) }, .{})});
    try std.testing.expect(state.find(refs[total]) != null);
    try std.testing.expect(state.find(refs[total - 9]) == null);
    try std.testing.expect(state.older);

    _ = try refresh(&state, .full, testToken(3), rows[0..3]);
    try std.testing.expect(!state.older);
}

test "the overview remembers at most 4,096 chats it no longer holds, forgetting the longest unlisted first" {
    const batch = max_rows;
    const batches = max_seen / batch + 2;
    const rows = try std.testing.allocator.alloc(Listed, batch);
    defer std.testing.allocator.free(rows);
    var refs: [batches][batch][6]u8 = undefined;
    for (&refs, 0..) |*set, b| for (set, 0..) |*ref, i| {
        _ = std.fmt.bufPrint(ref, "{c}{d:0>5}", .{ @as(u8, 'm') + @as(u8, @intCast(b)), i }) catch unreachable;
    };
    var state = try opened(&.{});
    defer testRelease(&state);
    for (0..batches) |b| {
        for (rows, 0..) |*row, i| row.* = session(&refs[b][i], .{ .idle = ago(10 + i) }, .{});
        state.now_ms += 1000;
        _ = try refresh(&state, .full, testToken(@intCast(2 + b)), rows);
        try std.testing.expect(state.seen.items.len <= max_seen);
    }
    try std.testing.expectEqual(@as(usize, max_seen), state.seen.items.len);
    try std.testing.expect(state.entryOf(refs[batches - 1][0]) != null);
    try std.testing.expect(state.entryOf(refs[2][batch - 1]) != null);
    try std.testing.expect(state.entryOf(refs[0][0]) == null and state.entryOf(refs[1][batch - 1]) == null);
}

test "the remembered chats never outgrow their storage, even while the terminal takes no clears" {
    const batch = max_rows;
    const batches = (max_seen + row_capacity) / batch + 2;
    const rows = try std.testing.allocator.alloc(Listed, batch);
    defer std.testing.allocator.free(rows);
    var refs: [batches][batch][6]u8 = undefined;
    for (&refs, 0..) |*set, b| for (set, 0..) |*ref, i| {
        _ = std.fmt.bufPrint(ref, "{c}{d:0>5}", .{ @as(u8, 'm') + @as(u8, @intCast(b)), i }) catch unreachable;
    };
    var state = try opened(&.{});
    defer testRelease(&state);
    for (0..batches) |b| {
        for (rows, 0..) |*row, i| row.* = session(&refs[b][i], .{ .finished = ago(10 + i) }, .{});
        state.now_ms += 1000;
        _ = try refresh(&state, .full, testToken(@intCast(2 + b)), rows);
        var owed = state.unsettledStatuses();
        while (owed.next()) |record| if (record.status != null) state.statusTaken(record.taken());
        try std.testing.expect(state.seen.items.len <= state.seen.capacity);
    }
    var unsettled: usize = 0;
    for (state.seen.items) |*entry| unsettled += @intFromBool(!entry.settled());
    try std.testing.expectEqual(unsettled, state.unsettled);
    try std.testing.expect(state.entryOf(refs[1][0]) == null);
    for (refs[batches - 1]) |ref| try std.testing.expect(state.entryOf(ref) != null);
}

test "a chat whose status is still on the terminal is remembered until the terminal clears it" {
    const batch = max_rows;
    const batches = max_seen / batch + 2;
    const rows = try std.testing.allocator.alloc(Listed, batch);
    defer std.testing.allocator.free(rows);
    var refs: [batches][batch][6]u8 = undefined;
    for (&refs, 0..) |*set, b| for (set, 0..) |*ref, i| {
        _ = std.fmt.bufPrint(ref, "{c}{d:0>5}", .{ @as(u8, 'm') + @as(u8, @intCast(b)), i }) catch unreachable;
    };
    var state = try opened(&.{});
    defer testRelease(&state);
    for (0..batches) |b| {
        for (rows, 0..) |*row, i| row.* = session(&refs[b][i], .{ .finished = ago(10 + i) }, .{});
        state.now_ms += 1000;
        _ = try refresh(&state, .full, testToken(@intCast(2 + b)), rows);
        var owed = state.unsettledStatuses();
        while (owed.next()) |record| if (record.status != null) state.statusTaken(record.taken());
    }
    const shown = state.entryOf(refs[1][0]).?;
    try std.testing.expect(shown.status == null and shown.delivered != .none);
    try std.testing.expect(state.seen.items.len > max_seen);
    var owed = state.unsettledStatuses();
    while (owed.next()) |record| state.statusTaken(record.taken());
    state.forgetSeen(0);
    try std.testing.expectEqual(@as(usize, max_seen), state.seen.items.len);
}

test "past the cap even chats at work leave, oldest first, but never the open one" {
    const total = max_rows + 4;
    const rows = try std.testing.allocator.alloc(Listed, total);
    defer std.testing.allocator.free(rows);
    var refs: [total][6]u8 = undefined;
    for (&refs, 0..) |*ref, i| _ = std.fmt.bufPrint(ref, "w{d:0>5}", .{i}) catch unreachable;
    for (rows, 0..) |*row, i| row.* = session(&refs[i], .{ .working = ago(10 + i) }, .{});
    rows[0] = session(&refs[0], .{ .finished = ago(5) }, .{});
    var state = try opened(rows[total - 1 ..]);
    defer testRelease(&state);
    state.conversing = refs[total - 1];
    _ = try refresh(&state, .full, testToken(2), rows);
    var active: usize = 0;
    for (state.rows.items) |*row| active += @intFromBool(row.active());
    try std.testing.expectEqual(@as(usize, max_rows), active);
    try std.testing.expect(state.older);
    try std.testing.expect(state.find(refs[0]) == null);
    try std.testing.expect(state.find(refs[total - 1]) != null);
    for (total - 4..total - 1) |dropped| try std.testing.expect(state.find(refs[dropped]) == null);
    try std.testing.expect(state.find(refs[total - 5]) != null);
}

test "past the cap of chats at work, the band scrolled to stays held, and the open chat beside it" {
    const total = max_rows + 40;
    const rows = try std.testing.allocator.alloc(Listed, total);
    defer std.testing.allocator.free(rows);
    var refs: [total][6]u8 = undefined;
    for (&refs, 0..) |*ref, i| _ = std.fmt.bufPrint(ref, "k{d:0>5}", .{i}) catch unreachable;
    for (rows, 0..) |*row, i| row.* = session(&refs[i], .{ .working = ago(10 + i) }, .{});
    var state = try opened(rows);
    defer testRelease(&state);
    try std.testing.expect(state.older and !state.newer);
    try std.testing.expect(state.find(refs[total - 1]) == null);
    state.conversing = refs[5];

    const order = state.order.items;
    state.cursor.selected = .{ .session = state.rows.items[order[order.len - 1]].reference };
    const down = try step(&state, .{ .tick = state.now_ms });
    try std.testing.expect(state.band == .below);
    if (!hasEffect(down, .list)) _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    _ = try respond(&state, .full, testToken(4), rows);
    try std.testing.expect(state.find(refs[total - 1]) != null);
    try std.testing.expect(state.find(refs[0]) == null and state.find(refs[6]) == null);
    try std.testing.expect(state.find(refs[5]) != null);
    try std.testing.expect(state.newer and !state.older);

    state.cursor.selected = .{ .session = state.rows.items[state.order.items[0]].reference };
    const up = try step(&state, .{ .tick = state.now_ms });
    try std.testing.expect(state.band == .above);
    if (!hasEffect(up, .list)) _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    _ = try respond(&state, .full, testToken(50), rows);
    try std.testing.expect(state.find(refs[1]) != null);
    try std.testing.expect(state.find(refs[total - 1]) == null);
    try std.testing.expect(state.older);
}

test "scrolling past the held chats reads the older ones, and back up reads the newer ones" {
    const total = max_rows + 40;
    const rows = try std.testing.allocator.alloc(Listed, total);
    defer std.testing.allocator.free(rows);
    var refs: [total][6]u8 = undefined;
    for (&refs, 0..) |*ref, i| _ = std.fmt.bufPrint(ref, "p{d:0>5}", .{i}) catch unreachable;
    for (rows, 0..) |*row, i| row.* = session(&refs[i], .{ .finished = ago(10 + i) }, .{});
    var state = try opened(rows);
    defer testRelease(&state);
    try std.testing.expect(state.older and !state.newer);
    try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, .above, 0));
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .below, 0));
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .above, 1));
    try std.testing.expect(state.find(refs[total - 1]) == null);

    const order = state.order.items;
    state.cursor.selected = .{ .session = state.rows.items[order[order.len - 1]].reference };
    const down = try step(&state, .{ .tick = state.now_ms });
    try std.testing.expect(state.band == .below);
    if (!hasEffect(down, .list)) _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const last = (try Lines.at(arena.allocator(), &state, Lines.count(&state) - 1, 80, .{}, 0)).?;
        var found = false;
        for (last.segments) |segment| found = found or std.mem.indexOf(u8, segment.text, "Loading older chats") != null;
        try std.testing.expect(found);
    }
    _ = try respond(&state, .full, testToken(4), rows);
    try std.testing.expect(state.find(refs[total - 1]) != null);
    try std.testing.expect(state.find(refs[0]) == null);
    try std.testing.expect(state.newer and !state.older);
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .above, 0));
    try std.testing.expectEqual(Overflow.none, edgeOverflow(&state, .below, 0));
    try std.testing.expectEqual(Overflow.directional, edgeOverflow(&state, .below, 1));

    const finished = total - 2;
    const working = total - 3;
    try std.testing.expect(state.find(refs[finished]) != null and state.find(refs[working]) != null);
    _ = try refresh(&state, .changed, testToken(40), &.{
        session(&refs[finished], .{ .finished = ago(1) }, .{}),
        session(&refs[working], .{ .working = ago(1) }, .{}),
    });
    try std.testing.expect(state.find(refs[finished]) == null);
    try std.testing.expect(state.find(refs[working]).?.state == .working);

    state.cursor.selected = .{ .session = state.rows.items[state.order.items[0]].reference };
    const up = try step(&state, .{ .tick = state.now_ms });
    try std.testing.expect(state.band == .above);
    if (!hasEffect(up, .list)) _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    _ = try respond(&state, .full, testToken(50), rows);
    try std.testing.expect(state.find(refs[1]) != null);
    try std.testing.expect(state.find(refs[0]) == null);
    try std.testing.expect(state.newer and state.older);

    var token: u64 = 60;
    while (state.band != .head and token < 64) : (token += 1) {
        if (state.walk.phase == .idle) {
            state.cursor.selected = .{ .session = state.rows.items[state.order.items[0]].reference };
            if (!hasEffect(try step(&state, .{ .tick = state.now_ms }), .list)) _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
        }
        _ = try respond(&state, .full, testToken(token), rows);
    }
    try std.testing.expect(state.band == .head);
    try std.testing.expect(state.find(refs[0]) != null);
    try std.testing.expect(!state.newer and state.older);
}

test "a later Turn's finish the open chat read first is still a done record when the next listing shows it" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .finished = ago(0) }, .{ .label = "Lane", .turn = 1 })});
    defer testRelease(&state);
    var records: [8]StatusRecord = undefined;
    try expectRecords(&.{}, sentRecords(&state, &records));
    _ = try step(&state, .{ .conversation = ref });
    _ = sentRecords(&state, &records);
    _ = try step(&state, .{ .observed = .{ .reference = ref, .read_version = testToken(2), .work = fixtureWork(.{ .state = .{ .finished = ago(0) }, .turn = 2, .operation = 2 }), .opening = false } });
    try expectRecords(&.{}, sentRecords(&state, &records));
    _ = try refresh(&state, .changed, testToken(3), &.{session(&ref, .{ .finished = ago(0) }, .{ .label = "Lane", .turn = 2 })});
    try expectRecords(&.{.{ .reference = ref, .name = "Lane", .status = .done }}, sentRecords(&state, &records));
}

test "a stop that never reached the Host keeps its capture without showing work as stopping" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{})});
    defer testRelease(&state);
    state.cursor.selected = .{ .session = ref };
    const origin = try expectCommand(.stop, ref, try press(&state, .stop));
    _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .not_sent = "saved-stop" } } });
    try std.testing.expectEqual(Kind.working, classOf(&state, state.find(ref).?).kind);
    try expectEffects(&.{}, try press(&state, .stop));
    try expectNotice(&state, "! k7m2qx stop not sent · details on exit");
}

test "a stop left in the queue on departure was not sent and has no handle" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .working = ago(10) }, .{})});
    defer testRelease(&state);
    state.cursor.selected = .{ .session = ref };
    _ = try expectCommand(.stop, ref, try press(&state, .stop));
    var departure: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer departure.deinit();
    try writeDeparture(&state, null, &departure.writer);
    try std.testing.expectEqualStrings("rui: Stop for k7m2qx was not sent.\n", departure.written());
}

test "a click on the list's needs-you edge opens the next chat that needs the person" {
    var state = try opened(&.{
        session("a1b2c3", .{ .idle = ago(10) }, .{ .label = "Rests" }),
        session("w4w4w4", .{ .approval = ago(20) }, .{ .label = "Waits", .turn = 1, .first_action = 3 }),
    });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = "a1b2c3".* };
    const effects = try step(&state, .{ .clicked = .{ .target = .next_question } });
    try expectSelected(&state, "w4w4w4");
    try std.testing.expect(hasEffect(effects, .open));
    for (effects.slice()) |effect| if (effect == .open) try std.testing.expectEqualStrings("w4w4w4", &effect.open.reference);
}

test "Settings and Sign-in may save defaults only while the overview is here and no Upgrade holds it" {
    const unchanged: upgrade_status.Run = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } };
    const Case = struct { left: bool = false, upgrade: session_upgrade.Upgrade = .{}, admits: bool };
    for ([_]Case{
        .{ .admits = true },
        .{ .left = true, .admits = false },
        .{ .upgrade = .{ .run = .checking }, .admits = false },
        .{ .upgrade = .{ .run = .cancelling }, .admits = false },
        .{ .upgrade = .{ .run = unchanged }, .admits = true },
        .{ .upgrade = .{ .run = unchanged, .after = .reobserving }, .admits = false },
        .{ .upgrade = .{ .after = .blocked }, .admits = false },
    }, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var state = try opened(&.{});
        defer testRelease(&state);
        state.upgrade = case.upgrade;
        if (case.left) _ = try step(&state, .leave);
        try std.testing.expectEqual(case.admits, admitsDefaultsEdit(&state));
    }
}

test "SUI-138 folded Stop and Archive spare a visible grandchild after its creator leaves the Archived window" {
    var host: [200]Listed = undefined;
    try fillRoster(&host);
    for (&host, 0..) |*row, i| {
        row.archive_state = .archived;
        row.archive_seq = host.len - i;
    }
    const root = session("a1b2c3", .{ .working = ago(1) }, .{ .label = "Parent", .descendant_count = 2 });
    const child = session(&host[1].reference, .{ .working = ago(2) }, .{ .creator = root.reference, .descendant_count = 1 });
    const leaf = session("k7m2qx", .{ .working = ago(3) }, .{ .label = "Leaf", .creator = child.reference });
    const Case = enum { loaded, trimmed, committed, newer_walk, newer_commit, restored };
    for (std.enums.values(Case)) |case| for ([_]Action{ .bulk_stop, .bulk_archive }) |action| {
        errdefer std.debug.print("{s} {s}\n", .{ @tagName(case), @tagName(action) });
        var state = try opened(&.{ root, child, leaf });
        defer testRelease(&state);
        state.size = .{ .width = 80, .height = 10 };
        const committed = case == .committed or case == .newer_commit;
        const newer = case == .newer_walk or case == .newer_commit;
        var active = child;
        active.read_version = testToken(if (newer) 12 else 10);
        _ = try testWalk(&state);
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{active}, .answer = null } } });
        if (committed) _ = try respond(&state, .changed, testToken(10), &.{});

        const read = try expectArchivedHead(try step(&state, .{ .clicked = .{ .target = .archived } }));
        var buffer: [archived_page_rows]Listed = undefined;
        var page = hostPage(&host, .head, &buffer);
        page.since = testToken(11);
        _ = try step(&state, .{ .archived = .{ .read = read, .page = page } });
        if (!committed) _ = try respond(&state, .changed, testToken(10), &.{});
        try std.testing.expectEqual(if (newer) ArchiveState.active else .archived, state.find(child.reference).?.archive_state);
        if (case != .loaded) {
            var top = host[0].reference;
            for (0..40) |_| _ = try wheelRows(&state, &host, &top, true);
            try std.testing.expectEqual(newer, state.find(child.reference) != null);
        }
        _ = try step(&state, .{ .clicked = .{ .target = .sessions } });
        if (case == .restored) _ = try refresh(&state, .changed, testToken(12), &.{child});
        _ = try press(&state, .next);
        _ = try press(&state, .collapse_tree);
        _ = try press(&state, .toggle_row);
        const linked = newer or case == .restored;
        try expectOrder(&state, if (linked) &.{"Parent"} else &.{ "Parent", "Leaf" });
        try std.testing.expect(state.marked(root.reference) and !state.marked(leaf.reference));
        const expected: []const Reference = if (linked) &.{ leaf.reference, child.reference, root.reference } else &.{root.reference};
        try expectFoldedRequests(&state, action, expected);
    };
}

test "SUI-138 folded Stop and Archive reach a restored chat's child only when the fold hides it" {
    const parent = session("a1b2c3", .{ .working = ago(1) }, .{ .label = "Parent" });
    const middle = session("b4n8wd", .{ .stopped = .{ .since = test_now_s - 3, .cause = .stop } }, .{ .label = "Middle", .creator = parent.reference, .descendant_count = 1 });
    const leaf = session("k7m2qx", .{ .working = ago(2) }, .{ .label = "Leaf", .creator = middle.reference });
    var archived = middle;
    archived.archive_state = .archived;
    archived.archive_seq = 10;
    var parent_with_middle = parent;
    parent_with_middle.descendant_count = 2;

    const rows = try std.testing.allocator.alloc(Listed, max_rows);
    defer std.testing.allocator.free(rows);
    rows[0] = parent;
    rows[1] = leaf;
    for (rows[2..], 0..) |*row, i| {
        var ref: Reference = undefined;
        _ = try std.fmt.bufPrint(&ref, "r{d:0>5}", .{i});
        row.* = session(&ref, .{ .approval = ago(10 + i) }, .{});
    }
    for ([_]usize{ 2, max_rows }) |count| for ([_]Action{ .bulk_stop, .bulk_archive }) |action| {
        errdefer std.debug.print("{d} active chats, {s}\n", .{ count + 1, @tagName(action) });
        var state = try opened(rows[0..count]);
        defer testRelease(&state);
        const read = try expectArchivedHead(try step(&state, .{ .clicked = .{ .target = .archived } }));
        _ = try step(&state, .{ .archived = .{ .read = read, .page = .{
            .since = testToken(2),
            .rows = &.{archived},
            .first = 10,
            .last = 10,
            .more_above = false,
            .more_below = false,
        } } });
        try expectOrder(&state, &.{"Middle"});
        _ = try step(&state, .{ .clicked = .{ .target = .sessions } });
        _ = try refresh(&state, .changed, testToken(3), &.{ parent_with_middle, middle });
        if (count == 2) try expectOrder(&state, &.{ "Parent", "Middle", "Leaf" });
        _ = try press(&state, .next);
        _ = try press(&state, .collapse_tree);
        _ = try press(&state, .toggle_row);
        try std.testing.expect(state.marked(parent.reference) and !state.marked(leaf.reference));
        if (count == max_rows) {
            try std.testing.expectEqual(0, lineOfReference(&state, parent.reference));
            try std.testing.expectEqual(1, lineOfReference(&state, leaf.reference));
            try expectFoldedRequests(&state, action, if (action == .bulk_stop) &.{parent.reference} else &.{ middle.reference, parent.reference });
        } else {
            try expectOrder(&state, &.{"Parent"});
            try expectFoldedRequests(&state, action, if (action == .bulk_stop) &.{ leaf.reference, parent.reference } else &.{ leaf.reference, middle.reference, parent.reference });
        }
    };
}

test "SUI-138 folded actions spare creator cycle peers across the active window limit" {
    const rows = try std.testing.allocator.alloc(Listed, max_rows + 1);
    defer std.testing.allocator.free(rows);
    try fillRoster(rows);
    const parent = rows[0].reference;
    const child = rows[1].reference;
    const missing = rows[max_rows].reference;
    rows[0] = session(&parent, .{ .working = ago(1) }, .{ .creator = missing, .descendant_count = 2 });
    rows[1] = session(&child, .{ .working = ago(2) }, .{ .creator = parent, .descendant_count = 2 });
    rows[max_rows].creator = child;
    for ([_]Action{ .bulk_stop, .bulk_archive }) |action| {
        var state = try opened(rows);
        defer testRelease(&state);
        try std.testing.expect(state.find(missing) == null);
        state.cursor.selected = .{ .session = parent };
        _ = try press(&state, .collapse_tree);
        _ = try press(&state, .toggle_row);
        try expectFoldedRequests(&state, action, &.{parent});
    }
}

fn expectFoldedRequests(state: *State, action: Action, expected: []const Reference) !void {
    var effects = try press(state, action);
    for (expected) |ref| {
        var issued: Effects = .{};
        for (effects.slice()) |effect| if (effect == .stop or effect == .archive) {
            issued.add(effect);
        };
        if (action == .bulk_stop) {
            const origin = try expectCommand(.stop, ref, issued);
            effects = try step(state, .{ .mutation = .{ .origin = origin, .outcome = .completed } });
        } else {
            const request: ArchiveRequest = .{ .reference = ref };
            const origin = try expectCommand(.archive, request, issued);
            effects = try step(state, .{ .mutation = .{ .origin = origin, .outcome = .completed } });
        }
    }
    try std.testing.expect(!hasEffect(effects, .stop) and !hasEffect(effects, .archive));
    try std.testing.expect(!state.hasMarks());
}

test "SUI-138 Archived membership follows whichever Host read is newer, the window's or the walk's" {
    const archived_row = struct {
        fn of(ref: *const [6]u8, seq: u64) Listed {
            return session(ref, .{ .stopped = .{ .since = test_now_s - 60, .cause = .stop } }, .{ .label = "archived", .archive_state = .archived, .archive_seq = seq });
        }
    }.of;
    {
        const target = "b4n8wd".*;
        var state = try opened(&.{session(&target, .{ .approval = ago(1800) }, .{ .turn = 7, .first_action = 42 })});
        defer testRelease(&state);
        try std.testing.expect(hasEffect(try tickPast(&state, state.now_ms + list_interval_ms), .list));
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{session(&target, .{ .approval = ago(1800) }, .{ .read_version = testToken(10), .turn = 7, .first_action = 42 })}, .answer = null } } });
        var effects: Effects = .{};
        try changeArchiveView(&state, .archived, &effects);
        const read = effects.slice()[0].read_archived;
        _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(11), .rows = &.{archived_row(&target, 42)}, .first = 42, .last = 42, .more_above = false, .more_below = false } } });
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{}, .answer = .{ .delta = .changed, .since = testToken(10) } } } });
        const row = state.find(target).?;
        try std.testing.expectEqual(ArchiveState.archived, row.archive_state);
        try std.testing.expectEqual(@as(?u64, 42), row.archive_seq);
        try std.testing.expectEqual(@as(usize, 1), state.order.items.len);
    }
    {
        const target = "z00000".*;
        const other = "x00000".*;
        var state = try opened(&.{});
        defer testRelease(&state);
        try std.testing.expect(hasEffect(try tickPast(&state, state.now_ms + list_interval_ms), .list));
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{session("a00000", .{ .idle = ago(1) }, .{ .read_version = testToken(10) })}, .answer = null } } });
        var effects: Effects = .{};
        try changeArchiveView(&state, .archived, &effects);
        const read = effects.slice()[0].read_archived;
        _ = try step(&state, .{ .archived = .{ .read = read, .page = .{ .since = testToken(10), .rows = &.{ archived_row(&target, 42), archived_row(&other, 41) }, .first = 42, .last = 41, .more_above = false, .more_below = false } } });
        try std.testing.expectEqual(@as(usize, 2), state.order.items.len);
        _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{session(&target, .{ .idle = ago(1) }, .{ .read_version = testToken(11) })}, .answer = .{ .delta = .changed, .since = testToken(10) } } } });
        try std.testing.expectEqual(ArchiveState.active, state.find(target).?.archive_state);
        try std.testing.expectEqual(@as(?u64, null), state.find(target).?.archive_seq);
        try std.testing.expectEqual(ArchiveState.archived, state.find(other).?.archive_state);
        try std.testing.expectEqual(@as(?u64, 41), state.find(other).?.archive_seq);
        try std.testing.expectEqual(@as(usize, 1), state.order.items.len);
    }
}

test "holds refuse every intent that reaches the Host, an Upgrade saying why, and let the chat's own intents through" {
    const Tag = std.meta.Tag(ConversationInput);
    for (std.enums.values(Tag)) |intent| for (std.enums.values(session_upgrade.Phase)) |upgrade| for (0..8) |bits| {
        const holds: IntentHolds = .{
            .opening = bits & 1 != 0,
            .prospective = bits & 2 != 0,
            .host_held = bits & 4 != 0,
            .upgrade = upgrade,
        };
        errdefer std.debug.print("intent={s} holds={any}\n", .{ @tagName(intent), holds });
        const host_intent = switch (intent) {
            .stop, .stop_action, .archive, .unarchive, .pin => true,
            else => false,
        };
        const want: HeldAdmission = if (!host_intent)
            .forward
        else if (intent == .stop and holds.opening)
            .{ .said = .{ .words = "Session is opening." } }
        else if (intent == .archive and (holds.opening or holds.prospective))
            .{ .said = .{ .words = "Archive is available once the Session opens." } }
        else if (holds.prospective or holds.host_held)
            .refused
        else if (upgrade != .active)
            .{ .said = session_upgrade.refusal(upgrade) }
        else
            .forward;
        try std.testing.expectEqualDeep(want, admitIntent(intent, holds));
    };
}

test "a chat change whose Host call ends with no answer reads as refused with its own code" {
    for ([_]struct { Mutation, []const u8 }{
        .{ .stop, "stop_request_failed" },
        .{ .stop_action, "stop_request_failed" },
        .{ .pin, "pin_request_failed" },
        .{ .archive, "archive_request_failed" },
    }) |case| try std.testing.expectEqualStrings(case[1], unanswered(case[0]));
}

test "with notifications off, shown records are cleared and unsent ones forgotten; with them on, unsettled ones are sent" {
    const ref = "b4n8wd".*;
    const working = session(&ref, .{ .working = ago(0) }, .{ .label = "Busy", .turn = 1 });
    const idle = session(&ref, .{ .idle = ago(0) }, .{ .label = "Busy" });
    var records: [8]StatusRecord = undefined;
    const Case = struct { work: bool, shown: bool, left: bool, notifies: bool, expected: State.StatusWork };
    for ([_]Case{
        .{ .work = false, .shown = false, .left = false, .notifies = true, .expected = .none },
        .{ .work = false, .shown = false, .left = false, .notifies = false, .expected = .none },
        .{ .work = true, .shown = false, .left = false, .notifies = true, .expected = .send },
        .{ .work = true, .shown = false, .left = false, .notifies = false, .expected = .forget },
        .{ .work = true, .shown = true, .left = false, .notifies = true, .expected = .send },
        .{ .work = true, .shown = true, .left = false, .notifies = false, .expected = .clear },
        .{ .work = true, .shown = true, .left = true, .notifies = false, .expected = .none },
        .{ .work = true, .shown = false, .left = true, .notifies = true, .expected = .none },
    }) |case| {
        errdefer std.debug.print("case {any}\n", .{case});
        var state = try opened(&.{if (case.work) working else idle});
        defer testRelease(&state);
        if (case.shown) _ = sentRecords(&state, &records);
        if (case.left) _ = try step(&state, .leave);
        try std.testing.expectEqual(case.expected, state.statusWork(case.notifies));
    }
}

test "a relaunch reopens the new-chat composer only when it was open" {
    for ([_]bool{ false, true }) |open| {
        var state = try opened(&.{});
        defer testRelease(&state);
        const effects = try step(&state, .{ .relaunched = .{ .composer_open = open } });
        try expectEffects(if (open) &.{.{ .compose = null }} else &.{}, effects);
    }
}

test "a kept new-chat prospect wins over the saved defaults until a composer takes it or its empty draft leaves" {
    const provider = connection.Name.parse("loopback").?;
    const unpicked: Default = .{ .provider = provider, .model = .{} };
    const picked: Default = .{ .provider = provider, .model = try Bounded(model_capability.max_model_bytes).from("loopback-model") };
    const chosen = Default.of("openai", "gpt-6-sol");
    const Way = enum { new_chat, model_pending, model_picked, relaunched };
    const left_empty: ProspectChange = .{ .left = .{ .empty = true } };
    const left_typed: ProspectChange = .{ .left = .{ .empty = false } };
    const Case = struct { changes: []const ProspectChange, kept: bool, dropped: bool = false };
    for ([_]Case{
        .{ .changes = &.{}, .kept = false },
        .{ .changes = &.{.kept}, .kept = true },
        .{ .changes = &.{ .kept, .taken }, .kept = false },
        .{ .changes = &.{ .kept, left_typed }, .kept = true },
        .{ .changes = &.{ .kept, left_empty }, .kept = false, .dropped = true },
        .{ .changes = &.{left_empty}, .kept = false },
        .{ .changes = &.{ .kept, .taken, left_empty }, .kept = false },
        .{ .changes = &.{ .kept, .taken, .kept }, .kept = true },
    }) |case| for (std.enums.values(Way)) |way| {
        errdefer std.debug.print("changes {any}, way {t}\n", .{ case.changes, way });
        var state = try opened(&.{});
        defer testRelease(&state);
        var dropped = false;
        for (case.changes) |change| for ((try step(&state, .{ .prospect = change })).slice()) |effect| {
            try std.testing.expect(effect == .drop_prospect);
            dropped = true;
        };
        try std.testing.expectEqual(case.dropped, dropped);
        const fresh: Effect, const effects = switch (way) {
            .new_chat => fresh: {
                state.default = chosen;
                break :fresh .{ .{ .compose = chosen }, try submit(&state) };
            },
            .model_pending => fresh: {
                state.default = unpicked;
                break :fresh .{ .{ .choose_startup_model = provider }, try step(&state, .{ .launch_start = .defaults }) };
            },
            .model_picked => fresh: {
                state.default = unpicked;
                break :fresh .{ .{ .compose = picked }, try step(&state, .{ .startup_model_picked = picked }) };
            },
            .relaunched => .{ .{ .compose = null }, try step(&state, .{ .relaunched = .{ .composer_open = true } }) },
        };
        try expectEffects(if (case.kept) &.{.compose_kept} else &.{fresh}, effects);
    };
}

test "sidebar current row follows the displayed chat while keyboard focus follows the cursor" {
    var state = try opened(&.{
        session("aaaaaa", .{ .idle = ago(1) }, .{ .label = "One" }),
        session("bbbbbb", .{ .idle = ago(2) }, .{ .label = "Two" }),
    });
    defer testRelease(&state);
    _ = try step(&state, .{ .conversation = "bbbbbb".* });
    state.cursor.selected = .{ .session = "bbbbbb".* };
    var frame: Laid = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days };
    for ([_]?Origin{ .{ .chat = "aaaaaa".* }, .prospect, null }) |held| {
        frame.held_origin = held;
        _ = try step(&state, .{ .layout = frame });
        const destination = lineOfReference(&state, "bbbbbb".*).?;
        const kept: ?usize = if (held == null) destination else if (held.? == .prospect) null else lineOfReference(&state, "aaaaaa".*).?;
        try std.testing.expectEqual(kept, Lines.highlighted(&state, false));
        try std.testing.expectEqual(destination, Lines.highlighted(&state, true).?);
    }
}

test "sidebar dates keep family counts, headings, focus and visible positions together" {
    var state = try opened(&.{
        session("a1b2c3", .{ .finished = ago(90000) }, .{ .label = "Root", .subtree_state_change_at = test_now_s - 120, .descendant_count = 1 }),
        session("b4n8wd", .{ .finished = ago(120) }, .{ .label = "Child", .creator = "a1b2c3".* }),
        session("c3d4e5", .{ .finished = ago(86400) }, .{ .label = "Second" }),
        session("d4e5f6", .{ .finished = ago(604800) }, .{ .label = "Third" }),
        session("e5f6g7", .{ .finished = ago(864000) }, .{ .label = "Fourth" }),
    });
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var frame: Laid = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days };
    _ = try step(&state, .{ .layout = frame });
    state.cursor.selected = .{ .session = "a1b2c3".* };
    try std.testing.expectEqual(@as(usize, 8), Lines.count(&state));
    for ([_][]const u8{ "Today", "Yesterday", "Previous 7 days", "Earlier" }, 0..) |name, i| {
        const header = (try Lines.at(alloc, &state, 2 * i, 34, .{}, 0)).?;
        try std.testing.expect(header.date and header.heading and header.target == null);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, " {s}", .{name}), std.mem.trimEnd(u8, try segmentText(alloc, header.segments), " "));
        const chat = (try Lines.at(alloc, &state, 2 * i + 1, 34, .{}, 0)).?;
        try std.testing.expectEqual(2 * i + 1, lineOfReference(&state, chat.target.?.open).?);
        try std.testing.expectEqual(4 - i, Lines.sessionsFrom(&state, 2 * i));
        try std.testing.expectEqual(4 - i, Lines.sessionsFrom(&state, 2 * i + 1));
        try std.testing.expectEqual(Overflow.counted, edgeOverflow(&state, .below, @intCast(Lines.sessionsFrom(&state, 2 * i + 1))));
    }
    const unfocused = (try Lines.at(alloc, &state, 1, 34, .{}, 0)).?;
    try std.testing.expectEqualStrings("Root                     ▸ 1", std.mem.trim(u8, try segmentText(alloc, unfocused.segments), " "));
    frame.list_focused = true;
    _ = try step(&state, .{ .layout = frame });
    const focused = (try Lines.at(alloc, &state, 1, 39, .{}, 0)).?;
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, try segmentText(alloc, focused.segments), " "), "2m"));
    try foldSelected(std.testing.allocator, &state, false);
    try arrange(&state);
    try std.testing.expectEqual(@as(usize, 2), lineOfReference(&state, "b4n8wd".*).?);
    try std.testing.expectEqual(@as(usize, 4), lineOfReference(&state, "c3d4e5".*).?);
    try foldSelected(std.testing.allocator, &state, true);
    _ = try step(&state, .{ .input = .{ .key = .{ .action = .select_next } } });
    try std.testing.expectEqual(@as(usize, 3), selectedLine(&state).?);
    _ = try step(&state, .{ .layout = .{ .size = frame.size } });
    try std.testing.expectEqual(@as(usize, 4), Lines.count(&state));
}

test "sidebar stationary disclosure survives focus between press and release" {
    const parent = session("a1b2c3", .{ .finished = ago(10) }, .{ .label = "Project timeline review", .descendant_count = 19 });
    const child = session("b4n8wd", .{ .finished = ago(5) }, .{ .label = "Child", .creator = parent.reference });
    var state = try opened(&.{ parent, child });
    defer testRelease(&state);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var frame: Laid = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days };
    _ = try step(&state, .{ .layout = frame });
    state.cursor.selected = .{ .session = parent.reference };
    for ([_]u16{ 24, 34, 38, 39, 40, 64 }) |width| {
        const initial = (try Lines.at(a, &state, 1, width, .{}, 0)).?;
        const cell = initial.regions[0].start;
        for ([_]bool{ true, false, true, false }) |focused| {
            const before = (try Lines.at(a, &state, 1, width, .{}, 0)).?;
            const region = before.regions[0];
            try std.testing.expectEqual(cell, region.start);
            try expectEffects(&.{}, try step(&state, .{ .clicked = .{ .target = region.target } }));
            frame.list_focused = focused;
            _ = try step(&state, .{ .layout = frame });
            const after = (try Lines.at(a, &state, 1, width, .{}, 0)).?;
            try std.testing.expectEqual(region, after.regions[0]);
            try expectEffects(&.{}, try step(&state, .{ .pointer = .{ .phase = .released, .over = after.regions[0].target } }));
            try expectOrder(&state, if (focused) &.{ "Project timeline review", "Child" } else &.{"Project timeline review"});
        }
    }
}

test "sidebar age column opens at 39 cells without moving the title or count" {
    const name = "Project timeline review";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u64{ 9, 10, 99, 100, 999 }, [_]u64{ 10, 60, 600, 3600, 8640000 }, [_][]const u8{ "now", "1m", "10m", "1h", "100d" }) |count, seconds, age| {
        const parent = session("a1b2c3", .{ .finished = ago(seconds) }, .{ .label = name, .descendant_count = count });
        const sibling = session("b4n8wd", .{ .finished = ago(9000000) }, .{ .label = "Release notes" });
        var state = try opened(&.{ parent, sibling });
        defer testRelease(&state);
        _ = try step(&state, .{ .layout = .{ .size = .{ .width = 44, .height = 24 }, .sidebar = test_sidebar_days, .list_focused = true } });
        state.cursor.selected = .{ .session = parent.reference };
        const line = lineOfReference(&state, parent.reference).?;
        for ([_]u16{ 34, 38, 39, 40 }, [_]u16{ 28, 28, 28, 29 }) |width, column| {
            const row = (try Lines.at(a, &state, line, width, .{}, 0)).?;
            const text = try segmentText(a, row.segments);
            const badge = try std.fmt.allocPrint(a, "▸ {d}", .{count});
            try std.testing.expect(std.mem.startsWith(u8, text, "   " ++ name));
            try std.testing.expect(std.mem.startsWith(u8, text[column..], badge));
            try std.testing.expectEqual(column, row.regions[0].start);
            try std.testing.expectEqual(width >= 39, std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " "), age));
        }
        _ = try press(&state, .select_next);
        const previous = (try Lines.at(a, &state, line, 39, .{}, 0)).?;
        try std.testing.expectEqual(28, previous.regions[0].start);
        try std.testing.expect(!std.mem.endsWith(u8, std.mem.trimEnd(u8, try segmentText(a, previous.segments), " "), age));
    }
}

test "sidebar archived leaves use the same age threshold and have no disclosure" {
    const archived = session("w00010", .{ .finished = ago(120) }, .{ .archive_state = .archived, .archive_seq = 10, .label = "Past work" });
    var state = try opened(&.{});
    defer testRelease(&state);
    _ = try step(&state, .{ .layout = .{ .size = .{ .width = 44, .height = 24 }, .sidebar = test_sidebar_days, .list_focused = true } });
    var effects: Effects = .{};
    try changeArchiveView(&state, .archived, &effects);
    try serveWindow(&state, &.{archived}, effects);
    state.cursor.selected = .{ .session = archived.reference };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 38, 39 }) |width| {
        const row = (try Lines.at(arena.allocator(), &state, lineOfReference(&state, archived.reference).?, width, .{}, 0)).?;
        const text = try segmentText(arena.allocator(), row.segments);
        try std.testing.expectEqual(0, row.regions.len);
        try std.testing.expectEqual(width == 39, std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " "), "2m"));
    }
}

test "sidebar name fitting preserves short qualifiers and whole words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "Review Terminal input · Standards", "Review Terminal display · Standards", "Rui TUI responsiveness next steps", "Résumé 👩‍💻 é" }, [_][]const u8{ "…Terminal input · Standards", "…Terminal display · Standards", "Rui TUI responsiveness next…", "Résumé 👩‍💻 é" }) |name, expected| {
        var built: Spans = .of(alloc, .{}, 30);
        built.begin();
        _ = try sidebarName(&built, 0, name, 30, .{});
        try std.testing.expectEqualStrings(expected, try segmentText(alloc, try segmentsOf(alloc, try built.finish(), 0, .{})));
        for (0..30) |width| {
            built.begin();
            try std.testing.expect(try sidebarName(&built, 0, name, width, .{}) <= width);
        }
    }
}

test "sidebar held arrivals start new date runs without moving existing rows" {
    var state = try opened(&.{
        session("a1b2c3", .{ .finished = ago(700000) }, .{ .label = "Pin", .pin_order = 1 }),
        session("b4n8wd", .{ .finished = ago(800000) }, .{ .label = "Old", .descendant_count = 1 }),
    });
    defer testRelease(&state);
    _ = try step(&state, .{ .layout = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days } });
    try foldRow(std.testing.allocator, &state, .{ .reference = "b4n8wd".*, .folded = false });
    _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = true } });
    const child = session("c3d4e5", .{ .finished = ago(1) }, .{ .label = "Child", .creator = "b4n8wd".* });
    _ = try refresh(&state, .changed, testToken(2), &.{child});
    for ([_]*const Reference{ "d4e5f6", "e5f6g7", "f6g7h8", "g7h8j9" }, [_]u64{ 60, 86400, 180000, 700000 }, 0..) |ref, age, i| {
        const root = session(ref, .{ .finished = ago(age) }, .{ .label = Headings.labels[i] });
        _ = try refresh(&state, .changed, testToken(3 + i), &.{root});
        try std.testing.expectEqual(i, Lines.kind(&state, 4 + 2 * i).?.heading);
        try std.testing.expectEqual(5 + 2 * i, lineOfReference(&state, ref.*).?);
        try std.testing.expectEqual(@as(usize, 2), lineOfReference(&state, "b4n8wd".*).?);
    }
    try std.testing.expectEqual(@as(usize, 0), Lines.kind(&state, 0).?.row);
    try std.testing.expectEqual(@as(usize, 3), Lines.kind(&state, 1).?.heading);
    try std.testing.expectEqual(@as(usize, 3), lineOfReference(&state, child.reference).?);
    _ = try step(&state, .{ .list_presence = .{ .at_ms = state.now_ms, .pointer_over = false } });
    try expectOrder(&state, &.{ "Pin", "Today", "Yesterday", "Previous 7 days", "Earlier", "Old", "Child" });
    try std.testing.expectEqual(@as(usize, 11), Lines.count(&state));
    for (0..4) |i| try std.testing.expectEqual(i, Lines.kind(&state, 1 + 2 * i).?.heading);
}

test "sidebar holds date boundaries with the cursor and leaves pins above them" {
    var state = try opened(&.{
        session("a1b2c3", .{ .finished = ago(700000) }, .{ .label = "Pinned", .pin_order = 3 }),
        session("b4n8wd", .{ .finished = ago(120) }, .{ .label = "Today row" }),
        session("c3d4e5", .{ .finished = ago(86400) }, .{ .label = "Yesterday row" }),
    });
    defer testRelease(&state);
    _ = try step(&state, .{ .layout = .{ .size = .{ .width = 38, .height = 24 }, .sidebar = test_sidebar_days } });
    try std.testing.expectEqual(@as(usize, 0), lineOfReference(&state, "a1b2c3".*).?);
    try std.testing.expectEqual(@as(usize, 4), lineOfReference(&state, "c3d4e5".*).?);
    state.pointer_over = true;
    state.rows.items[state.order.items[2]].subtree_state_change_at = test_now_s;
    try arrange(&state);
    try std.testing.expectEqual(@as(usize, 4), lineOfReference(&state, "c3d4e5".*).?);
    state.pointer_over = false;
    try releaseOrder(&state);
    try std.testing.expectEqual(@as(usize, 2), lineOfReference(&state, "c3d4e5".*).?);
    try std.testing.expectEqual(@as(usize, 4), Lines.count(&state));
}

test "multi-select toggles independent rows, adjusts a range and clears on Escape and publication" {
    var state = try opened(&mixed);
    defer testRelease(&state);
    const one = state.ordered_refs.items[0];
    const two = state.ordered_refs.items[1];
    const three = state.ordered_refs.items[2];
    state.cursor.selected = .{ .session = one };
    _ = try press(&state, .toggle_row);
    _ = try press(&state, .next);
    try std.testing.expect(state.marked(one) and !state.marked(two));
    _ = try press(&state, .select_next);
    try std.testing.expect(state.marked(one) and state.marked(two) and state.marked(three));
    _ = try press(&state, .select_previous);
    try std.testing.expect(state.marked(one) and state.marked(two) and !state.marked(three));
    _ = try press(&state, .clear);
    try std.testing.expect(!state.hasMarks());
    _ = try press(&state, .toggle_row);
    const effects = try clickRow(&state, three);
    try std.testing.expect(state.hasMarks());
    try std.testing.expectEqualDeep(Opening.Destination{ .reference = three }, effects.slice()[0].open);
    _ = try step(&state, .{ .layout = .{ .size = state.size, .publishing_chat = true } });
    try std.testing.expect(state.hasMarks() and !state.showsMarks());
    _ = try step(&state, .{ .layout = .{ .size = state.size } });
    try std.testing.expect(state.showsMarks());
    publishChat(&state, three);
    try std.testing.expect(!state.hasMarks());
}

fn drawnRange(arena: Allocator, state: *const State, end: Reference) !Event {
    const order = (try state.drawnMarkOrder(arena)).?;
    return .{ .clicked = .{ .target = .{ .mark = .{ .reference = end, .range = order } } } };
}

test "multi-select checks the whole drawn interval in either direction before replacing a range" {
    const a = session("a1b2c3", .{ .finished = ago(1) }, .{ .pin_order = 4 });
    const c = session("c3d4e5", .{ .finished = ago(3) }, .{ .pin_order = 2 });
    for ([_]bool{ false, true }) |reverse| for ([_]bool{ false, true }) |replace| {
        var b = session("b2c3d4", .{ .finished = ago(2) }, .{ .pin_order = 3 });
        var d = session("d4e5f6", .{ .finished = ago(4) }, .{ .pin_order = 1 });
        var state = try opened(&.{ a, b, c, d });
        defer testRelease(&state);
        const anchor = if (reverse) c.reference else a.reference;
        const end = if (reverse) a.reference else c.reference;
        state.cursor.selected = .{ .session = anchor };
        _ = try press(&state, .toggle_row);
        _ = try press(&state, if (reverse) .select_previous else .select_next);
        try expectSelected(&state, &b.reference);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const click = try drawnRange(arena.allocator(), &state, end);
        if (replace) {
            std.mem.swap(?u64, &b.pin_order, &d.pin_order);
            _ = try refresh(&state, .changed, testToken(2), &.{ b, d });
        }
        _ = try step(&state, click);
        try std.testing.expect(state.marked(anchor) and state.marked(b.reference) and !state.marked(d.reference));
        try std.testing.expectEqual(!replace, state.marked(end));
        try expectSelected(&state, if (replace) &b.reference else &end);
    };
}

test "multi-select refuses a missing or folded range member without redirecting to its ancestor" {
    const root = session("a1b2c3", .{ .finished = ago(1) }, .{ .descendant_count = 1 });
    const child = session("b2c3d4", .{ .finished = ago(2) }, .{ .creator = root.reference });
    const other = session("c3d4e5", .{ .finished = ago(3) }, .{});
    const Member = enum { anchor, interior, end };
    for (std.enums.values(Member)) |member| for ([_]bool{ false, true }) |fold| {
        var state = try opened(&.{ root, child, other });
        defer testRelease(&state);
        const anchor = if (member == .anchor) child.reference else root.reference;
        const end = if (member == .end) child.reference else other.reference;
        state.cursor.selected = .{ .session = anchor };
        _ = try press(&state, .toggle_row);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const click = try drawnRange(arena.allocator(), &state, end);
        if (fold) {
            try foldRow(std.testing.allocator, &state, .{ .reference = root.reference, .folded = true });
        } else _ = try refresh(&state, .full, testToken(2), &.{ root, other });
        const before = state.selection();
        _ = try step(&state, click);
        try std.testing.expectEqual(before, state.selection());
        try std.testing.expectEqual(member != .anchor, state.marked(root.reference));
        try std.testing.expect(!state.marked(child.reference) and !state.marked(other.reference));
    };
}

test "multi-select reaches an offscreen range anchor across a full chat window" {
    const rows = try std.testing.allocator.alloc(Listed, max_rows);
    defer std.testing.allocator.free(rows);
    try fillRoster(rows);
    var state = try opened(rows);
    defer testRelease(&state);
    state.cursor.selected = .{ .session = rows[0].reference };
    _ = try press(&state, .toggle_row);
    const last = rows[rows.len - 1].reference;
    state.cursor.selected = .{ .session = last };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try step(&state, try drawnRange(arena.allocator(), &state, last));
    for (rows) |row| try std.testing.expect(state.marked(row.reference));
}

test "multi-select pin clicks keep the drawn direction while the key follows the refreshed selection" {
    for ([_]bool{ false, true }) |pinned| for ([_]bool{ false, true }) |changed| {
        var row = session("c00001", .{ .finished = ago(2) }, .{ .pin_order = if (pinned) 7 else null });
        var state = try opened(&.{row});
        defer testRelease(&state);
        _ = try step(&state, .{ .clicked = .{ .target = .{ .mark = .{ .reference = row.reference } } } });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const line = try selectionControls(arena.allocator(), &state, 60, .{});
        const label = if (pinned) "P Unpin" else "P Pin";
        try std.testing.expect(std.mem.indexOf(u8, try segmentText(arena.allocator(), line.segments), label) != null);
        const click: Event = .{ .clicked = .{ .target = line.regions[1].target } };
        if (changed) row.pin_order = if (pinned) null else 7;
        _ = try refresh(&state, .changed, testToken(2), &.{row});
        const effects = try step(&state, click);
        if (changed) {
            try expectEffects(&.{}, effects);
            _ = try expectCommand(.pin, .{ .reference = row.reference, .pinned = pinned }, try press(&state, .bulk_pin));
        } else {
            _ = try expectCommand(.pin, .{ .reference = row.reference, .pinned = !pinned }, effects);
        }
    };
}

test "multi-select mixed pin skips pinned rows and a rejected request keeps only its target" {
    var rows = mixed[0..3].*;
    rows[0].pin_order = 9;
    var state = try opened(&rows);
    defer testRelease(&state);
    for (rows) |row| _ = try step(&state, .{ .clicked = .{ .target = .{ .mark = .{ .reference = row.reference } } } });
    try std.testing.expectEqual(.pin, state.pinOperation());
    const first = (try press(&state, .bulk_pin)).slice()[0].pin;
    try std.testing.expect(first.target.pinned and !std.meta.eql(first.target.reference, rows[0].reference));
    const next = try step(&state, .{ .mutation = .{ .origin = first.origin, .outcome = .{ .failed = "denied" } } });
    const second = for (next.slice()) |effect| {
        if (effect == .pin) break effect.pin;
    } else return error.MissingPin;
    try std.testing.expect(second.target.pinned and !std.meta.eql(second.target.reference, rows[0].reference));
    _ = try step(&state, .{ .mutation = .{ .origin = second.origin, .outcome = .completed } });
    try std.testing.expect(state.marked(first.target.reference) and !state.marked(second.target.reference) and !state.marked(rows[0].reference));
    try std.testing.expect(state.noticeShown() != null);
}

fn holdRow(state: *State, ref: Reference, over: Click) !void {
    _ = try step(state, .{ .clicked = .{ .target = .{ .open = ref } } });
    _ = try step(state, .{ .pointer = .{ .phase = .held, .over = over } });
}

fn dropOn(state: *State, over: Click) !Effects {
    return step(state, .{ .pointer = .{ .phase = .released, .over = over } });
}

test "archive scope follows marked roots and folded visual ancestry across keys footer and drag" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 3 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference, .descendant_count = 1 });
    const leaf = session("c3d4e5", .{ .working = ago(1) }, .{ .creator = child.reference });
    const pin = session("d4e5f6", .{ .finished = ago(1) }, .{ .creator = root.reference, .pin_order = 3 });
    const Via = enum { key, footer, marked, unmarked };
    for (std.enums.values(Via)) |via| for ([_]bool{ true, false }) |folded| {
        var state = try opened(&.{ root, child, leaf, pin });
        defer testRelease(&state);
        state.cursor.selected = .{ .session = pin.reference };
        _ = try press(&state, .toggle_row);
        state.cursor.selected = .{ .session = root.reference };
        if (folded) _ = try press(&state, .collapse_tree);
        if (via != .unmarked) _ = try press(&state, .toggle_row);
        var effects = switch (via) {
            .key => try press(&state, .bulk_archive),
            .footer => try step(&state, .{ .clicked = .{ .target = .{ .bulk = .archive } } }),
            .marked, .unmarked => blk: {
                try holdRow(&state, root.reference, .archived);
                break :blk try dropOn(&state, .archived);
            },
        };
        var expected = [_]Reference{ leaf.reference, child.reference, root.reference };
        var path = expected[if (folded) @as(usize, 0) else 2..];
        var want_pin = via != .unmarked;
        while (true) {
            const request = for (effects.slice()) |effect| {
                if (effect == .archive) break effect.archive;
            } else break;
            try std.testing.expect(request.target.archived);
            if (std.meta.eql(pin.reference, request.target.reference)) {
                try std.testing.expect(want_pin);
                want_pin = false;
            } else {
                try std.testing.expect(path.len != 0);
                try std.testing.expectEqual(path[0], request.target.reference);
                path = path[1..];
            }
            effects = try step(&state, .{ .mutation = .{ .origin = request.origin, .outcome = .completed } });
        }
        try std.testing.expect(!want_pin and path.len == 0);
        try std.testing.expectEqual(via == .unmarked, state.marked(pin.reference));
        try std.testing.expect(!state.marked(root.reference));
    };
}

test "Escape preserves marks only while interrupting a pressed or dragged row" {
    const row = session("a1b2c3", .{ .finished = ago(3) }, .{});
    const Phase = enum { idle, pressed, dragging };
    for (std.enums.values(Phase)) |phase| {
        var state = try opened(&.{row});
        defer testRelease(&state);
        state.cursor.selected = .{ .session = row.reference };
        _ = try press(&state, .toggle_row);
        try std.testing.expect(state.marked(row.reference));
        switch (phase) {
            .idle => {},
            .pressed => _ = try step(&state, .{ .clicked = .{ .target = .{ .open = row.reference } } }),
            .dragging => try holdRow(&state, row.reference, .archived),
        }
        _ = try press(&state, .clear);
        try std.testing.expect(!state.carrying());
        try std.testing.expectEqual(phase != .idle, state.marked(row.reference));
    }
}

test "archive drag revalidates scope and admission and Escape leaves marks intact" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 1 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference });
    const late = session("c3d4e5", .{ .working = ago(1) }, .{ .creator = root.reference });
    const Change = enum { escape, new_child, pin, held, unknown, archiving, upgrade, capacity };
    for (std.enums.values(Change)) |change| {
        var state = try opened(&.{ root, child });
        defer testRelease(&state);
        state.cursor.selected = .{ .session = root.reference };
        _ = try press(&state, .collapse_tree);
        _ = try press(&state, .toggle_row);
        try holdRow(&state, root.reference, .archived);
        try std.testing.expectEqual(Click.archived, dropTarget(&state).?);
        switch (change) {
            .escape => _ = try press(&state, .clear),
            .new_child => _ = try refresh(&state, .changed, testToken(2), &.{late}),
            .pin, .archiving => {
                var changed = child;
                if (change == .pin) changed.pin_order = 3 else changed.archive_state = .archiving;
                _ = try refresh(&state, .changed, testToken(2), &.{changed});
            },
            .held, .unknown => {
                try std.testing.expect(state.request(.pin, child.reference) != null);
                if (change == .unknown) state.answer(0, .unknown, "handle");
            },
            .capacity => while (state.request_count < max_requests) {
                try std.testing.expect(state.request(.stop, late.reference) != null);
            },
            .upgrade => _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } }),
        }
        if (change != .new_child and change != .pin) try std.testing.expect(dropTarget(&state) == null);
        const effects = try dropOn(&state, .archived);
        for (effects.slice()) |effect| try std.testing.expect(effect != .archive and effect != .open);
        try std.testing.expect(state.marked(root.reference));
        if (change == .escape) {
            _ = try press(&state, .clear);
            try std.testing.expect(!state.hasMarks());
        }
    }
}

test "archive drag failure retries only its original branch without consuming a different marked retry" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 1 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference });
    const marked = session("c3d4e5", .{ .working = ago(1) }, .{});
    const late = session("d4e5f6", .{ .working = ago(0) }, .{ .creator = root.reference });
    var state = try opened(&.{ root, child, marked });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = root.reference };
    _ = try press(&state, .collapse_tree);
    state.cursor.selected = .{ .session = marked.reference };
    _ = try press(&state, .toggle_row);
    const selected = (try press(&state, .bulk_archive)).slice()[0].archive;
    _ = try step(&state, .{ .mutation = .{ .origin = selected.origin, .outcome = .{ .failed = "busy" } } });
    try holdRow(&state, root.reference, .archived);
    const first = (try dropOn(&state, .archived)).slice()[0].archive;
    try std.testing.expectEqual(child.reference, first.target.reference);
    const failed = try step(&state, .{ .mutation = .{ .origin = first.origin, .outcome = .{ .failed = "busy" } } });
    for (failed.slice()) |effect| try std.testing.expect(effect != .archive);
    _ = try refresh(&state, .changed, testToken(2), &.{late});
    try holdRow(&state, root.reference, .archived);
    var retry = try dropOn(&state, .archived);
    for ([_]Reference{ child.reference, root.reference }) |ref| {
        const request = for (retry.slice()) |effect| {
            if (effect == .archive) break effect.archive;
        } else return error.MissingArchive;
        try std.testing.expectEqual(ref, request.target.reference);
        retry = try step(&state, .{ .mutation = .{ .origin = request.origin, .outcome = .completed } });
    }
    for (retry.slice()) |effect| try std.testing.expect(effect != .archive);
    try std.testing.expect(state.marked(marked.reference));
    try std.testing.expectEqual(selected.target, (try press(&state, .bulk_archive)).slice()[0].archive.target);
}

test "restore key and drawn button target one archived chat and reject stale targets" {
    const a = session("aaaaaa", .{ .finished = ago(1) }, .{ .archive_state = .archived, .archive_seq = 2 });
    const b = session("bbbbbb", .{ .finished = ago(2) }, .{ .archive_state = .archived, .archive_seq = 1 });
    for ([_]bool{ true, false }) |keyboard| {
        var state = try opened(&.{});
        defer testRelease(&state);
        try serveWindow(&state, &.{ a, b }, try step(&state, .{ .clicked = .{ .target = .archived } }));
        state.cursor.selected = .{ .session = a.reference };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const line = try selectionControls(arena.allocator(), &state, 30, .{});
        try std.testing.expect(std.mem.indexOf(u8, try segmentText(arena.allocator(), line.segments), "R Restore") != null);
        const click: Event = .{ .clicked = .{ .target = line.regions[0].target } };
        state.cursor.selected = .{ .session = b.reference };
        try expectEffects(&.{}, try step(&state, click));
        state.cursor.selected = .{ .session = a.reference };
        const restored = if (keyboard) try press(&state, .restore) else try step(&state, click);
        _ = try expectCommand(.archive, .{ .reference = a.reference, .archived = false }, restored);
        try std.testing.expect(restoreTarget(&state) == null);
        try expectEffects(&.{}, try step(&state, click));
    }
}

test "multi-select folded archive includes unloaded descendants and excludes separate pins" {
    const total = max_rows + 1;
    const rows = try std.testing.allocator.alloc(Listed, total);
    defer std.testing.allocator.free(rows);
    for (rows, 0..) |*row, i| {
        var ref: Reference = undefined;
        _ = try std.fmt.bufPrint(&ref, "c{d:0>5}", .{i});
        row.* = session(&ref, .{ .finished = ago(10 + i) }, .{});
    }
    rows[0].descendant_count = 2;
    rows[1].creator = rows[0].reference;
    rows[1].pin_order = 3;
    rows[total - 1].creator = rows[0].reference;
    var state = try opened(&.{ rows[0], rows[1], rows[total - 1] });
    defer testRelease(&state);
    for ([_]usize{ 1, total - 1 }) |index| {
        state.cursor.selected = .{ .session = rows[index].reference };
        _ = try press(&state, .toggle_row);
    }
    state.cursor.selected = .{ .session = rows[0].reference };
    _ = try refresh(&state, .full, testToken(2), rows);
    try std.testing.expect(state.find(rows[total - 1].reference) == null);
    try std.testing.expect(state.marked(rows[total - 1].reference));
    _ = try press(&state, .collapse_tree);
    try std.testing.expect(!state.marked(rows[total - 1].reference));
    try std.testing.expect(state.marked(rows[1].reference));
    const unpin = (try press(&state, .bulk_pin)).slice()[0].pin;
    try std.testing.expect(!unpin.target.pinned and std.meta.eql(unpin.target.reference, rows[1].reference));
    const unpinned = try step(&state, .{ .mutation = .{ .origin = unpin.origin, .outcome = .completed } });
    for (unpinned.slice()) |effect| try std.testing.expect(effect != .pin);
    _ = try press(&state, .toggle_row);
    const child = (try press(&state, .bulk_archive)).slice()[0].archive;
    try std.testing.expectEqual(rows[total - 1].reference, child.target.reference);
    _ = try press(&state, .expand_tree);
    const reply = try step(&state, .{ .mutation = .{ .origin = child.origin, .outcome = .completed } });
    const parent = for (reply.slice()) |effect| {
        if (effect == .archive) break effect.archive;
    } else return error.MissingArchive;
    try std.testing.expectEqual(rows[0].reference, parent.target.reference);
    const last = try step(&state, .{ .mutation = .{ .origin = parent.origin, .outcome = .completed } });
    for (last.slice()) |effect| try std.testing.expect(effect != .archive);
    try std.testing.expect(!state.hasMarks());
}

test "multi-select retries only the failed path even after a stale range click and a new child" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 2 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference, .descendant_count = 1 });
    const leaf = session("c3d4e5", .{ .working = ago(1) }, .{ .creator = child.reference });
    const other = session("e5f6g7", .{ .finished = ago(10) }, .{});
    var state = try opened(&.{ root, child, leaf, other });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = leaf.reference };
    _ = try press(&state, .toggle_row);
    state.cursor.selected = .{ .session = root.reference };
    _ = try press(&state, .toggle_row);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const click = try drawnRange(arena.allocator(), &state, other.reference);
    _ = try press(&state, .collapse_tree);
    try std.testing.expect(!state.marked(leaf.reference) and state.marked(root.reference));
    const first = (try press(&state, .bulk_archive)).slice()[0].archive;
    try std.testing.expectEqual(leaf.reference, first.target.reference);
    const refused = try step(&state, .{ .mutation = .{ .origin = first.origin, .outcome = .{ .failed = "busy" } } });
    for (refused.slice()) |effect| try std.testing.expect(effect != .archive);
    try std.testing.expect(state.marked(root.reference) and state.noticeShown() != null);
    const late = session("d4e5f6", .{ .working = ago(0) }, .{ .creator = root.reference });
    _ = try refresh(&state, .changed, testToken(2), &.{late});
    _ = try step(&state, click);
    try std.testing.expect(state.marked(root.reference) and !state.marked(other.reference));
    var effects = try press(&state, .bulk_archive);
    for ([_]Reference{ leaf.reference, child.reference, root.reference }) |ref| {
        const request = for (effects.slice()) |effect| {
            if (effect == .archive) break effect.archive;
        } else return error.MissingArchive;
        try std.testing.expectEqual(ref, request.target.reference);
        effects = try step(&state, .{ .mutation = .{ .origin = request.origin, .outcome = .completed } });
    }
    for (effects.slice()) |effect| try std.testing.expect(effect != .archive);
    try std.testing.expect(!state.hasMarks());
}

test "multi-select removes an accepted stop from the selection even if it is still pending on exit" {
    const ref = "k7m2qx".*;
    var state = try opened(&.{session(&ref, .{ .working = ago(1) }, .{})});
    defer testRelease(&state);
    state.cursor.selected = .{ .session = ref };
    _ = try press(&state, .toggle_row);
    const origin = try expectCommand(.stop, ref, try press(&state, .bulk_stop));
    _ = try step(&state, .leave);
    _ = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .{ .accepted = "saved-stop" } } });
    try std.testing.expect(!state.hasMarks());
    var bytes: [max_departure_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writeDeparture(&state, null, &out);
    try std.testing.expectEqualStrings("rui: Stop for k7m2qx was accepted and is pending. Check with rui request inspect saved-stop\n", out.buffered());
}

test "multi-select stop on expanded parent targets just that chat and preserves later selection" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 1 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference });
    var state = try opened(&.{ root, child });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = root.reference };
    _ = try press(&state, .toggle_row);
    const origin = try expectCommand(.stop, root.reference, try press(&state, .bulk_stop));
    _ = try press(&state, .clear);
    _ = try press(&state, .toggle_row);
    const reply = try step(&state, .{ .mutation = .{ .origin = origin, .outcome = .completed } });
    for (reply.slice()) |effect| try std.testing.expect(effect != .stop);
    try std.testing.expect(state.marked(root.reference));
    _ = try press(&state, .collapse_tree);
    _ = try expectCommand(.stop, child.reference, try press(&state, .bulk_stop));
    _ = try step(&state, .leave);
    var bytes: [max_departure_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writeDeparture(&state, null, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "1 selected stop") != null);
}

test "multi-select retry after expanding no longer includes hidden targets" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 1 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference });
    var state = try opened(&.{ root, child });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = root.reference };
    _ = try press(&state, .toggle_row);
    _ = try press(&state, .collapse_tree);
    const first = (try press(&state, .bulk_archive)).slice()[0].archive;
    try std.testing.expectEqual(child.reference, first.target.reference);
    _ = try step(&state, .{ .mutation = .{ .origin = first.origin, .outcome = .{ .failed = "busy" } } });
    _ = try press(&state, .expand_tree);
    const second = (try press(&state, .bulk_archive)).slice()[0].archive;
    try std.testing.expectEqual(root.reference, second.target.reference);
    const reply = try step(&state, .{ .mutation = .{ .origin = second.origin, .outcome = .completed } });
    for (reply.slice()) |effect| try std.testing.expect(effect != .archive);
}

test "multi-select all pinned shows Unpin and compact controls retain distinct hit regions" {
    const root = session("a1b2c3", .{ .working = ago(3) }, .{ .pin_order = 9, .descendant_count = 1 });
    const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference });
    var state = try opened(&.{ root, child });
    defer testRelease(&state);
    state.cursor.selected = .{ .session = root.reference };
    _ = try press(&state, .collapse_tree);
    _ = try press(&state, .toggle_row);
    try std.testing.expectEqual(.unpin, state.pinOperation());
    for (0..48) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const line = try selectionControls(arena.allocator(), &state, @intCast(width), .{});
        try std.testing.expectEqual(@min(width, 3), line.regions.len);
        var last: u16 = 0;
        for (line.regions, 0..) |region, i| {
            try std.testing.expect(region.start >= last and region.end <= width and region.start < region.end);
            try std.testing.expectEqual(([_]Multi.Operation{ .archive, .unpin, .stop })[i], region.target.bulk);
            last = region.end;
        }
        if (width >= 24) {
            for (line.segments) |segment| {
                if (std.mem.eql(u8, segment.text, "Unpin")) break;
            } else return error.MissingUnpin;
        }
    }
    const pin = (try press(&state, .bulk_pin)).slice()[0].pin;
    try std.testing.expect(!pin.target.pinned and std.meta.eql(pin.target.reference, root.reference));
    const reply = try step(&state, .{ .mutation = .{ .origin = pin.origin, .outcome = .completed } });
    for (reply.slice()) |effect| try std.testing.expect(effect != .pin);
}

test "multi-select retry excludes newly pinned failed leaves and newly pinned branches" {
    for ([_]bool{ false, true }) |pin_parent| {
        const root = session("a1b2c3", .{ .working = ago(3) }, .{ .descendant_count = 2 });
        const child = session("b2c3d4", .{ .working = ago(2) }, .{ .creator = root.reference, .descendant_count = 1 });
        const leaf = session("c3d4e5", .{ .working = ago(1) }, .{ .creator = child.reference });
        var state = try opened(&.{ root, child, leaf });
        defer testRelease(&state);
        state.cursor.selected = .{ .session = root.reference };
        _ = try press(&state, .collapse_tree);
        _ = try press(&state, .toggle_row);
        const first = (try press(&state, .bulk_archive)).slice()[0].archive;
        try std.testing.expectEqual(leaf.reference, first.target.reference);
        _ = try step(&state, .{ .mutation = .{ .origin = first.origin, .outcome = .{ .failed = "busy" } } });
        var pinned = if (pin_parent) child else leaf;
        pinned.pin_order = 9;
        _ = try refresh(&state, .changed, testToken(2), &.{pinned});
        const retry = (try press(&state, .bulk_archive)).slice()[0].archive;
        try std.testing.expectEqual(if (pin_parent) root.reference else child.reference, retry.target.reference);
        var reply = try step(&state, .{ .mutation = .{ .origin = retry.origin, .outcome = .completed } });
        if (!pin_parent) {
            const last = for (reply.slice()) |effect| {
                if (effect == .archive) break effect.archive;
            } else return error.MissingArchive;
            try std.testing.expectEqual(root.reference, last.target.reference);
            reply = try step(&state, .{ .mutation = .{ .origin = last.origin, .outcome = .completed } });
        }
        for (reply.slice()) |effect| try std.testing.expect(effect != .archive);
        try std.testing.expect(!state.hasMarks());
    }
}

test "multi-select upgrade preserves unsent requests for departure and resumes after refresh" {
    const rows = [_]Listed{
        session("a1b2c3", .{ .working = ago(1) }, .{}),
        session("b2c3d4", .{ .working = ago(2) }, .{}),
    };
    for ([_]Action{ .bulk_archive, .bulk_pin, .bulk_stop }) |action| {
        var state = try opened(&rows);
        defer testRelease(&state);
        for (rows) |row| {
            state.cursor.selected = .{ .session = row.reference };
            _ = try press(&state, .toggle_row);
        }
        const first = (try press(&state, action)).slice()[0];
        const reply: Event = switch (first) {
            inline .archive, .pin, .stop => |issued| .{ .mutation = .{ .origin = issued.origin, .outcome = .completed } },
            else => return error.MissingAction,
        };
        _ = try step(&state, .{ .start_upgrade = .{ .switching = false, .busy = .{} } });
        try std.testing.expect(!hasEffect(try step(&state, reply), std.meta.activeTag(first)));
        const ended = try step(&state, .{ .upgrade = .{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 61, .patch = 1 }, .restarted = true } }, .outcome = .compatible } } });
        try std.testing.expect(!hasEffect(ended, std.meta.activeTag(first)));
        try std.testing.expect(state.holdsRequests());
        var bytes: [max_departure_bytes]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try writeDeparture(&state, null, &out);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "1 selected ") != null);
        const resumed = try refresh(&state, .full, testToken(2), &rows);
        const next = for (resumed.slice()) |effect| {
            if (effect == std.meta.activeTag(first)) break effect;
        } else return error.MissingAction;
        try std.testing.expect(!std.meta.eql(first, next));
    }
}

test "multi-select retains evicted roots and descendants across delta and full walks" {
    const rows = try std.testing.allocator.alloc(Listed, max_rows + 1);
    defer std.testing.allocator.free(rows);
    for (rows, 0..) |*row, i| {
        var ref: Reference = undefined;
        _ = try std.fmt.bufPrint(&ref, "c{d:0>5}", .{i});
        row.* = session(&ref, .{ .finished = ago(10 + i) }, .{});
    }
    for ([_]bool{ false, true }) |child| {
        if (child) {
            rows[1].descendant_count = 1;
            rows[max_rows].creator = rows[1].reference;
        }
        const ref = rows[max_rows].reference;
        var state = try opened(rows[1..]);
        defer testRelease(&state);
        state.cursor.selected = .{ .session = ref };
        _ = try press(&state, .toggle_row);
        state.cursor.selected = .{ .session = rows[1].reference };
        _ = try refresh(&state, .changed, testToken(2), rows[0..1]);
        try std.testing.expect(state.find(ref) == null);
        try std.testing.expect(state.marked(ref));
        _ = try refresh(&state, .full, testToken(3), rows);
        try std.testing.expect(state.find(ref) == null);
        try std.testing.expectEqual(ref, (try press(&state, .bulk_archive)).slice()[0].archive.target.reference);
    }
}

test "multi-select retains a root marked between full traversal pages" {
    var root = session("a1b2c3", .{ .finished = ago(10) }, .{});
    var state = try opened(&.{root});
    defer testRelease(&state);
    _ = try step(&state, .{ .tick = state.now_ms + list_interval_ms });
    root.read_version = testToken(2);
    _ = try step(&state, .{ .list = .{ .page = .{ .rows = &.{root}, .answer = null } } });
    _ = try press(&state, .toggle_row);
    _ = try answerWalk(&state, .full, testToken(2), &.{});
    try std.testing.expect(state.marked(root.reference));
    try std.testing.expect(state.multi.roster.contains(root.reference));
}

test "upgrade list round trips explicit opposite folds, selection and origin apart from the open chat" {
    const rows = [_]Listed{
        session("a1b2c3", .{ .idle = ago(5) }, .{ .descendant_count = 2 }),
        session("b4n8wd", .{ .idle = ago(4) }, .{ .creator = "a1b2c3".*, .descendant_count = 1 }),
        session("c5d9xe", .{ .idle = ago(3) }, .{ .creator = "b4n8wd".* }),
        session("k7m2qx", .{ .idle = ago(1) }, .{}),
    };
    var source = try opened(&rows);
    defer testRelease(&source);
    try foldRow(std.testing.allocator, &source, .{ .reference = rows[0].reference, .folded = false });
    try foldRow(std.testing.allocator, &source, .{ .reference = rows[1].reference, .folded = true });
    selectCursor(&source, .{ .row = rows[1].reference });
    try markRow(std.testing.allocator, &source, rows[1].reference, null);
    try std.testing.expect(source.hasMarks());
    const saved = saveView(&source, lineOfReference(&source, rows[0].reference).?);
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, saved, .{});
    defer std.testing.allocator.free(bytes);
    var state = try testState();
    defer testRelease(&state);
    {
        const parsed = try std.json.parseFromSlice(Snapshot, std.testing.allocator, bytes, .{});
        defer parsed.deinit();
        try restore(&state, parsed.value);
    }
    _ = try step(&state, .{ .open = rows[3].reference });
    _ = try step(&state, .{ .conversation = rows[3].reference });
    state.sidebar = test_sidebar_days;
    _ = try respond(&state, .full, testToken(1), &rows);
    try expectSelected(&state, "b4n8wd");
    try std.testing.expectEqual(rows[3].reference, state.conversing.?);
    try std.testing.expectEqualSlices(Fold, source.folded.items, state.folded.items);
    try std.testing.expectEqual(@as(usize, 2), state.folded.items.len);
    try std.testing.expectEqual(position(&state, rows[1].reference), position(&state, rows[2].reference));
    try std.testing.expectEqual(lineOfReference(&state, rows[0].reference).?, takeRestoredTop(&state).?);
    try std.testing.expect(takeRestoredTop(&state) == null and !state.hasMarks() and state.search == null);
}

test "upgrade list validates references, fold capacity and duplicates" {
    const choice: Fold = .{ .reference = "a1b2c3".*, .folded = false };
    var folds: [max_rows + 1]Fold = undefined;
    for (&folds, 0..) |*item, at| {
        item.folded = at % 2 == 0;
        _ = try std.fmt.bufPrint(&item.reference, "a{d:0>5}", .{at});
    }
    try std.testing.expect((Snapshot{ .folds = folds[0..max_rows] }).valid());
    try std.testing.expect(!(Snapshot{ .folds = &folds }).valid());
    try std.testing.expect(!(Snapshot{ .folds = &.{ choice, choice } }).valid());
    try std.testing.expect(!(Snapshot{ .selected = .{ .session = "------".* } }).valid());
    try std.testing.expect(!(Snapshot{ .archive = .all }).valid());
}

test "upgrade list resolves a hidden selection or yields to input before listing" {
    const rows = [_]Listed{
        session("a1b2c3", .{ .idle = ago(5) }, .{ .descendant_count = 1 }),
        session("b4n8wd", .{ .idle = ago(4) }, .{ .creator = "a1b2c3".* }),
    };
    for ([_]bool{ false, true }) |navigation| {
        var state = try testState();
        defer testRelease(&state);
        try restore(&state, .{ .selected = .{ .session = rows[1].reference }, .top = .{ .reference = rows[1].reference, .heading = false } });
        state.sidebar = test_sidebar_days;
        if (navigation) _ = try step(&state, .{ .input = .{ .key = .{ .action = .next } } });
        const before = state.selection();
        _ = try respond(&state, .full, testToken(1), &rows);
        if (navigation) {
            try std.testing.expectEqualDeep(before, state.selection());
            try std.testing.expect(takeRestoredTop(&state) == null);
        } else {
            try expectSelected(&state, "a1b2c3");
            try std.testing.expectEqual(lineOfReference(&state, rows[0].reference).?, takeRestoredTop(&state).?);
        }
    }
}

test "upgrade list seeks into archived pages without opening or restoring a chat" {
    var host: [120]Listed = undefined;
    for (&host, 0..) |*row, at| {
        var ref: Reference = undefined;
        _ = try std.fmt.bufPrint(&ref, "a{d:0>5}", .{at});
        row.* = session(&ref, .{ .idle = ago(at + 1) }, .{ .archive_state = .archived, .archive_seq = host.len - at });
    }
    var state = try testState();
    defer testRelease(&state);
    state.size = .{ .width = 80, .height = 6 };
    try restore(&state, .{ .archive = .archived, .selected = .{ .session = host[83].reference }, .top = .{ .reference = host[80].reference, .archive_seq = host[80].archive_seq, .heading = false } });
    const effects = try respond(&state, .full, testToken(1), &.{});
    try std.testing.expectEqual(@as(u64, 41), state.archived.inflight.?.from.below);
    try serveWindowWith(archived_page_rows, &state, &host, effects);
    try expectSelected(&state, &host[83].reference);
    try std.testing.expectEqual(lineOfReference(&state, host[80].reference).?, takeRestoredTop(&state).?);
    try std.testing.expect(state.conversing == null and state.archive == .archived);
}

test "upgrade list drops missing references and retains a control independently of opening" {
    const row = session("k7m2qx", .{ .idle = ago(1) }, .{});
    const missing = session("b4n8wd", .{ .idle = ago(2) }, .{});
    for ([_]Selection{ .sessions, .new_session, .settings, .{ .session = missing.reference } }) |selected| {
        var state = try testState();
        defer testRelease(&state);
        try restore(&state, .{ .selected = selected, .top = .{ .reference = missing.reference, .heading = false } });
        _ = try step(&state, .{ .open = row.reference });
        _ = try respond(&state, .full, testToken(1), &.{row});
        try std.testing.expect(state.restoring_top == null and state.restoring_selection == null);
        if (selected == .session) {
            try expectSelected(&state, &row.reference);
            _ = try refresh(&state, .changed, testToken(2), &.{missing});
            try expectSelected(&state, &row.reference);
            try std.testing.expect(takeRestoredTop(&state) == null);
        } else try std.testing.expectEqualDeep(selected, state.selection());
    }
}

test "upgrade list yields to explicit current chat entry before the first page" {
    const rows = [_]Listed{
        session("aaaaaa", .{ .finished = ago(1) }, .{ .label = "first" }),
        session("bbbbbb", .{ .finished = ago(2) }, .{ .label = "second" }),
    };
    for ([_]bool{ false, true }) |user_entry| {
        var state = try testState();
        defer testRelease(&state);
        try restore(&state, .{ .selected = .{ .session = rows[0].reference }, .top = .{ .reference = rows[0].reference, .heading = false } });
        state.conversing = rows[1].reference;
        _ = try step(&state, if (user_entry) .current_chat else .list_entered);
        _ = try respond(&state, .full, testToken(1), &rows);
        try expectSelected(&state, if (user_entry) &rows[1].reference else &rows[0].reference);
        try std.testing.expectEqual(!user_entry, takeRestoredTop(&state) != null);
    }
}
