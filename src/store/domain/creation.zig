const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const content = @import("content.zig");
const content_parts = @import("content_parts.zig");
const connection = @import("../../connection.zig");
const session_id = @import("../../session_id.zig");
const skill = @import("../../skill_reference.zig");
const rsql = @import("../rsql.zig");
const saved_configuration = @import("saved_configuration.zig");
const tool_offer = @import("tool_offer.zig");

const Id = @import("../../change_ring.zig").Id;
const Ref = Bounded(session_id.bytes);
const CommandKey = Bounded(@import("../../idempotency_key.zig").max_bytes);
const Settings = saved_configuration.CurrentConfiguration;
const Model = @FieldType(Settings, "model");
const Path = @FieldType(Settings, "workspace");

pub const Key = struct {
    sender: saved_configuration.Birth,
    target: saved_configuration.Birth,
    outbox_id: u64,

    fn check(key: Key) !void {
        if (!session_id.valid(&key.sender.ref) or !session_id.valid(&key.target.ref) or
            key.sender.seq == 0 or key.target.seq == 0 or key.outbox_id == 0) return error.CorruptStore;
    }

    pub fn child(key: *const Key) *const [session_id.bytes]u8 {
        return &key.target.ref;
    }
};

pub const Source = enum {
    configure,
    message,
    attached_agent,
    standalone_agent,

    pub fn agent(source: Source) bool {
        return source == .attached_agent or source == .standalone_agent;
    }
};
pub const Action = struct {
    action_id: u64,
    parent_operation_id: u64,
    turn_id: u64,
    choice: ?struct { model: Model, connection: connection.Name } = null,
};

pub const Capture = struct {
    kind: enum { skill, agents_md },
    name_or_directory: []const u8,
    content_id: u64,
    bytes: u64 = 0,
};

pub const Instruction = struct {
    catalog_content_id: u64,
    content_id: u64,
    text: @import("../../history_totals.zig").Sized,
};

pub const Request = struct {
    key: Key,
    source: Source,
    command_key: CommandKey,
    input_digest: [32]u8,
    workspace_digest: [32]u8,
    settings: Settings,
    creator: ?Id = null,
    offer: tool_offer.Stored = .{},
    compaction_choice: ?bool = null,
    supplied_instructions: bool = false,
    catalog: ?Instruction = null,
    task_content_id: ?u64 = null,
    action: ?Action = null,
    captures: []const Capture = &.{},

    pub fn birth(request: *const Request) saved_configuration.Birth {
        return request.key.target;
    }

    pub fn parent(request: *const Request) ?saved_configuration.Birth {
        return if (request.source == .standalone_agent) null else request.key.sender;
    }
};

const Header = struct {
    session: Id,
    sender_seq: u64,
    target_ref: Ref,
    target_seq: u64,
    outbox_id: u64,
    source: Source,
    command_key: CommandKey,
    input_digest: [32]u8,
    workspace: Path,
    workspace_digest: [32]u8,
    workspace_key: u64,
    creator_ref: ?Ref,
    app_lane: ?Ref,
    provider: Bounded(connection.max_name_bytes),
    codec: connection.Codec,
    model: Model,
    instructions_content_id: i64,
    output_schema_content_id: ?i64,
    compaction_instructions_content_id: ?i64,
    metadata_content_id: ?i64,
    tool_set_id: u64,
    loaded_tool_set_id: ?u64,
    app_tool_set_id: ?u64,
    permission_mode: u8,
    compaction_trigger: ?u64,
    output_reservation: ?u64,
    reasoning_effort: @FieldType(Settings, "reasoning_effort"),
    label: @FieldType(Settings, "label"),
    discover_mcp: ?bool,
    follow_defaults: ?bool,
    offer_key: u64,
    offer_set: u64,
    compaction_default_derived: ?bool,
    supplied_instructions: bool,
    catalog_content_id: ?u64,
    instruction_entry_content_id: ?u64,
    task_content_id: ?u64,
    action_id: ?u64,
    parent_operation_id: ?u64,
    turn_id: ?u64,
    choice_model: ?Model,
    choice_connection: ?Bounded(connection.max_name_bytes),
    capture_count: u64,
};

const CaptureRow = struct {
    session: Id,
    sender_seq: u64,
    target_ref: Ref,
    target_seq: u64,
    outbox_id: u64,
    ordinal: u64,
    kind: @FieldType(Capture, "kind"),
    name: ?Bounded(skill.max_name_bytes),
    directory: ?Path,
    content_id: u64,
};

fn insert(comptime table: []const u8, comptime Row: type, comptime capacity: usize) type {
    var columns: []const u8 = "sender_ref";
    var values: []const u8 = "r.session";
    for (std.meta.fieldNames(Row)[1..]) |field| {
        columns = columns ++ "," ++ field;
        values = values ++ ",r." ++ field;
    }
    return rsql.Write(.{
        .sql = "INSERT INTO " ++ table ++ "(" ++ columns ++ ") SELECT " ++ values ++ " FROM @rows(?1) r",
        .Args = rsql.RowListOf(Row, capacity),
        .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
    });
}

const insert_request = insert("session_create", Header, 1);
const insert_captures = insert("session_create_capture", CaptureRow, 4);

pub fn save(a: anytype, request: *const Request) !void {
    const key = request.key;
    try key.check();
    const target = try Ref.from(&key.target.ref);
    const settings = &request.settings;
    const choice = if (request.action) |action| action.choice else null;
    var header: insert_request.Args.Buffer = .{};
    header.add(.{
        .session = key.sender.ref,
        .sender_seq = key.sender.seq,
        .target_ref = target,
        .target_seq = key.target.seq,
        .outbox_id = key.outbox_id,
        .source = request.source,
        .command_key = request.command_key,
        .input_digest = request.input_digest,
        .workspace = settings.workspace,
        .workspace_digest = request.workspace_digest,
        .workspace_key = settings.workspace_key,
        .creator_ref = if (request.creator) |ref| try Ref.from(&ref) else null,
        .app_lane = settings.app_lane,
        .provider = try .from(settings.provider.slice()),
        .codec = settings.codec,
        .model = settings.model,
        .instructions_content_id = settings.instructions_id orelse return error.CorruptStore,
        .output_schema_content_id = settings.output_schema_id,
        .compaction_instructions_content_id = settings.compaction_instructions_id,
        .metadata_content_id = settings.metadata_id,
        .tool_set_id = settings.tool_set_id,
        .loaded_tool_set_id = settings.loaded_tool_set_id,
        .app_tool_set_id = settings.app_tool_set_id,
        .permission_mode = settings.permission_mode,
        .compaction_trigger = settings.compaction_trigger,
        .output_reservation = settings.output_reservation,
        .reasoning_effort = settings.reasoning_effort,
        .label = settings.label,
        .discover_mcp = settings.discover_mcp,
        .follow_defaults = settings.follow_defaults,
        .offer_key = request.offer.key,
        .offer_set = request.offer.set,
        .compaction_default_derived = request.compaction_choice,
        .supplied_instructions = request.supplied_instructions,
        .catalog_content_id = if (request.catalog) |entry| entry.catalog_content_id else null,
        .instruction_entry_content_id = if (request.catalog) |entry| entry.content_id else null,
        .task_content_id = request.task_content_id,
        .action_id = if (request.action) |action| action.action_id else null,
        .parent_operation_id = if (request.action) |action| action.parent_operation_id else null,
        .turn_id = if (request.action) |action| action.turn_id else null,
        .choice_model = if (choice) |value| value.model else null,
        .choice_connection = if (choice) |value| try Bounded(connection.max_name_bytes).from(value.connection.slice()) else null,
        .capture_count = request.captures.len,
    });
    const arena = a.declarationArena();
    a.writeCount(insert_request, .{ .rows = try arena.dupe(u8, header.args().rows) }, 1);
    try saveCaptures(a, key, target, request.captures);
}

fn saveCaptures(a: anytype, key: Key, target: Ref, captures: []const Capture) !void {
    const arena = a.declarationArena();
    var rows: insert_captures.Args.Buffer = .{};
    for (captures, 1..) |capture, ordinal| {
        rows.add(.{
            .session = key.sender.ref,
            .sender_seq = key.sender.seq,
            .target_ref = target,
            .target_seq = key.target.seq,
            .outbox_id = key.outbox_id,
            .ordinal = ordinal,
            .kind = capture.kind,
            .name = if (capture.kind == .skill) try Bounded(skill.max_name_bytes).from(capture.name_or_directory) else null,
            .directory = if (capture.kind == .agents_md) try Path.from(capture.name_or_directory) else null,
            .content_id = capture.content_id,
        });
        if (rows.count == insert_captures.Args.max or ordinal == captures.len) {
            a.writeCount(insert_captures, .{ .rows = try arena.dupe(u8, rows.args().rows) }, rows.count);
            rows = .{};
        }
    }
}

const Lookup = struct { sender_ref: Ref, sender_seq: u64, target_ref: Ref, target_seq: u64, outbox_id: u64 };
const by_key = " WHERE sender_ref=?1 AND sender_seq=?2 AND target_ref=?3 AND target_seq=?4 AND outbox_id=?5";

fn lookup(key: Key) !Lookup {
    try key.check();
    return .{ .sender_ref = try .from(&key.sender.ref), .sender_seq = key.sender.seq, .target_ref = try .from(&key.target.ref), .target_seq = key.target.seq, .outbox_id = key.outbox_id };
}

const read_command = rsql.Read(.{
    .sql = "SELECT source,command_key,input_digest,task_content_id,action_id,parent_operation_id,turn_id FROM session_create" ++ by_key,
    .Args = Lookup,
    .Row = struct {
        source: Source,
        command_key: CommandKey,
        input_digest: [32]u8,
        task_content_id: ?u64,
        action_id: ?u64,
        parent_operation_id: ?u64,
        turn_id: ?u64,
    },
    .cardinality = .one,
});

pub const Command = read_command.Row;

const read_choice = rsql.Read(.{
    .sql = "SELECT choice_model AS model,choice_connection AS provider FROM session_create" ++ by_key,
    .Args = Lookup,
    .Row = struct { model: ?Model, provider: ?connection.Name },
    .cardinality = .one,
});

pub const Choice = read_choice.Row;

pub const Inquiry = struct {
    command_key: []const u8,
    source: Source,
    sender: saved_configuration.Birth,
};

pub const Pending = struct {
    key: Key,
    same_origin: bool,
    input_digest: [32]u8,
    task_content_id: ?u64,
    action_id: ?u64,
    parent_operation_id: ?u64,
    turn_id: ?u64,
};

const unanswered = rsql.Read(.{
    .sql = "SELECT c.sender_ref,c.sender_seq,c.target_ref,c.target_seq,c.outbox_id,c.source,c.input_digest," ++
        "c.task_content_id,c.action_id,c.parent_operation_id,c.turn_id FROM session_create c @index(session_create_command) " ++
        "JOIN session_outbox o ON o.sender_ref=c.sender_ref AND o.sender_seq=c.sender_seq " ++
        "AND o.target_ref=c.target_ref AND o.target_seq=c.target_seq AND o.outbox_id=c.outbox_id " ++
        "WHERE c.command_key=?1 AND o.answer IS NULL",
    .Args = struct { key: []const u8 },
    .Row = struct {
        sender_ref: Ref,
        sender_seq: u64,
        target_ref: Ref,
        target_seq: u64,
        outbox_id: u64,
        source: Source,
        input_digest: [32]u8,
        task_content_id: ?u64,
        action_id: ?u64,
        parent_operation_id: ?u64,
        turn_id: ?u64,
    },
    .cardinality = .optional,
});

pub fn newReference(io: std.Io, reference: *[session_id.bytes]u8) !void {
    try std.Io.randomSecure(io, reference);
    for (reference) |*byte| byte.* = session_id.alphabet[byte.* & 31];
}

pub fn referenceTakenSql(comptime ref: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session WHERE session_ref=" ++ ref ++ ") OR " ++
        "EXISTS(SELECT 1 FROM session_create WHERE target_ref=" ++ ref ++ ")";
}

const reference_taken = rsql.Read(.{
    .sql = "SELECT " ++ referenceTakenSql("?1") ++
        " OR EXISTS(SELECT 1 FROM session_outbox @index(session_outbox_target) WHERE answer IS NULL AND target_ref=?1 AND sender_ref=?2) AS taken",
    .Args = struct { reference: Ref, sender: Ref },
    .Row = struct { taken: bool },
    .cardinality = .one,
});

pub fn discover(a: anytype, io: std.Io, inquiry: Inquiry, candidate: *Id) !?Pending {
    var pending: unanswered.Result = undefined;
    a.read(unanswered, .{ .key = inquiry.command_key }, &pending);
    try drawAvailable(a, io, try .from(&inquiry.sender.ref), candidate);
    const row = pending orelse return null;
    const key: Key = .{
        .sender = .{ .ref = row.sender_ref.bytes, .seq = row.sender_seq },
        .target = .{ .ref = row.target_ref.bytes, .seq = row.target_seq },
        .outbox_id = row.outbox_id,
    };
    try key.check();
    return .{
        .key = key,
        .same_origin = row.source == inquiry.source and std.meta.eql(key.sender, inquiry.sender),
        .input_digest = row.input_digest,
        .task_content_id = row.task_content_id,
        .action_id = row.action_id,
        .parent_operation_id = row.parent_operation_id,
        .turn_id = row.turn_id,
    };
}

fn drawAvailable(a: anytype, io: std.Io, sender: Ref, candidate: *Id) !void {
    while (true) {
        try newReference(io, candidate);
        var occupied: reference_taken.Row = undefined;
        a.read(reference_taken, .{ .reference = try .from(candidate), .sender = sender }, &occupied);
        try a.run();
        if (!occupied.taken) break;
    }
}

pub const sequence_collision = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session WHERE created_seq=?1 AND session_ref<>?2) AS taken",
    .Args = struct { seq: u64, target: []const u8 },
    .Row = struct { taken: bool },
    .cardinality = .one,
});

const read_occupied = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session WHERE session_ref=?1) OR " ++
        "EXISTS(SELECT 1 FROM session_state WHERE session_ref=?1) OR EXISTS(SELECT 1 FROM session_revision WHERE session_ref=?1) OR " ++
        "EXISTS(SELECT 1 FROM admission WHERE session_ref=?1) OR EXISTS(SELECT 1 FROM context_capture WHERE session_ref=?1) OR " ++
        "EXISTS(SELECT 1 FROM conversation_entry WHERE session_ref=?1) AS taken," ++
        "EXISTS(SELECT 1 FROM session s JOIN session_state h ON h.session_ref=s.session_ref " ++
        "JOIN session_revision v ON v.session_ref=s.session_ref AND v.revision=1 " ++
        "WHERE s.session_ref=?1 AND s.created_seq=?2 AND v.command_key=?3) AS installed," ++
        "(SELECT content_id FROM admission WHERE session_ref=?1 AND command_key=?3 AND source_kind IS NOT NULL) AS task",
    .Args = struct { target: []const u8, seq: u64, command_key: []const u8 },
    .Row = struct { taken: bool, installed: bool, task: ?u64 },
    .cardinality = .one,
});

pub const Occupied = read_occupied.Row;

pub fn readOccupied(a: anytype, key: *const Key, command: *const Command, out: *Occupied) void {
    a.read(read_occupied, .{ .target = key.child(), .seq = key.target.seq, .command_key = command.command_key.slice() }, out);
}

pub fn readCommand(a: anytype, key: Key, out: *Command, choice: ?*Choice) !void {
    const args = try lookup(key);
    a.read(read_command, args, out);
    if (choice) |saved| a.read(read_choice, args, saved);
}

const read_request = blk: {
    const fields = @typeInfo(Header).@"struct";
    const start = std.meta.fieldNames(Lookup).len;
    const names = fields.field_names[start..];
    var columns: []const u8 = "";
    for (names, 0..) |name, i| columns = columns ++ (if (i == 0) "" else ",") ++ name;
    break :blk rsql.Read(.{
        .sql = "SELECT " ++ columns ++ " FROM session_create" ++ by_key,
        .Args = Lookup,
        .Row = @Struct(.auto, null, names, fields.field_types[start..], &@splat(.{})),
        .cardinality = .one,
    });
};

const read_captures = rsql.Read(.{
    .sql = "SELECT ordinal,kind,name,directory," ++ content.Field.columns("body", "k.content_id") ++
        " FROM session_create_capture k " ++ content.Field.join("body", "k.content_id") ++ by_key ++ " ORDER BY ordinal",
    .Args = Lookup,
    .Row = struct {
        ordinal: rsql.Positive,
        kind: @FieldType(Capture, "kind"),
        name: ?Bounded(skill.max_name_bytes),
        directory: ?Path,
        body_ref: rsql.Positive,
        body_length: ?u64,
        body_digest: ?[32]u8,
        body_private: ?bool,
        body_form: ?u8,
    },
    .cardinality = .each,
});

const Captures = struct {
    allocator: std.mem.Allocator,
    decoded: read_captures.Row = undefined,
    items: std.ArrayList(Capture) = .empty,
    failed: ?error{ CorruptStore, OutOfMemory } = null,

    pub fn visit(self: *Captures, row: *const read_captures.Row) bool {
        self.append(row) catch |err| {
            self.failed = err;
            return false;
        };
        return true;
    }

    fn append(self: *Captures, row: *const read_captures.Row) !void {
        if (row.ordinal.get() != self.items.items.len + 1 or (row.name == null) != (row.kind == .agents_md) or
            (row.directory == null) != (row.kind == .skill)) return error.CorruptStore;
        const value = if (row.name) |*name| name.slice() else row.directory.?.slice();
        if (value.len == 0 or (row.kind == .skill and !skill.validName(value))) return error.CorruptStore;
        const body = try content_parts.publicAvailable(try content.Field.of(row, "body"), null);
        if (body == .unavailable) return error.CorruptStore;
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        self.items.appendAssumeCapacity(.{ .kind = row.kind, .name_or_directory = try self.allocator.dupe(u8, value), .content_id = row.body_ref.get(), .bytes = body.value.identity().length });
    }
};

const batch_size = 7;
const content_batch = content.IdBatch(batch_size);
const content_rows = rsql.Read(.{
    .sql = "SELECT c.content_id,c.form,c.byte_length,c.private,c.digest" ++ content_batch.from,
    .Args = content_batch.Args,
    .Row = struct { content_id: rsql.Positive, form: u8, byte_length: u64, private: bool, digest: [32]u8 },
    .cardinality = .{ .at_most = batch_size },
});

pub const Loading = struct {
    const Reference = struct { id: ?u64, kind: enum { setting, task, catalog, instruction } = .setting };
    key: Key,
    row: read_request.Row = undefined,
    captures: Captures,
    refs: [batch_size]Reference = undefined,
    found: content_rows.Result = undefined,
    task: ?content_parts.Saved = null,

    pub fn readContent(self: *Loading, a: anytype) !void {
        const row = &self.row;
        if (self.captures.failed) |err| return err;
        self.refs = .{
            .{ .id = try contentId(row.instructions_content_id) },
            .{ .id = try contentId(row.output_schema_content_id) },
            .{ .id = try contentId(row.compaction_instructions_content_id) },
            .{ .id = try contentId(row.metadata_content_id) },
            .{ .id = row.task_content_id, .kind = .task },
            .{ .id = row.catalog_content_id, .kind = .catalog },
            .{ .id = row.instruction_entry_content_id, .kind = .instruction },
        };
        var args: content_batch.Args = undefined;
        inline for (comptime std.meta.fieldNames(content_batch.Args), self.refs) |name, ref| @field(args, name) = ref.id orelse 0;
        a.read(content_rows, args, &self.found);
    }

    pub fn finish(self: *Loading) !Request {
        var request = try decode(self.key, &self.row, self.captures.items.items);
        for (self.refs) |ref| {
            const id = ref.id orelse continue;
            const item = for (self.found.slice()) |item| {
                if (item.content_id.get() == id) break item;
            } else return error.CorruptStore;
            const value = try content.Value.of(id, item.form, item.byte_length, item.digest);
            if (item.private and ref.kind != .setting) return error.CorruptStore;
            if (value.reference == .parts and ref.kind != .task) return error.CorruptStore;
            switch (ref.kind) {
                .task => self.task = .{ .content_id = id, .reference = value.reference },
                .instruction => request.catalog = .{ .catalog_content_id = self.row.catalog_content_id.?, .content_id = id, .text = .{ .bytes = item.byte_length } },
                .setting, .catalog => {},
            }
        }
        return request;
    }
};

fn contentId(value: ?i64) !?u64 {
    const id = value orelse return null;
    if (id <= 0) return error.CorruptStore;
    return @intCast(id);
}

pub fn load(a: anytype, arena: std.mem.Allocator, key: Key) !*Loading {
    const args = try lookup(key);
    const loading = try arena.create(Loading);
    loading.* = .{ .key = key, .captures = .{ .allocator = arena } };
    a.read(read_request, args, &loading.row);
    a.readEach(read_captures, args, std.math.maxInt(u64), &loading.captures);
    return loading;
}

pub const Frozen = struct {
    request: *const Request,
    task: ?content_parts.Saved,
};

pub fn matchesCommand(command: *const Command, row: anytype) bool {
    if (!command.command_key.eql(row.command_key.slice())) return false;
    inline for (.{ "source", "input_digest", "task_content_id", "action_id", "parent_operation_id", "turn_id" }) |field| {
        if (!std.meta.eql(@field(command, field), @field(row, field))) return false;
    }
    return true;
}

pub fn freeze(a: anytype, arena: std.mem.Allocator, key: Key, command: *const Command) !Frozen {
    const loading = try load(a, arena, key);
    try a.run();
    if (!matchesCommand(command, &loading.row)) return error.CorruptStore;
    try loading.readContent(a);
    try a.run();
    const request = try arena.create(Request);
    request.* = try loading.finish();
    return .{ .request = request, .task = loading.task };
}

pub fn checkBinding(row: anytype) !void {
    const agent = row.source.agent();
    if ((row.source == .configure) != (row.task_content_id == null) or row.task_content_id == 0 or
        agent != (row.action_id != null) or agent != (row.parent_operation_id != null) or agent != (row.turn_id != null) or
        row.action_id == 0 or row.parent_operation_id == 0 or row.turn_id == 0) return error.CorruptStore;
}

fn decode(key: Key, row: *const read_request.Row, captures: []const Capture) !Request {
    try checkBinding(row);
    if (row.capture_count != captures.len or (row.source == .configure and row.capture_count != 0) or
        (row.catalog_content_id == null) != (row.instruction_entry_content_id == null) or
        (row.choice_model == null) != (row.choice_connection == null) or (!row.source.agent() and row.choice_model != null)) return error.CorruptStore;
    if (row.workspace.len == 0 or row.model.len == 0 or row.workspace_key == 0 or row.workspace_key > key.target.seq or row.tool_set_id == 0 or
        row.loaded_tool_set_id == 0 or row.app_tool_set_id == 0 or row.compaction_trigger == 0 or
        row.catalog_content_id == 0 or row.instruction_entry_content_id == 0) return error.CorruptStore;
    if (row.creator_ref) |*ref| if (!session_id.valid(ref.slice())) return error.CorruptStore;
    if (row.app_lane) |*ref| if (!session_id.valid(ref.slice())) return error.CorruptStore;
    if (row.label) |label| if (label.len == 0) return error.CorruptStore;
    if (row.choice_model) |model| if (model.len == 0) return error.CorruptStore;
    _ = try saved_configuration.permissionMode(row.permission_mode);
    return .{
        .key = key,
        .source = row.source,
        .command_key = row.command_key,
        .input_digest = row.input_digest,
        .workspace_digest = row.workspace_digest,
        .settings = .{
            .workspace = row.workspace,
            .workspace_key = row.workspace_key,
            .app_lane = row.app_lane,
            .provider = connection.Name.parse(row.provider.slice()) orelse return error.CorruptStore,
            .codec = row.codec,
            .model = row.model,
            .instructions_id = row.instructions_content_id,
            .output_schema_id = row.output_schema_content_id,
            .compaction_instructions_id = row.compaction_instructions_content_id,
            .metadata_id = row.metadata_content_id,
            .tool_set_id = row.tool_set_id,
            .loaded_tool_set_id = row.loaded_tool_set_id,
            .app_tool_set_id = row.app_tool_set_id,
            .permission_mode = row.permission_mode,
            .compaction_trigger = row.compaction_trigger,
            .output_reservation = row.output_reservation,
            .reasoning_effort = row.reasoning_effort,
            .label = row.label,
            .discover_mcp = row.discover_mcp,
            .follow_defaults = row.follow_defaults,
            .revision = 1,
        },
        .creator = if (row.creator_ref) |ref| ref.bytes else null,
        .offer = .{ .key = row.offer_key, .set = row.offer_set },
        .compaction_choice = row.compaction_default_derived,
        .supplied_instructions = row.supplied_instructions,
        .task_content_id = row.task_content_id,
        .action = if (row.action_id) |id| .{
            .action_id = id,
            .parent_operation_id = row.parent_operation_id.?,
            .turn_id = row.turn_id.?,
            .choice = if (row.choice_model) |model| .{ .model = model, .connection = connection.Name.parse(row.choice_connection.?.slice()) orelse return error.CorruptStore } else null,
        } else null,
        .captures = captures,
    };
}
