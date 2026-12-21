const Diagnostic = @import("diagnostic_read.zig").Row;
const std = @import("std");
const session_list = @import("session_list.zig");
const Bounded = @import("bounded.zig").Bounded;
const connection = @import("connection.zig");
const activity_read = @import("activity_read.zig");
const change_ring = @import("change_ring.zig");
const idempotency_key = @import("idempotency_key.zig");
const mutation_answer = @import("mutation_answer.zig");
const outcome_code = @import("outcome_code.zig");
const failure_report = @import("failure_report.zig");
const session_id = @import("session_id.zig");
const session_settings = @import("session_settings.zig");
const session_work = @import("session_work.zig");
const tool_presentation = @import("tool_presentation.zig");
const turn_ending = @import("turn_ending.zig");
const workspace_path = @import("workspace_path.zig");
const model_capability = @import("model_capability.zig");
const content_value = @import("content_value.zig");
const tool_proposal = @import("tool_proposal.zig");
const skill_reference = @import("skill_reference.zig");
const hosted_action = @import("hosted_action.zig");
const SourceKind = @import("source_kind.zig").SourceKind;

const ToolPresentation = tool_presentation.ToolPresentation;

pub const NamedPeer = tool_presentation.NamedPeer;

pub const TimerSource = struct { action_id: u64, ordinal: u64, settings_revision: u64 };

pub const Item = struct {
    position: u64,
    ordinal: u64 = 0,
    at: u64,
    value: Value,
    pub const Value = union(activity_read.Kind) { admission: Message, user: Message, assistant: Assistant, call: Call, tool_result: ToolResult, hosted_call: Hosted, turn_ended: TurnEnded, stop: Stop, received: Message, approval_requested: ApprovalRequested, session_changed: SessionChanged, compacted: Compacted, model_call: ModelCall, instruction: Instruction, skill: Skill, agents_md: AgentsMd, reasoning: Reasoning };
    pub const Kind = std.meta.Tag(Value);

    pub const Body = union(enum) {
        none,
        value: content_value.Value,
        unavailable,
        call: struct { name: ?activity_read.ProposalFieldReference, arguments: ?activity_read.ProposalFieldReference },
        hosted: HostedBody,
        report: *const failure_report.Report,

        fn available(content: content_value.Available) Body {
            return switch (content) {
                .value => |value| .{ .value = value },
                .unavailable => .unavailable,
            };
        }
    };

    pub const HostedBody = struct {
        list: [HostedAction.Targets.max_served + 1]content_value.Reference = @splat(.{ .length = 0, .digest = @splat(0) }),
        len: u8 = 0,

        pub fn refs(self: *const HostedBody) []const content_value.Reference {
            return self.list[0..self.len];
        }
    };

    pub fn body(self: *const Item) Body {
        return switch (self.value) {
            .admission, .user, .received => |message| .available(message.content),
            .assistant => |assistant| .available(assistant.content),
            .instruction => |instruction| .available(instruction.content),
            .skill => |skill| .available(skill.content),
            .agents_md => |agents_md| .available(agents_md.content),
            .reasoning => |reasoning| .available(reasoning.content),
            .call => |call| .{ .call = .{ .name = call.fields[@backingInt(tool_proposal.Field.name)], .arguments = call.fields[@backingInt(tool_proposal.Field.arguments)] } },
            .tool_result => |result| .available(result.content),
            .turn_ended => |*ended| if (ended.content) |content| .available(content) else if (!ended.report.isEmpty()) .{ .report = &ended.report } else .none,
            .hosted_call => |hosted| blk: {
                const text = hosted.action.body();
                break :blk if (text.len != 0) .{ .hosted = text } else if (hosted.action.anyUnavailable()) .unavailable else .none;
            },
            .compacted => |compacted| if (compacted.summary) |summary| .available(summary) else .none,
            .stop, .approval_requested, .session_changed, .model_call => .none,
        };
    }
    pub const Message = struct { admission: u64, key: Bounded(idempotency_key.max_bytes), turn: ?u64, state: enum { queued, applied, excluded }, content: content_value.Available, admitted_at: u64, origin: Origin = .person };

    pub const Origin = union(enum) {
        person,
        peer: NamedPeer,
        action: u64,
        server_event,

        pub fn fromSource(kind: SourceKind, peer_session: ?NamedPeer, source_action: ?u64) ?Origin {
            return switch (kind) {
                .person => if (peer_session == null and source_action == null) .person else null,
                .peer => if (peer_session) |peer_named| if (source_action == null) .{ .peer = peer_named } else null else null,
                .action_final, .action_value => if (source_action) |action_id| if (peer_session == null) .{ .action = action_id } else null else null,
                .server_event => if (peer_session == null and source_action == null) .server_event else null,
            };
        }

        fn representative(self: Origin) SourceKind {
            return switch (self) {
                .person => .person,
                .peer => .peer,
                .action => .action_final,
                .server_event => .server_event,
            };
        }

        pub fn personFacing(self: Origin) bool {
            return self.representative().personFacing();
        }

        pub fn admitsAs(self: Origin) SourceKind.Admission {
            return self.representative().admitsAs();
        }
    };
    pub const Call = activity_read.ProposalMetadata;
    pub const Hosted = struct { presentation: ToolPresentation, action: HostedAction };
    pub const HostedAction = struct {
        kind: hosted_action.HostedAction,
        targets: Targets = .{},
        targets_total: u64 = 0,
        pattern: ?Text = null,

        pub const Text = union(enum) {
            text: content_value.Reference,
            unavailable,

            pub fn reference(self: Text) ?content_value.Reference {
                return switch (self) {
                    .text => |text| text,
                    .unavailable => null,
                };
            }
        };

        pub const Targets = struct {
            list: [max_served]Text = @splat(.unavailable),
            len: u8 = 0,
            pub const max_served = 8;

            pub fn served(self: *const Targets) []const Text {
                return self.list[0..self.len];
            }

            pub fn append(self: *Targets, target: Text) error{TooManyTargets}!void {
                if (self.len == max_served) return error.TooManyTargets;
                self.list[self.len] = target;
                self.len += 1;
            }
        };

        pub fn body(self: *const HostedAction) HostedBody {
            var out: HostedBody = .{};
            for (self.targets.served()) |target| if (target.reference()) |reference| {
                out.list[out.len] = reference;
                out.len += 1;
            };
            if (self.pattern) |pattern| if (pattern.reference()) |reference| {
                out.list[out.len] = reference;
                out.len += 1;
            };
            return out;
        }

        fn anyUnavailable(self: *const HostedAction) bool {
            for (self.targets.served()) |target| if (target == .unavailable) return true;
            return if (self.pattern) |pattern| pattern == .unavailable else false;
        }
    };
    pub const Assistant = struct { content: content_value.Available, final: bool = false };
    pub const TurnEnded = struct { session: Bounded(session_id.bytes), turn: u64, operation: u64, ending: turn_ending.TurnEnding, code: Bounded(outcome_code.max_bytes), content: ?content_value.Available, report: failure_report.Report = .empty, timer_update: bool = false, timer_source: ?TimerSource = null, chatgpt: bool = false, diagnostic: ?Diagnostic = null };
    pub const Stop = struct {
        key: Bounded(idempotency_key.max_bytes),
        turn: ?u64,
        cutoff: u64,
        completion: mutation_answer.SessionStopCompletion,

        pub fn reach(self: Stop, message: Message) Reach {
            if (message.admission > self.cutoff) return .after;
            return if (message.state == .queued) .excluded else .settled;
        }

        pub fn lists(self: Stop, message: Message) bool {
            return self.reach(message) == .excluded and message.origin.personFacing();
        }

        pub const Reach = enum { after, excluded, settled };
    };
    pub const ApprovalRequested = struct {
        session: Bounded(session_id.bytes),
        action: u64,
        operation: u64,
        call_ordinal: u64,
        description: ?activity_read.CallText.Description = null,
        tool: ?activity_read.CallText.Tool = null,
        server: ?activity_read.CallText.Server = null,
    };
    pub const SessionChanged = struct { revision: u64, field: session_settings.SessionField, report: failure_report.Report = .empty, provider: ?connection.Name = null };
    pub const ToolResult = struct { content: content_value.Available, presentation: ToolPresentation, call: u64, input: content_value.Available, diagnostic: ?Diagnostic = null };
    pub const Instruction = struct { turn: ?u64, revision: ?u64, content: content_value.Available };
    pub const AgentsMd = struct { turn: u64, content: content_value.Available };
    pub const Skill = struct { admission: u64, turn: u64, ordinal: u64, name: Bounded(skill_reference.max_name_bytes), content: content_value.Available };
    pub const Reasoning = struct { operation: u64, part: ReasoningPart, content: content_value.Available };
    pub const ReasoningPart = enum { summary, text };
    pub const Compacted = struct { operation: u64, dropped: u64, summary: ?content_value.Available = null };
    pub const ModelCall = struct {
        operation: u64,
        model: Bounded(model_capability.max_model_bytes),
        served_model: ?Bounded(model_capability.max_model_bytes),
        input_tokens: ?u64,
        output_tokens: ?u64,
        cached_tokens: ?u64,
        latency_ms: ?u64,
        first_event_ms: ?u64,
        status: Bounded(outcome_code.max_bytes),
        attempts: u64,
        tools: ?ToolSet = null,
    };
    pub const ToolSet = struct { digest: [32]u8, count: u64 };
};

pub const CallActivity = struct {
    pub const max_entries = 16;
    pub const Entry = struct { operation: u64, ordinal: u64, presentation: ToolPresentation };
    entries: [max_entries]Entry = undefined,
    count: usize = 0,
    total: u64 = 0,
};

pub const Queued = struct {
    count: u64 = 0,
    oldest_position: u64 = 0,
    newest_admission: u64 = 0,
    newest_position: u64 = 0,
    newest_content: ?content_value.Available = null,
};

pub const Aggregates = struct {
    as_of: u64,
    call_activity: CallActivity = .{},
    queued: Queued = .{},

    pub fn position(end: u64, forward: bool, more: bool, last: ?u64) u64 {
        return if (forward and more) last.? else end;
    }
};

test "aggregates are taken at a forward page's last row only while more follows" {
    try std.testing.expectEqual(@as(u64, 7), Aggregates.position(40, true, true, 7));
    try std.testing.expectEqual(@as(u64, 40), Aggregates.position(40, true, false, 7));
    try std.testing.expectEqual(@as(u64, 40), Aggregates.position(40, false, true, 7));
    try std.testing.expectEqual(@as(u64, 40), Aggregates.position(40, false, false, null));
}

test "ADM-35 an origin is built from a stored source kind and answers through it" {
    const Origin = Item.Origin;
    var peer: NamedPeer = .{ .session = .{} };
    try peer.session.set("k7m2qx");
    const Case = struct { kind: SourceKind, peer: ?NamedPeer, action: ?u64, origin: ?Origin };
    const cases = [_]Case{
        .{ .kind = .person, .peer = null, .action = null, .origin = .person },
        .{ .kind = .person, .peer = peer, .action = null, .origin = null },
        .{ .kind = .person, .peer = null, .action = 4, .origin = null },
        .{ .kind = .peer, .peer = peer, .action = null, .origin = .{ .peer = peer } },
        .{ .kind = .peer, .peer = null, .action = null, .origin = null },
        .{ .kind = .peer, .peer = peer, .action = 4, .origin = null },
        .{ .kind = .action_final, .peer = null, .action = 4, .origin = .{ .action = 4 } },
        .{ .kind = .action_value, .peer = null, .action = 4, .origin = .{ .action = 4 } },
        .{ .kind = .action_final, .peer = null, .action = null, .origin = null },
        .{ .kind = .action_value, .peer = peer, .action = 4, .origin = null },
        .{ .kind = .server_event, .peer = null, .action = null, .origin = .server_event },
        .{ .kind = .server_event, .peer = peer, .action = null, .origin = null },
        .{ .kind = .server_event, .peer = null, .action = 4, .origin = null },
    };
    for (cases) |case| {
        const origin = Origin.fromSource(case.kind, case.peer, case.action);
        try std.testing.expectEqual(case.origin == null, origin == null);
        const expected = case.origin orelse continue;
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(origin.?));
        switch (expected) {
            .person, .server_event => {},
            .peer => |named| {
                try std.testing.expectEqualStrings(named.session.slice(), origin.?.peer.session.slice());
                try std.testing.expectEqualStrings(named.label.slice(), origin.?.peer.label.slice());
            },
            .action => |action| try std.testing.expectEqual(action, origin.?.action),
        }
    }
    try std.testing.expectEqual(SourceKind.action_final.personFacing(), SourceKind.action_value.personFacing());
    try std.testing.expectEqual(SourceKind.action_final.admitsAs(), SourceKind.action_value.admitsAs());
    const origins = [_]Origin{ .person, .{ .peer = peer }, .{ .action = 4 }, .server_event };
    const facing = [_]bool{ true, true, false, true };
    const admits = [_]SourceKind.Admission{ .admission, .received, .received, .received };
    for (origins, facing, admits) |origin, shown, kind| {
        try std.testing.expectEqual(shown, origin.personFacing());
        try std.testing.expectEqual(kind, origin.admitsAs());
    }
}

pub const PageWork = struct {
    creator: ?Bounded(session_id.bytes) = null,
    read_version: change_ring.Token = .{ .instance = @splat(0), .generation = 0 },
    work: session_work.Work = .{ .state = .{ .idle = .{ .since = 0 } } },
    revision: u64 = 0,
    workspace: Bounded(workspace_path.max_bytes) = .{},

    pub fn snapshot(self: PageWork) session_list.Snapshot {
        return .{ .read_version = self.read_version, .work = self.work };
    }
};

pub const FeedRole = enum {
    hidden,
    watched,
    row,
    step,

    pub const setting: session_settings.SessionField = .provider;
    pub const published_tool: FeedRole = .step;

    pub fn input(source: SourceKind, delivered: bool) FeedRole {
        if (!source.personFacing()) return .hidden;
        if (delivered) return if (source == .person) .row else .hidden;
        return switch (source) {
            .person => .watched,
            .peer => .step,
            else => .row,
        };
    }

    pub fn ending(finished: bool) FeedRole {
        return if (finished) .hidden else .row;
    }

    fn tool(sign: ToolPresentation.Sign) FeedRole {
        return switch (sign) {
            .finished, .sent, .failed, .stopped => published_tool,
            .needs_you, .active => .row,
        };
    }

    pub fn of(value: *const Item.Value) FeedRole {
        return switch (value.*) {
            .admission, .received, .user => |*message| input(message.origin.representative(), value.* == .user),
            .tool_result => |*result| tool(result.presentation.sign),
            .hosted_call => |*hosted| tool(hosted.presentation.sign),
            .turn_ended => |*ended| ending(ended.ending.sign() == .finished),
            .session_changed => |*change| if (change.field == setting) .row else .hidden,
            .assistant, .stop => .row,
            inline else => |_, kind| blk: {
                comptime std.debug.assert(activity_read.roleOf(kind) == .detail);
                break :blk .hidden;
            },
        };
    }
};

pub const StepRange = struct {
    first: Search.Cursor,
    last: Search.Cursor,
    first_at: u64,
    last_at: u64,
    count: u64,

    pub fn boundary(self: StepRange, direction: @FieldType(activity_read.ActivityPage, "direction")) Search.Cursor {
        return if (direction == .forward) self.last else self.first;
    }
};

pub const Page = struct {
    token: ?change_ring.SessionToken = null,
    not_modified: bool = false,
    end: u64,
    direction: @FieldType(activity_read.ActivityPage, "direction") = .forward,
    items: [activity_read.ActivityPage.items]Item = undefined,
    count: usize = 0,
    groups: [activity_read.ActivityPage.items]?StepRange = @splat(null),
    more: bool = false,
    aggregates: ?Aggregates = null,
    work: PageWork = .{},

    pub const Row = union(enum) {
        item: *const Item,
        steps: StepRange,

        pub fn boundary(self: Row, direction: @FieldType(Page, "direction")) Search.Cursor {
            return switch (self) {
                .item => |item| .{ .position = item.position, .ordinal = item.ordinal },
                .steps => |range| range.boundary(direction),
            };
        }
    };

    pub fn rowCount(self: *const Page) usize {
        var n = self.count;
        for (self.groups) |range| n += @intFromBool(range != null);
        return n;
    }

    pub fn row(self: *const Page, index: usize) Row {
        if (self.groups[index]) |range| return .{ .steps = range };
        var slot = index;
        for (self.groups[0..index]) |range| slot -= @intFromBool(range != null);
        return .{ .item = &self.items[slot] };
    }
};

pub const Search = struct {
    items: [activity_read.ActivityPage.items]Match = undefined,
    count: usize = 0,
    next: ?Cursor = null,

    pub const Hit = struct {
        snippet: Bounded(160) = .{},
        offset: usize,
        length: usize,
        part: ?u32 = null,
    };
    pub const Cursor = struct { position: u64, ordinal: u64 };
    pub const Match = struct {
        position: u64,
        ordinal: u64,
        kind: activity_read.Kind,
        hits: [3]Hit = undefined,
        count: usize = 0,
    };
};

test "a stop excludes the messages still queued by its cutoff, and a settled one ends what it excluded" {
    const stop: Item.Stop = .{ .key = .{}, .turn = null, .cutoff = 5, .completion = .completed };
    const Row = struct { admission: u64, state: @FieldType(Item.Message, "state"), reach: Item.Stop.Reach };
    const rows = [_]Row{
        .{ .admission = 1, .state = .queued, .reach = .excluded },
        .{ .admission = 5, .state = .queued, .reach = .excluded },
        .{ .admission = 5, .state = .applied, .reach = .settled },
        .{ .admission = 4, .state = .excluded, .reach = .settled },
        .{ .admission = 6, .state = .queued, .reach = .after },
        .{ .admission = 6, .state = .applied, .reach = .after },
        .{ .admission = 9, .state = .excluded, .reach = .after },
    };
    for (rows) |row| {
        const message: Item.Message = .{ .admission = row.admission, .key = .{}, .turn = null, .state = row.state, .content = .unavailable, .admitted_at = 0 };
        try std.testing.expectEqual(row.reach, stop.reach(message));
    }
}

test "a stop lists only the messages it excluded that a person can see" {
    const stop: Item.Stop = .{ .key = .{}, .turn = null, .cutoff = 5, .completion = .completed };
    const named: NamedPeer = .{ .session = .{} };
    const Row = struct { admission: u64, state: @FieldType(Item.Message, "state"), origin: Item.Origin, lists: bool };
    for ([_]Row{
        .{ .admission = 5, .state = .queued, .origin = .person, .lists = true },
        .{ .admission = 5, .state = .queued, .origin = .{ .peer = named }, .lists = true },
        .{ .admission = 5, .state = .queued, .origin = .server_event, .lists = true },
        .{ .admission = 5, .state = .queued, .origin = .{ .action = 3 }, .lists = false },
        .{ .admission = 5, .state = .applied, .origin = .person, .lists = false },
        .{ .admission = 4, .state = .excluded, .origin = .person, .lists = false },
        .{ .admission = 6, .state = .queued, .origin = .person, .lists = false },
        .{ .admission = 6, .state = .queued, .origin = .{ .action = 3 }, .lists = false },
    }) |row| {
        const message: Item.Message = .{ .admission = row.admission, .key = .{}, .turn = null, .state = row.state, .content = .unavailable, .admitted_at = 0, .origin = row.origin };
        try std.testing.expectEqual(row.lists, stop.lists(message));
    }
}
