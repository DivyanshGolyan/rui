const compaction_writer = @import("compaction_writer.zig");
const connection = @import("../../connection.zig");
const replay_recipe = @import("../../replay_recipe.zig");
const replay_binding = @import("../../replay_binding.zig");
const replay_wire = @import("replay_wire.zig");
const std = @import("std");
const activity_read = @import("../../activity_read.zig");
const workspace_path = @import("../../workspace_path.zig");
const store_path = @import("../../store_path.zig");
const content_string = @import("../../content_string.zig");
const session_id = @import("../../session_id.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const model_capability = @import("../../model_capability.zig");
const provider_name = @import("../../provider_name.zig");
const tool_defs = @import("../../tool_record.zig");
const output_format = @import("../../output_format.zig");
const prefix_seal = @import("../../prefix_seal.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const historical_domain = @This();
const operation_effort = @import("operation_effort.zig");
const action_read_domain = @import("action_read.zig");
const content_domain = @import("content.zig");
const configuration_domain = @import("configuration.zig");
const content_parts = @import("content_parts.zig");
const input_parts = @import("../../input_parts.zig");
const Mapped = @import("../../os/pages.zig").Mapped;
const model_settlement_domain = @import("model_settlement.zig");
const skills_domain = @import("skills.zig");
const history_floor_domain = @import("history_floor.zig");
const turn_policy = @import("../../turn_policy.zig");
const reads_domain = @import("reads.zig");
const sourced_input = @import("sourced_input.zig");
const rsql = @import("../rsql.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const tool_set = @import("tool_set.zig");
const store_access = @import("../access.zig");
const transition = @import("../transition.zig");
const rules = @import("../rules/rule.zig");
pub const ReadAccess = reads_domain.ReadAccess;
const content_metadata = content_domain.content_metadata;
const store_schema = @import("../schema.zig");
const AttemptBinding = store_core.AttemptBinding;
const ContentWindow = content_domain.ContentWindow;
const Ordinary = store_core.Ordinary;
const accepted_resolutions = store_schema.accepted_resolutions;

pub const PrefixSeal = prefix_seal.PrefixSeal;

pub const HistoricalContent = struct {
    view: *RequestPage,
    content_id: i64,
    length: u64,
    digest: [32]u8,
    verified: bool = false,
    text_start: ?u64 = null,
    stand_in: ?[]const u8 = null,

    pub fn belongsTo(self: HistoricalContent, view: *RequestPage) bool {
        return self.view == view and view.active;
    }

    fn unavailable(view: *RequestPage, comptime stand_in: []const u8) HistoricalContent {
        return .{ .view = view, .content_id = 0, .length = stand_in.len, .digest = comptime blk: {
            @setEvalBranchQuota(100_000);
            break :blk content_string.digest(stand_in);
        }, .verified = true, .stand_in = stand_in };
    }

    fn of(view: *RequestPage, field: content_domain.Field, private: ?bool, comptime stand_in: []const u8) error{CorruptStore}!HistoricalContent {
        return switch (field) {
            .present => |found| try viewContent(view, found.content_id, &found.metadata, private),
            .unavailable => unavailable(view, stand_in),
        };
    }

    fn bagOf(view: *RequestPage, row: anytype) error{CorruptStore}!?HistoricalContent {
        const bag = switch (try content_domain.Field.of(row, "bag")) {
            .present => |found| try viewContent(view, found.content_id, &found.metadata, true),
            .unavailable => return null,
        };
        return if (bag.length == 0) null else bag;
    }
};

pub const ModelOperationKind = output_format.ModelOperationKind;

pub const HistoricalSettings = struct {
    operation: ModelOperationKind = .assistant_response,
    compaction_trigger: ?u64 = null,
    output_reservation: u64 = 0,
    output_limit: u32,
    reasoning_effort: ?model_capability.ReasoningEffort = null,
    effort_update: bool = false,
    starting_effort: ?model_capability.ReasoningEffort = null,
    codec: provider_name.Codec,
    provider: connection.Name,
    model: Bounded(model_capability.max_model_bytes),
    workspace: Bounded(workspace_path.max_bytes),
    store: Bounded(store_path.max_bytes),
    session: Bounded(session_id.max_reference_bytes),
    parent: ?Bounded(session_id.max_reference_bytes),
    session_affinity: [16]u8,
    baseline_instructions: HistoricalContent,
    output_schema: ?HistoricalContent,
    compaction_instructions: ?HistoricalContent = null,
    tool_count: u64,

    pub fn decodedAs(settings: *const HistoricalSettings) ModelOperationKind {
        return turn_policy.decodedAs(settings.operation, settings.hostCompacts());
    }

    pub fn hostCompacts(settings: *const HistoricalSettings) bool {
        return compaction_writer.hostCompacts(settings.codec, settings.compaction_instructions != null);
    }
};

pub const HistoricalTool = struct {
    name: Bounded(tool_defs.max_name_bytes) = .{},
    owner: tool_defs.Owner = undefined,
    description: HistoricalContent = undefined,
    input_schema: HistoricalContent = undefined,
};

pub const HistoricalEntryKind = enum { user, instruction, provider_output, tool_results, operation, skill, agents_md };

pub const HistoricalInput = struct {
    view: *RequestPage,
    value: content_domain.Value,
};

pub const HistoricalInputPart = struct {
    kind: input_parts.Kind,
    content: HistoricalContent,
};

pub const SourceAction = struct {
    id: u64,
    session: [session_id.bytes]u8,
    ordinal_or_zero: u64,

    pub fn ordinal(source: SourceAction) ?u64 {
        return if (source.ordinal_or_zero == 0) null else source.ordinal_or_zero;
    }
};

pub const HistoricalEntry = struct {
    position: u64,
    kind: HistoricalEntryKind,
    content: ?HistoricalContent = null,
    input: ?HistoricalInput = null,
    requested_model: ?Bounded(model_capability.max_model_bytes) = null,
    producer_wire: ?replay_binding.Wire = null,
    item_kind: ?OutputItemKind = null,
    source_action: ?SourceAction = null,
    sender: ?Bounded(session_id.max_reference_bytes) = null,
    effort: ?model_capability.ReasoningEffort = null,
    tool_set_id: u64 = 0,
    declares: bool = false,

    pub fn producerBinding(entry: *const HistoricalEntry) ?replay_binding.Binding {
        const wire = entry.producer_wire orelse return null;
        const model = if (entry.requested_model) |*value| value else return null;
        return replay_wire.bindingOf(wire, model.slice());
    }
};

pub const Declaration = struct {
    tool_set_id: u64,
    position: u64,
    next_ordinal: u64 = 0,
};

pub const HistoricalOutput = struct {
    kind: OutputItemKind,
    phase: output_format.NeutralPhase,
    omit_reasoning_text: bool,
    bag: ?HistoricalContent,
    call: ?[3]HistoricalContent,
};

pub const HistoricalPart = struct {
    array: output_format.PartArray,
    kind: output_format.PartKind,
    text: ?HistoricalContent,
    bag: ?HistoricalContent,
};

pub const HistoricalToolResult = struct {
    call_id: HistoricalContent,
    output: ?HistoricalContent = null,
    input: ?HistoricalInput = null,
};

const entry_batch = 16;

pub const RequestPage = struct {
    binding: AttemptBinding,
    read: ?*Read = null,
    active: bool = true,
    readers: usize = 0,
    tool_group_initialized: bool = false,
    read_ahead: enum(u8) {
        none,
        unclaimed,
        resumed,
    } = .none,
    tool_group_scan_after: u64 = 0,
    tool_group_rewind_floor: u64 = 0,
    tool_group_source_cursor: u64 = 0,
    next_tool_group: ?HistoricalEntry = null,
    next_tool_group_source_id: ?u64 = null,
    active_tool_group_source_id: ?u64 = null,
    active_tool_group_count: u64 = 0,
    outputs_validated: bool = false,
    output_frontier: ?u64 = null,
    selected_base: u64 = 0,
    floor: Floor = .{},
    anchor: ?u64 = null,
    output_boundary: u64 = 0,
    current_declares: CurrentDeclares = .{},
    output_cursor: u64 = 0,
    output_cursor_id: u64 = 0,
    group_scan: GroupScan = .{},
    next_tool_group_count: u64 = 0,
    active_tool_group_expected: u64 = 0,
    tool_set_id: u64 = 0,
    tool_count: u64 = 0,
    next_tool: u64 = 0,
    provider_tool_count: u64 = 0,
    provider_tools_read: u64 = 0,
    entries: [entry_batch]HistoricalEntry = undefined,
    entries_next: usize = 0,
    entries_end: usize = 0,
    entries_done_after: ?u64 = null,
    page: ?*Page = null,
    inline_readers: usize = 0,
    ahead: ToolsAhead = .none,
    output_parts: ?OutputPartCursor = null,
    compound_inputs: bool = false,
    message_cursor: ?Mapped(content_parts.Cursor) = null,
    validated: Validated = .{},

    pub const ToolsAhead = enum { none, declared, all };

    pub const CurrentDeclares = struct {
        after_previous: bool = true,
        alone: bool = true,
        previous_position: ?u64 = null,

        fn of(facts: CurrentDeclares, anchor: u64) bool {
            const previous = facts.previous_position orelse return facts.alone;
            return if (anchored.holds(previous, anchor)) facts.after_previous else facts.alone;
        }
    };

    const OutputPartCursor = struct {
        position: u64,
        operation_id: u64,
        item_ordinal: u64,
        kind: OutputItemKind,
        count: u64,
        next: u64 = 0,
        closed: [2]bool = .{ false, false },
        array: output_format.PartArray = .none,
        text: ?MessageText = null,
        replay: replay_binding.Replay = .exact,
    };

    const MessageText = struct {
        content_id: i64,
        length: u64,
        digest: [32]u8,
        next: u64 = 0,
        check: content_domain.DigestCheck = .{},
        unavailable: bool = false,
    };

    pub const Coverage = struct {
        frontier: u64,
        anchor: ?u64,
        floor: Floor,
    };

    pub const Floor = struct {
        position: u64 = 0,
        first_message: u64 = 0,
        own: bool = false,
    };

    const GroupScan = struct {
        source: u64 = 0,
        calls: u64 = 0,
        position: u64 = 0,
        last_item: ?u64 = null,
        done: bool = false,
        passed: u64 = 0,
    };

    pub const EntryProgress = union(enum) { pending, ready: ?*const HistoricalEntry };

    pub const Question = union(enum) {
        settings: *HistoricalSettings,
        outputs_step,
        entry: u64,
        parts,
        message_part,
        tool_result,
        tools: struct { walk: Page.ToolWalk, ordinal: u64 },
        provider_tool: *HistoricalTool,
        prefix_seal,
        record_seal: PrefixSeal,
        content: struct { reader: *HistoricalReader, start: u64, destination: []u8 },
        corrupt,
    };

    pub const Answer = union(std.meta.Tag(Question)) {
        settings,
        outputs_step: bool,
        entry: EntryProgress,
        parts,
        message_part: MessageProgress,
        tool_result: ?HistoricalToolResult,
        tools,
        provider_tool,
        prefix_seal: ?PrefixSeal,
        record_seal,
        content: usize,
        corrupt,
    };

    pub const MessageProgress = union(enum) { pending, ready: ?*const HistoricalInputPart };

    pub const Read = struct {
        question: Question,
        answer: ?Answer = null,
    };

    fn ask(self: *RequestPage, question: Question) !Answer {
        try self.allocatePage();
        if (self.read) |read| if (read.answer) |answer| {
            std.debug.assert(std.meta.eql(read.question, question));
            self.read = null;
            return answer;
        };
        self.keepRead(.{ .question = question });
        return error.PageRead;
    }

    fn keepRead(self: *RequestPage, read: Read) void {
        const exchange = self.page.?.exchange();
        exchange.* = read;
        self.read = exchange;
    }

    fn answered(self: *const RequestPage) bool {
        const read = self.read orelse return false;
        return read.answer != null;
    }

    fn corrupt(self: *RequestPage) error{PageRead} {
        self.keepRead(.{ .question = .corrupt });
        return error.PageRead;
    }

    pub fn open(self: *RequestPage, binding: AttemptBinding) void {
        self.* = .{ .binding = binding };
    }

    pub fn nextEntryStep(self: *RequestPage, after_position: u64, bytes_left: *usize, items_left: *usize) !EntryProgress {
        std.debug.assert(self.active and self.outputs_validated);
        if (bytes_left.* == 0 or items_left.* == 0) return .pending;
        items_left.* -= 1;
        try self.allocatePage();
        _ = try self.coverage();
        return (try self.ask(.{ .entry = after_position })).entry;
    }

    pub fn putBackEntry(self: *RequestPage) void {
        std.debug.assert(self.active and self.output_parts == null);
        self.active_tool_group_source_id = null;
        self.active_tool_group_count = 0;
    }

    pub fn nextDeclaredTool(self: *RequestPage, declaration: *Declaration, out: *HistoricalTool) !bool {
        std.debug.assert(self.active and self.output_frontier != null);
        const walk: Page.ToolWalk = .{ .set = declaration.tool_set_id, .position = declaration.position };
        const row = try self.toolFrom(walk, declaration.next_ordinal) orelse return false;
        if (row.owner == .provider or !row.owner.offered()) return self.corrupt();
        declaration.next_ordinal = row.ordinal + 1;
        return self.serveTool(row, out);
    }

    pub fn expectTools(self: *RequestPage, ahead: ToolsAhead) void {
        std.debug.assert(self.active and self.tool_set_id != 0);
        self.ahead = ahead;
    }

    fn aheadWalk(self: *const RequestPage) ?Page.ToolWalk {
        return switch (self.ahead) {
            .none => null,
            .declared => if (self.output_frontier == null) null else if (self.currentDeclaration()) |current| .{ .set = current.tool_set_id, .position = current.position } else null,
            .all => if (self.tool_count == 0) null else .{ .set = self.tool_set_id, .position = 0 },
        };
    }

    fn toolFrom(self: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !?*const Page.Tool {
        try self.allocatePage();
        const page = self.page.?;
        if (!page.toolsReach(walk, ordinal)) {
            self.keepRead(.{ .question = .{ .tools = .{ .walk = walk, .ordinal = ordinal } } });
            return error.PageRead;
        }
        return page.toolAt(ordinal);
    }

    fn serveTool(self: *RequestPage, row: *const Page.Tool, out: *HistoricalTool) !bool {
        out.name = row.name;
        out.owner = row.owner;
        out.description = HistoricalContent.of(self, content_domain.Field.of(row, "description") catch return self.corrupt(), false, "") catch return self.corrupt();
        out.input_schema = HistoricalContent.of(self, content_domain.Field.of(row, "input_schema") catch return self.corrupt(), false, "{\"type\":\"object\"}") catch return self.corrupt();
        return true;
    }

    pub fn currentDeclaration(self: *const RequestPage) ?Declaration {
        std.debug.assert(self.tool_set_id != 0 and self.output_boundary != 0);
        if (!self.current_declares.of(declarationAnchor(keysOf(self)))) return null;
        return .{ .tool_set_id = self.tool_set_id, .position = self.output_boundary };
    }

    pub fn nextProviderTool(self: *RequestPage, out: *HistoricalTool) !bool {
        std.debug.assert(self.active and self.tool_set_id != 0);
        if (self.provider_tools_read == self.provider_tool_count) return false;
        _ = try self.ask(.{ .provider_tool = out });
        self.provider_tools_read += 1;
        return true;
    }

    pub fn nextTool(self: *RequestPage, out: *HistoricalTool) !bool {
        std.debug.assert(self.active and self.tool_set_id != 0);
        if (self.next_tool == self.tool_count) return false;
        const row = try self.toolFrom(.{ .set = self.tool_set_id, .position = 0 }, self.next_tool) orelse
            return self.corrupt();
        if (row.ordinal != self.next_tool) return self.corrupt();
        self.next_tool += 1;
        return self.serveTool(row, out);
    }

    pub fn settings(self: *RequestPage, out: *HistoricalSettings) !void {
        std.debug.assert(self.active);
        try self.allocatePage();
        _ = try self.ask(.{ .settings = out });
    }

    pub fn validateOutputsStep(self: *RequestPage) !bool {
        std.debug.assert(self.active);
        if (self.outputs_validated and !self.answered()) return true;
        return (try self.ask(.outputs_step)).outputs_step;
    }

    pub fn coverage(self: *RequestPage) !Coverage {
        std.debug.assert(self.active and self.outputs_validated);
        if (self.selected_base != 0 and self.anchor == null) return self.corrupt();
        return .{ .frontier = self.output_frontier.?, .anchor = self.anchor, .floor = self.floor };
    }

    pub fn prefixSeal(self: *RequestPage) !?PrefixSeal {
        std.debug.assert(self.active);
        return (try self.ask(.prefix_seal)).prefix_seal;
    }

    pub fn recordPrefixSeal(self: *RequestPage, seal: *const PrefixSeal) !void {
        std.debug.assert(self.active);
        _ = try self.ask(.{ .record_seal = seal.* });
    }

    pub fn admissionPosition(self: *const RequestPage) u64 {
        std.debug.assert(self.active and self.outputs_validated);
        return self.output_boundary;
    }

    pub fn toolGroupCursor(self: *const RequestPage) u64 {
        std.debug.assert(self.active);
        return self.tool_group_source_cursor;
    }

    pub fn resumeToolGroups(self: *RequestPage, cursor: u64) void {
        std.debug.assert(self.active and self.outputs_validated and !self.tool_group_initialized);
        if (self.read_ahead == .unclaimed) {
            if (self.tool_group_source_cursor == cursor) {
                self.read_ahead = .resumed;
                return;
            }
            dropReadAhead(self);
        }
        self.tool_group_source_cursor = cursor;
    }

    pub fn resumeKeys(self: *const RequestPage) Keys {
        std.debug.assert(self.active and self.output_frontier != null);
        return keysOf(self);
    }

    pub fn openOutput(self: *RequestPage, position: u64) !HistoricalOutput {
        std.debug.assert(self.active and self.output_parts == null);
        return outputAt(self, position) catch self.corrupt();
    }

    pub fn replayOutput(self: *RequestPage, entry: *const HistoricalEntry, request: replay_binding.Binding) !?HistoricalOutput {
        var output = try self.openOutput(entry.position);
        const use: replay_binding.Use = if (self.anchor == entry.position) .selected_base else .history;
        const producer = entry.producerBinding() orelse return error.CorruptStore;
        const replay = replay_binding.decide(output.kind, producer, request, use);
        if (replay == .omit) {
            self.output_parts = null;
            return null;
        }
        self.output_parts.?.replay = replay;
        if (replay == .neutral) output.bag = null;
        return output;
    }

    pub fn nextOutputPart(self: *RequestPage) !?HistoricalPart {
        std.debug.assert(self.active and self.output_parts != null);
        while (true) {
            if (partsExhausted(self)) {
                self.keepRead(.{ .question = .parts });
                return error.PageRead;
            }
            const neutral = self.output_parts.?.replay == .neutral;
            const part = nextPart(self) catch return self.corrupt();
            const value = part orelse return null;
            if (value.kind == .opaque_block and value.bag == null) continue;
            if (neutral and (if (value.text) |text| text.length == 0 else false)) continue;
            return value;
        }
    }

    pub fn openMessage(self: *RequestPage, input: HistoricalInput) !void {
        std.debug.assert(self.active and input.view == self and input.value.reference == .parts);
        if (self.message_cursor == null) self.message_cursor = try Mapped(content_parts.Cursor).map();
        self.message_cursor.?.value.init(input.value);
    }

    pub fn nextMessagePart(self: *RequestPage) !?HistoricalInputPart {
        std.debug.assert(self.active and self.message_cursor != null);
        return switch ((try self.ask(.message_part)).message_part) {
            .pending => self.askMessageAgain(),
            .ready => |part| ready: {
                if (part == null) {
                    self.message_cursor.?.unmap();
                    self.message_cursor = null;
                }
                break :ready if (part) |value| value.* else null;
            },
        };
    }

    fn askMessageAgain(self: *RequestPage) error{PageRead} {
        self.keepRead(.{ .question = .message_part });
        return error.PageRead;
    }

    pub fn nextToolResult(self: *RequestPage) !?HistoricalToolResult {
        std.debug.assert(self.active);
        return (try self.ask(.tool_result)).tool_result;
    }

    pub fn openContent(self: *RequestPage, reference: HistoricalContent, out: *HistoricalReader) !void {
        return self.openEncodedContent(reference, null, out);
    }

    pub fn openEncodedContent(self: *RequestPage, reference: HistoricalContent, encoded_extent: ?u64, out: *HistoricalReader) !void {
        std.debug.assert(reference.belongsTo(self));
        const first = reference.text_start orelse 0;
        out.* = .{
            .view = self,
            .reference = reference,
            .window = .of(reference.content_id, .{ .length = first + reference.length, .digest = reference.digest }, .{ .stream = encoded_extent }),
        };
        if (reference.verified or reference.text_start != null) out.window.check.verdict = .verified;
        if (reference.stand_in orelse self.pageBytes(reference)) |bytes| {
            out.window.inline_bytes = bytes;
            self.inline_readers += 1;
        }
        self.readers += 1;
    }

    fn allocatePage(self: *RequestPage) error{OutOfMemory}!void {
        if (self.page != null) return;
        const bytes = std.heap.c_allocator.rawAlloc(@sizeOf(Page), .of(Page), @returnAddress()) orelse return error.OutOfMemory;
        const page: *Page = @ptrCast(@alignCast(bytes));
        page.items_end = 0;
        page.parts_next = 0;
        page.parts_end = 0;
        page.parts_complete = true;
        page.tools_end = 0;
        page.tools_walk = .{};
        page.tools_from = 0;
        page.tools_complete = false;
        page.groups_end = 0;
        page.groups_next = 0;
        page.results_end = 0;
        page.results_next = 0;
        page.results_complete = true;
        page.batch.count = 0;
        page.held.count = 0;
        self.page = page;
    }

    fn pageBytes(self: *RequestPage, reference: HistoricalContent) ?[]const u8 {
        const page = self.page orelse return null;
        const whole = if (reference.text_start != null) self.output_parts.?.text.?.length else reference.length;
        return page.find(@intCast(reference.content_id), whole);
    }

    pub fn close(self: *RequestPage) void {
        std.debug.assert(self.active and self.readers == 0);
        if (self.page) |page| std.heap.c_allocator.rawFree(std.mem.asBytes(page), .of(Page), @returnAddress());
        self.page = null;
        if (self.message_cursor) |cursor| cursor.unmap();
        self.message_cursor = null;
        self.active = false;
    }

    pub fn outstandingReaders(self: *const RequestPage) usize {
        return self.readers;
    }

    pub fn isActive(self: *const RequestPage) bool {
        return self.active;
    }

    pub fn ownsContent(self: *RequestPage, content: HistoricalContent) bool {
        return content.belongsTo(self);
    }

    pub fn bindingMatches(self: *const RequestPage, expected: AttemptBinding) bool {
        return self.binding.turn_id == expected.turn_id and
            self.binding.operation_id == expected.operation_id and
            self.binding.attempt_ordinal == expected.attempt_ordinal;
    }

    pub fn ownsSettings(self: *RequestPage, frozen: *const HistoricalSettings) bool {
        if (!self.ownsContent(frozen.baseline_instructions)) return false;
        if (frozen.output_schema) |schema| {
            if (!self.ownsContent(schema)) return false;
        }
        return true;
    }
};

pub const HistoricalReader = struct {
    window: ContentWindow = undefined,
    view: *RequestPage,
    reference: HistoricalContent,
    active: bool = true,

    pub fn usable(self: *const HistoricalReader) bool {
        return self.active and self.reference.belongsTo(self.view);
    }

    pub fn ownedBy(self: *const HistoricalReader, view: *RequestPage) bool {
        return self.view == view and self.usable();
    }

    pub fn read(self: *HistoricalReader, start: u64, destination: []u8) !usize {
        const answered = self.view.answered();
        std.debug.assert(self.usable() and (answered or self.window.check.verdict == .verified or start == self.window.check.position));
        if (start > self.reference.length) return error.RangeOutOfBounds;
        const absolute = (self.reference.text_start orelse 0) + start;
        const count = try self.window.fills(absolute, destination);
        const bytes = destination[0..count];
        if (!answered and self.reference.text_start == null and self.window.check.verdict == .verified and self.window.copyInline(absolute, bytes, count)) return count;
        if (!answered) self.window.prepareRead(absolute, count);
        return (try self.view.ask(.{ .content = .{ .reader = self, .start = absolute, .destination = bytes } })).content;
    }

    fn textWitness(self: *HistoricalReader) ?content_domain.DigestWitness {
        if (self.reference.text_start == null) return null;
        const text = &self.view.output_parts.?.text.?;
        return .{ .check = &text.check, .reference = .{ .length = text.length, .digest = text.digest } };
    }

    pub fn close(self: *HistoricalReader) void {
        std.debug.assert(self.usable());
        if (self.window.inline_bytes != null) self.view.inline_readers -= 1;
        self.window.release();
        self.view.readers -= 1;
        self.active = false;
    }
};

pub const OutputItemKind = output_format.OutputItemKind;

const tool_columns = "member.ordinal,tool.name,tool.owner," ++ content_domain.Field.columns("description", "tool.description_content_id") ++ "," ++
    pageBytesSql("description", "description_bytes") ++ "," ++ content_domain.Field.columns("input_schema", "tool.input_schema_content_id") ++ "," ++
    pageBytesSql("input_schema", "input_schema_bytes") ++ " ";

const tool_texts = content_domain.Field.join("description", "tool.description_content_id") ++ content_domain.Field.join("input_schema", "tool.input_schema_content_id");

const ToolRow = struct {
    ordinal: u64,
    name: Bounded(tool_defs.max_name_bytes),
    owner: tool_defs.Owner,
    description_ref: rsql.Positive,
    description_length: ?u64,
    description_digest: ?[32]u8,
    description_private: ?bool,
    description_form: ?u8,
    description_bytes: ?InlineBytes,
    input_schema_ref: rsql.Positive,
    input_schema_length: ?u64,
    input_schema_digest: ?[32]u8,
    input_schema_private: ?bool,
    input_schema_form: ?u8,
    input_schema_bytes: ?InlineBytes,
};

const set_tools = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ tool_columns ++ "FROM " ++ declared_members_from ++ " " ++ tool_texts ++
        "WHERE member.tool_set_id=?1 AND member.ordinal>=?2 ORDER BY member.ordinal " ++ std.fmt.comptimePrint("LIMIT {d}", .{tool_batch}),
    .Args = struct { set: u64, ordinal: u64 },
    .Row = ToolRow,
    .cardinality = .each,
});

const declared_tools = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ tool_columns ++ "FROM model_call current JOIN " ++ declared_members_from ++ " " ++ tool_texts ++
        "WHERE current.operation_id=?1 AND member.ordinal>=?3 AND " ++ declared_members_where("?2", "?4", "?5") ++ " ORDER BY member.ordinal " ++
        std.fmt.comptimePrint("LIMIT {d}", .{tool_batch}),
    .Args = struct { operation: u64, set: u64, ordinal: u64, position: u64, anchor: u64 },
    .Row = ToolRow,
    .cardinality = .each,
});

fn readTools(self: *Store, view: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !void {
    return self.queue().run(readToolsHeld, .{ self, view, walk, ordinal });
}

fn readToolsHeld(self: *Store, view: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !void {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, toolsFrom(&access, view, walk, ordinal));
}

fn toolsFrom(a: *ReadAccess, view: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !void {
    const page = view.page.?;
    var tools: Page.Tools = undefined;
    page.queueTools(a, view, keysOf(view), &tools, walk, ordinal);
    store_access.runAs(a, error.CorruptStore) catch |err| {
        page.tools_walk = .{};
        return err;
    };
    page.tools_complete = page.tools_end < tool_batch;
}

const historical_provider_tool = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT member.ordinal,tool.name FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        "WHERE member.tool_set_id=?1 AND member.ordinal>=?2 AND tool.owner='provider' ORDER BY member.ordinal LIMIT 1",
    .Args = struct { set: u64, ordinal: u64 },
    .Row = struct { ordinal: u64, name: *Bounded(tool_defs.max_name_bytes) },
    .cardinality = .optional,
});

fn readProviderTool(self: *Store, view: *RequestPage, out: *HistoricalTool) !void {
    return self.queue().run(readProviderToolHeld, .{ self, view, out });
}

fn readProviderToolHeld(self: *Store, view: *RequestPage, out: *HistoricalTool) !void {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, providerToolOf(&access, view, out));
}

fn providerToolOf(a: *ReadAccess, view: *RequestPage, out: *HistoricalTool) !void {
    var row: historical_provider_tool.Row = undefined;
    row.name = &out.name;
    var found: store_access.Found = undefined;
    a.readInto(historical_provider_tool, .{ .set = view.tool_set_id, .ordinal = view.next_tool }, &row, &found);
    try store_access.runAs(a, error.CorruptStore);
    if (!found.get()) return error.CorruptStore;
    view.next_tool = row.ordinal + 1;
    out.owner = .provider;
}

pub fn requestBinding(settings: *const HistoricalSettings) replay_binding.Binding {
    return replay_wire.bindingOf(replay_wire.wireOf(settings.provider, settings.codec), settings.model.slice());
}

fn readHistoricalSettings(self: *Store, view: *RequestPage, out: *HistoricalSettings) !void {
    return self.queue().run(readHistoricalSettingsHeld, .{ self, view, out });
}

fn readHistoricalSettingsHeld(self: *Store, view: *RequestPage, out: *HistoricalSettings) !void {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.attempt_binding, settingsOf(&access, view, out));
}

const historical_settings = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT r.model,o.tool_set_id AS tool_set_id,tool_set.member_count," ++
        "(SELECT count(*) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        "WHERE member.tool_set_id=o.tool_set_id AND tool.owner='provider') AS provider_count,r.provider,o.session_ref,s.parent_ref,r.workspace,o.compaction_trigger,o.output_reservation,o.output_limit," ++
        operation_effort.effectiveSql("o") ++ " AS reasoning_effort,(" ++ operation_effort.emittedSql("o") ++ ") AS effort_update,r.codec,r.codec_options IS NULL AS plain_codec,o.purpose," ++
        "(SELECT first.reasoning_effort FROM model_call first JOIN session_revision first_revision ON first_revision.session_ref=first.session_ref AND first_revision.revision=first.settings_revision " ++
        "WHERE first.session_ref=o.session_ref AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("first_revision"), replay_wire.revisionSide("r")) ++ " ORDER BY first.admission_position LIMIT 1) AS starting_effort," ++ skills_domain.sourcesConsistentSql("o.session_ref", "catalog_entry.session_position<o.admission_position") ++ " AS catalogs_consistent," ++
        content_domain.Field.columns("instructions", "baseline.instructions_content_id") ++ "," ++ pageBytesSql("instructions", "instructions_bytes") ++ "," ++
        content_domain.Field.columns("output_schema", "r.output_schema_content_id") ++ "," ++
        content_domain.Field.columns("summary_instructions", "summary_instructions.content_id") ++ " " ++
        "FROM model_call o JOIN session s ON s.session_ref=o.session_ref JOIN session_revision r ON r.session_ref=o.session_ref " ++
        "AND r.revision=o.settings_revision JOIN tool_set ON tool_set.tool_set_id=o.tool_set_id JOIN session_revision baseline ON baseline.session_ref=o.session_ref AND baseline.revision=1 " ++
        content_domain.Field.join("instructions", "baseline.instructions_content_id") ++ content_domain.Field.join("output_schema", "r.output_schema_content_id") ++
        content_domain.Field.join("summary_instructions", compaction_writer.instructionsSql("o.session_ref", "o.settings_revision")) ++ "WHERE o.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = struct {
        model: *Bounded(model_capability.max_model_bytes),
        tool_set_id: rsql.Positive,
        member_count: u64,
        provider_count: u64,
        provider: connection.Name,
        session_ref: *Bounded(session_id.max_reference_bytes),
        parent_ref: ?Bounded(session_id.max_reference_bytes),
        workspace: *Bounded(workspace_path.max_bytes),
        compaction_trigger: ?u64,
        output_reservation: ?u64,
        output_limit: u32,
        reasoning_effort: ?model_capability.ReasoningEffort,
        effort_update: bool,
        codec: Bounded(40),
        plain_codec: bool,
        purpose: u8,
        starting_effort: ?model_capability.ReasoningEffort,
        catalogs_consistent: bool,
        instructions_ref: rsql.Positive,
        instructions_length: ?u64,
        instructions_digest: ?[32]u8,
        instructions_private: ?bool,
        instructions_form: ?u8,
        instructions_bytes: ?InlineBytes,
        output_schema_ref: ?rsql.Positive,
        output_schema_length: ?u64,
        output_schema_digest: ?[32]u8,
        output_schema_private: ?bool,
        output_schema_form: ?u8,
        summary_instructions_ref: ?rsql.Positive,
        summary_instructions_length: ?u64,
        summary_instructions_digest: ?[32]u8,
        summary_instructions_private: ?bool,
        summary_instructions_form: ?u8,
    },
    .cardinality = .each,
});

fn settingsOf(a: *ReadAccess, view: *RequestPage, out: *HistoricalSettings) !void {
    var read: SettingsRead = .init(view, out, &a.store.selector);
    read.queue(a);
    try store_access.runNamed(a, .{.{ model_settlement_domain.attempt_standing, error.OperationReadFailed }}, error.CorruptStore);
    return read.settle();
}

pub const Start = struct {
    view: *RequestPage,
    settings: *HistoricalSettings,
    remembered: ?Remembered = null,

    pub const Remembered = struct {
        context: *anyopaque,
        of: *const fn (context: *anyopaque, session: []const u8) ?Resume,
    };

    pub fn open(start: Start, binding: AttemptBinding) bool {
        start.view.open(binding);
        start.view.allocatePage() catch return false;
        return true;
    }
};

pub const Resume = struct {
    after_position: u64,
    validated: Validated = .{},
    group_cursor: u64,
    keys: Keys,
    tool_set: u64,
    tools: RequestPage.ToolsAhead,
};

pub const Validated = struct {
    from: u64 = 0,
    before: u64 = 0,
};

const ReadAhead = struct {
    from: Resume,
    groups: GroupRead = undefined,
    batch: BatchRead = undefined,

    fn queue(ahead: *ReadAhead, a: anytype, view: *RequestPage) void {
        const from = &ahead.from;
        view.tool_group_source_cursor = from.group_cursor;
        ahead.groups.queue(a, view, from.keys);
        const walk: ?Page.ToolWalk = switch (from.tools) {
            .none => null,
            .declared => null,
            .all => .{ .set = from.tool_set, .position = 0 },
        };
        ahead.batch.queue(a, view, from.keys, walk, from.after_position);
    }

    fn settle(ahead: *const ReadAhead, view: *RequestPage) void {
        view.read_ahead = .unclaimed;
        const from = &ahead.from;
        const kept = std.meta.eql(from.keys, keysOf(view)) and kept: {
            ahead.groups.finish(view) catch break :kept false;
            ahead.batch.finish(view, from.after_position) catch break :kept false;
            break :kept true;
        };
        if (!kept) {
            ahead.batch.discard(view);
            return dropReadAhead(view);
        }
        view.tool_group_scan_after = from.after_position;
    }
};

pub const SettingsRead = struct {
    view: *RequestPage,
    out: *HistoricalSettings,
    selector: *const Bounded(store_path.max_bytes),
    standing: model_settlement_domain.attempt_standing.Result = undefined,
    decoded: *historical_settings.Row = undefined,
    count: reads_domain.RowCount = .{},
    first: bool,
    boundary: reads_domain.First(output_boundary.Row) = .{},
    sources: OutputSources,
    ahead: ?ReadAhead = null,

    pub fn init(view: *RequestPage, out: *HistoricalSettings, selector: *const Bounded(store_path.max_bytes)) SettingsRead {
        return .{ .view = view, .out = out, .selector = selector, .first = view.output_frontier == null, .sources = .{ .view = view } };
    }

    pub fn readAhead(read: *SettingsRead, start: Start, session: []const u8) void {
        std.debug.assert(read.first);
        const remembered = start.remembered orelse return;
        const from = remembered.of(remembered.context, session) orelse return;
        read.view.validated = from.validated;
        read.ahead = .{ .from = from };
    }

    pub fn queue(read: *SettingsRead, a: anytype) void {
        const view = read.view;
        const row = view.page.?.decoded(historical_settings.Row);
        row.model = &read.out.model;
        row.session_ref = &read.out.session;
        row.workspace = &read.out.workspace;
        read.decoded = row;
        model_settlement_domain.queueAttemptKind(a, view.binding, &read.standing);
        reads_domain.readRow(a, historical_settings, .{ .operation = view.binding.operation_id }, read);
        if (read.first) {
            a.readEach(output_boundary, .{ .operation = view.binding.operation_id }, 1, &read.boundary);
            a.readEach(first_output_sources, .{ .operation = view.binding.operation_id, .validated_from = view.validated.from, .validated_before = view.validated.before }, output_source_page, &read.sources);
        }
        if (read.ahead) |*ahead| ahead.queue(a, view);
    }

    pub fn followed(read: *SettingsRead) void {
        read.settle() catch return;
        read.view.keepRead(.{ .question = .{ .settings = read.out }, .answer = .settings });
    }

    pub fn visit(read: *SettingsRead, row: *const historical_settings.Row) bool {
        return reads_domain.visitRow(read, row);
    }

    pub fn keep(read: *SettingsRead, row: *const historical_settings.Row) error{CorruptStore}!void {
        const view = read.view;
        const out = read.out;
        const page = view.page.?;
        if (!row.catalogs_consistent) return error.CorruptStore;
        page.keep(.batch, row.instructions_ref, &row.instructions_bytes);
        if (row.member_count > @import("../../tool_name.zig").max_offered_tools or row.provider_count > row.member_count) return error.CorruptStore;
        view.tool_set_id = row.tool_set_id.get();
        view.tool_count = row.member_count;
        view.provider_tool_count = row.provider_count;
        view.next_tool = 0;
        out.tool_count = row.member_count;
        out.baseline_instructions = switch (try content_domain.Field.of(row, "instructions")) {
            .present => |found| try viewContent(view, found.content_id, &found.metadata, false),
            .unavailable => HistoricalContent.unavailable(view, ""),
        };
        out.output_schema = if (try content_domain.Field.maybe(row, "output_schema")) |field| switch (field) {
            .present => |found| try viewContent(view, found.content_id, &found.metadata, false),
            .unavailable => null,
        } else null;
        out.compaction_instructions = if (try content_domain.Field.maybe(row, "summary_instructions")) |field| switch (field) {
            .present => |found| try viewContent(view, found.content_id, &found.metadata, false),
            .unavailable => HistoricalContent.unavailable(view, ""),
        } else null;
        out.store = read.selector.*;
        out.parent = row.parent_ref;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("rui/session-affinity/v1");
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, read.selector.len, .big);
        hash.update(&length);
        hash.update(read.selector.slice());
        std.mem.writeInt(u64, &length, out.session.len, .big);
        hash.update(&length);
        hash.update(out.session.slice());
        out.operation = switch (row.purpose) {
            0 => .assistant_response,
            1 => .compaction,
            else => return error.CorruptStore,
        };
        if (row.compaction_trigger == @as(?u64, 0)) return error.CorruptStore;
        out.compaction_trigger = row.compaction_trigger;
        out.output_reservation = row.output_reservation orelse return error.CorruptStore;
        out.output_limit = row.output_limit;
        out.reasoning_effort = row.reasoning_effort;
        out.effort_update = row.effort_update;
        out.starting_effort = row.starting_effort;
        out.provider = row.provider;
        out.codec = std.meta.stringToEnum(provider_name.Codec, row.codec.slice()) orelse return error.CorruptStore;
        if (!row.plain_codec) return error.CorruptStore;
        out.session_affinity = hash.finalResult()[0..16].*;
    }

    pub fn settle(read: *SettingsRead) !void {
        const view = read.view;
        _ = try model_settlement_domain.attemptKindOf(read.standing, view.binding);
        if (!try read.count.found()) return error.CorruptStore;
        if (read.first) {
            try read.sources.finish();
            try keepOutputBoundary(view, &(read.boundary.row orelse return error.CorruptStore));
        }
        if (read.ahead) |*ahead| ahead.settle(view);
    }
};

pub noinline fn readPage(self: *Store, page: *RequestPage) !void {
    const read = page.read.?;
    std.debug.assert(read.answer == null);
    const question = read.question;
    const answer = answerQuestion(self, page, question) catch |err| {
        page.keepRead(.{ .question = question });
        return err;
    };
    if (answer) |value| page.keepRead(.{ .question = question, .answer = value }) else page.read = null;
}

noinline fn answerQuestion(self: *Store, page: *RequestPage, question: RequestPage.Question) !?RequestPage.Answer {
    return switch (question) {
        .settings => |out| answer: {
            try @call(.never_inline, readHistoricalSettings, .{ self, page, out });
            break :answer .settings;
        },
        .outputs_step => .{ .outputs_step = try @call(.never_inline, validateHistoricalOutputsStep, .{ self, page }) },
        .entry => |after_position| .{ .entry = @call(.never_inline, readHistoricalEntry, .{ self, page, after_position }) catch |err| switch (err) {
            error.HistoricalPending => .pending,
            else => return err,
        } },
        .parts => answer: {
            try @call(.never_inline, readHistoricalParts, .{ self, page });
            break :answer null;
        },
        .message_part => .{ .message_part = try @call(.never_inline, Store.readHistoricalMessagePart, .{ self, page }) },
        .tool_result => .{ .tool_result = try @call(.never_inline, readHistoricalToolResult, .{ self, page }) },
        .tools => |tools| answer: {
            try @call(.never_inline, readTools, .{ self, page, tools.walk, tools.ordinal });
            break :answer null;
        },
        .provider_tool => |out| answer: {
            try @call(.never_inline, readProviderTool, .{ self, page, out });
            break :answer .provider_tool;
        },
        .prefix_seal => .{ .prefix_seal = try @call(.never_inline, readPrefixSeal, .{ self, page.binding }) },
        .record_seal => |*seal| answer: {
            try @call(.never_inline, Store.recordPrefixSeal, .{ self, page.binding, seal });
            break :answer .record_seal;
        },
        .content => |content| .{ .content = try @call(.never_inline, content_domain.readContent, .{ self, &content.reader.window, content.start, content.destination, content.reader.textWitness() }) },
        .corrupt => return error.SessionDamaged,
    };
}

fn readHistoricalEntry(self: *Store, view: *RequestPage, after_position: u64) !RequestPage.EntryProgress {
    return self.queue().run(readHistoricalEntryHeld, .{ self, view, after_position });
}

fn readHistoricalEntryHeld(self: *Store, view: *RequestPage, after_position: u64) !RequestPage.EntryProgress {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return .{ .ready = try entry.finishSessionRead(Ordinary.historical_entry, entryAfter(&access, view, after_position)) };
}

fn validateHistoricalOutputsStep(self: *Store, view: *RequestPage) !bool {
    return self.queue().run(validateHistoricalOutputsStepHeld, .{ self, view });
}

fn validateHistoricalOutputsStepHeld(self: *Store, view: *RequestPage) !bool {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, checkOutputsStep(&access, view));
}

fn readPrefixSeal(self: *Store, binding: AttemptBinding) !?PrefixSeal {
    return self.queue().run(readPrefixSealHeld, .{ self, binding });
}

fn readPrefixSealHeld(self: *Store, binding: AttemptBinding) !?PrefixSeal {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, prefixSealOf(&access, binding));
}

const session_prefix_seal = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT s.prefix_seal,o.admission_position FROM model_call o JOIN session s ON s.session_ref=o.session_ref WHERE o.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = struct { prefix_seal: ?[prefix_seal.encoded_bytes]u8, admission_position: rsql.Positive },
    .cardinality = .one,
});

const seal_model = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("sealed_revision"), replay_wire.revisionSide("current_revision")) ++ " AS same_model " ++
        "FROM model_call current JOIN session_revision current_revision ON current_revision.session_ref=current.session_ref AND current_revision.revision=current.settings_revision " ++
        "JOIN model_call sealed ON sealed.session_ref=current.session_ref AND sealed.admission_position=?2 " ++
        "JOIN session_revision sealed_revision ON sealed_revision.session_ref=sealed.session_ref AND sealed_revision.revision=sealed.settings_revision " ++
        "WHERE current.operation_id=?1",
    .Args = struct { operation: u64, admission: u64 },
    .Row = struct { same_model: bool },
    .cardinality = .one,
});

pub fn prefixSealOf(a: *ReadAccess, binding: AttemptBinding) !?PrefixSeal {
    var row: session_prefix_seal.Row = undefined;
    a.read(session_prefix_seal, .{ .operation = binding.operation_id }, &row);
    try store_access.runAs(a, error.CorruptStore);
    const bytes = row.prefix_seal orelse return null;
    const seal = try PrefixSeal.decode(&bytes);
    if (seal.admission_position > row.admission_position.get()) return seal;
    var identity: seal_model.Row = undefined;
    a.read(seal_model, .{ .operation = binding.operation_id, .admission = seal.admission_position }, &identity);
    try store_access.runAs(a, error.CorruptStore);
    return if (identity.same_model) seal else null;
}

const record_prefix_seal = rsql.Write(.{
    .sql = "UPDATE session SET prefix_seal=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, seal: [prefix_seal.encoded_bytes]u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const RecordSeal = struct {
    pub const rounds = transition.rounds(.{ .attempt = .{ .always, error.OperationReadFailed } });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .attempt;
    pub const Input = struct { binding: AttemptBinding, seal: *const PrefixSeal };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.attempt_binding;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    attempt: model_settlement_domain.AttemptSession = .{},

    pub fn step(t: *RecordSeal, r: *transition.Round(RecordSeal), ran: ?rounds.At) !transition.Next(RecordSeal) {
        if (ran == null) {
            t.attempt.queue(r, t.input.binding);
            return .{ .round = .attempt };
        }
        const session = try t.attempt.session(t.input.binding);
        r.write(record_prefix_seal, .{ .session = session, .seal = t.input.seal.encode() });
        return .commit;
    }

    pub fn committed(_: *const RecordSeal) Result {}
};

pub fn newestBaseSql(comptime session: []const u8, comptime boundary: []const u8) []const u8 {
    return "(SELECT selected.operation_id FROM model_call selected @index(model_call_compaction_bases) " ++
        "WHERE selected.session_ref=" ++ session ++ " AND @seek(selected, model_call_compaction_bases, " ++ session ++ ") AND selected.purpose=1 AND " ++
        store_schema.resolutionIs("selected.resolution_code", .compacted) ++ " AND selected.admission_position<" ++ boundary ++
        " ORDER BY selected.admission_position DESC LIMIT 1)";
}
const selected_base_sql = newestBaseSql("current.session_ref", "current.admission_position");

pub fn effortBeforeSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side, comptime own_floor: []const u8, comptime first_effort: []const u8) []const u8 {
    const same = compaction_writer.replaysSql("effort_base", replay_wire.revisionSide("effort_base_model"), request);
    const floor = replay_recipe.Recipe.floorSql(same, "effort_base.history_floor", own_floor);
    const anchor = replay_recipe.Recipe.anchorSql(same, "(SELECT min(anchor.session_position) FROM model_output_item anchor WHERE anchor.operation_id=effort_base.operation_id AND anchor.session_ref=" ++ session ++ " AND anchor.session_position>effort_base.admission_position AND anchor.item_kind=" ++ compaction_writer.itemKindSql("effort_base") ++ ")");
    return "(SELECT CASE WHEN retained.operation_id IS NOT NULL THEN " ++ operation_effort.effectiveSql("retained") ++ " WHEN first_effort.operation_id IS NOT NULL THEN first_effort.reasoning_effort ELSE " ++ first_effort ++ " END FROM session effort_seed " ++
        "LEFT JOIN model_call effort_base ON effort_base.operation_id=" ++ newestBaseSql(session, boundary) ++ " AND effort_base.session_ref=" ++ session ++ " " ++
        "LEFT JOIN session_revision effort_base_model ON effort_base_model.session_ref=effort_base.session_ref AND effort_base_model.revision=effort_base.settings_revision " ++
        "LEFT JOIN model_call retained ON retained.operation_id=(SELECT earlier.operation_id FROM model_call earlier @index(model_call_admission) WHERE earlier.session_ref=" ++ session ++ " AND (SELECT 1 FROM session_revision earlier_model WHERE earlier_model.session_ref=earlier.session_ref AND earlier_model.revision=earlier.settings_revision AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("earlier_model"), request) ++ ") IS NOT NULL AND earlier.admission_position<" ++ boundary ++ " AND earlier.admission_position>" ++ floor ++ " AND earlier.admission_position>=" ++ anchor ++ " ORDER BY earlier.admission_position DESC LIMIT 1) AND retained.session_ref=" ++ session ++ " " ++
        "LEFT JOIN model_call first_effort ON first_effort.operation_id=(SELECT first.operation_id FROM model_call first @index(model_call_admission) WHERE first.session_ref=" ++ session ++ " AND (SELECT 1 FROM session_revision first_model WHERE first_model.session_ref=first.session_ref AND first_model.revision=first.settings_revision AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("first_model"), request) ++ ") IS NOT NULL AND first.admission_position<" ++ boundary ++ " ORDER BY first.admission_position LIMIT 1) AND first_effort.session_ref=" ++ session ++ " WHERE effort_seed.session_ref=" ++ session ++ ")";
}

const base_anchors_from = "FROM model_output_item anchor ";
const base_anchors_where = "WHERE anchor.operation_id=base.operation_id AND anchor.item_kind=" ++ compaction_writer.itemKindSql("base");

const selected_floor_sql = replay_recipe.Recipe.floorSql(compaction_writer.replaysSql("base", replay_wire.revisionSide("base_revision"), replay_wire.revisionSide("current_revision")), "base.history_floor", "current.history_floor");
const first_message_sql = "CASE WHEN coalesce(current.history_floor,base.history_floor) IS NULL THEN 0 ELSE coalesce((SELECT min(first.session_position) " ++
    "FROM conversation_entry first @index(conversation_entry_activity_assistant) WHERE first.session_ref=current.session_ref AND first.entry_kind=1),0) END";

const output_boundary = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT current.admission_position,base.operation_id,coalesce(base.admission_position,0) AS frontier," ++
        "current.history_floor AS own_floor,base.history_floor AS base_floor," ++ compaction_writer.hostWroteSql("base") ++ " AS base_host,current_revision.provider AS current_provider,current_revision.codec AS current_codec,current_revision.model AS current_model," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++ "," ++
        "(SELECT count(*) " ++ base_anchors_from ++ base_anchors_where ++ ") AS anchors," ++
        "(SELECT min(anchor.session_position) " ++ base_anchors_from ++ base_anchors_where ++ ") AS anchor_position," ++
        "(SELECT count(*) " ++ base_anchors_from ++ base_anchors_where ++ " AND " ++ content_domain.Field.stored("coalesce(anchor.extras_content_id,anchor.message_content_id)") ++ ") AS anchor_bags," ++
        first_message_sql ++ " AS first_message," ++
        "EXISTS(SELECT 1 FROM conversation_entry message " ++
        "WHERE message.session_ref=current.session_ref AND message.entry_kind=1 AND message.session_position<current.admission_position " ++
        "AND " ++ content_domain.Field.isParts("message.content_id") ++ " AND (message.session_position>" ++ selected_floor_sql ++ " OR message.session_position=(" ++ first_message_sql ++ "))) OR " ++
        "EXISTS(SELECT 1 FROM model_call source JOIN model_output_item called ON called.operation_id=source.operation_id AND called.item_kind=3 " ++
        "LEFT JOIN action_operation action ON action.parent_operation_id=called.operation_id AND action.call_ordinal=called.call_ordinal " ++
        "WHERE source.session_ref=current.session_ref AND source.admission_position>" ++ selected_floor_sql ++ " " ++
        "AND source.admission_position<current.admission_position AND " ++ store_schema.resolutionIs("source.resolution_code", .tool_proposals) ++ " " ++
        "AND " ++ rules.render(tool_fulfillment.position("called", "action")) ++ "<current.admission_position AND " ++ content_domain.Field.isParts(rules.render(tool_fulfillment.content("called", "action"))) ++ ") AS compound_inputs," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declared_members_where("current.tool_set_id", "current.admission_position", "0") ++ ") AS declares_after_previous," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declared_members_where("current.tool_set_id", "0", "0") ++ ") AS declares_alone," ++
        "(SELECT max(previous.admission_position) FROM model_call previous WHERE previous.session_ref=current.session_ref AND previous.admission_position<current.admission_position) AS previous_position " ++
        "FROM model_call current LEFT JOIN model_call base ON base.operation_id=" ++ selected_base_sql ++ " " ++
        "JOIN session_revision current_revision ON current_revision.session_ref=current.session_ref AND current_revision.revision=current.settings_revision " ++
        "LEFT JOIN session_revision base_revision ON base_revision.session_ref=base.session_ref AND base_revision.revision=base.settings_revision " ++
        "WHERE current.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = struct {
        admission_position: rsql.Positive,
        operation_id: ?rsql.Positive,
        frontier: u64,
        own_floor: ?rsql.Positive,
        base_floor: ?rsql.Positive,
        base_host: bool,
        current_provider: connection.Name,
        current_codec: provider_name.Codec,
        current_model: Bounded(model_capability.max_model_bytes),
        base_provider: ?connection.Name,
        base_codec: ?provider_name.Codec,
        base_model: ?Bounded(model_capability.max_model_bytes),
        anchors: u64,
        anchor_position: ?rsql.Positive,
        anchor_bags: u64,
        first_message: u64,
        compound_inputs: bool,
        declares_after_previous: bool,
        declares_alone: bool,
        previous_position: ?u64,
    },
    .cardinality = .each,
});

fn outputSourceColumns(comptime boundary: []const u8) []const u8 {
    return "source.operation_id,source.admission_position,source.output_item_count,source.purpose," ++
        "(SELECT count(*)=source.output_item_count AND coalesce(min(item.source_item_ordinal)=0 AND max(item.source_item_ordinal)=count(*)-1 " ++
        "AND min(item.session_position-item.source_item_ordinal)=max(item.session_position-item.source_item_ordinal) " ++
        "AND min(item.session_position)>source.admission_position AND max(item.session_position)<" ++ boundary ++ " " ++
        "AND min(item.session_ref=source.session_ref AND item.item_attempt_ordinal=source.attempt_ordinal AND item.entry_kind IN (3,6)),1) " ++
        "FROM conversation_entry item @index(conversation_entry_item) WHERE item.source_operation_id=source.operation_id) AS complete ";
}

const output_source_order = "ORDER BY source.admission_position,source.operation_id LIMIT " ++ std.fmt.comptimePrint("{d}", .{output_source_page});

const OutputSourceRow = struct { operation_id: rsql.Positive, admission_position: rsql.Positive, output_item_count: u64, purpose: u8, complete: bool };

const output_source = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ outputSourceColumns("?4") ++
        "FROM model_call current JOIN model_call source @index(model_call_context_history) ON source.session_ref=current.session_ref " ++
        "WHERE current.operation_id=?1 AND source.admission_position>=?2 AND (source.admission_position>?3 OR (source.admission_position=?3 AND source.operation_id>?5)) " ++
        "AND source.admission_position<?4 AND " ++ store_schema.oneOf("source.resolution_code", &accepted_resolutions) ++ " " ++ output_source_order,
    .Args = struct { operation: u64, from: u64, after_position: u64, boundary: u64, after_operation: u64 },
    .Row = OutputSourceRow,
    .cardinality = .each,
});

const first_output_sources = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH bounds AS (SELECT current.session_ref,current.admission_position AS boundary," ++
        "coalesce((SELECT base.admission_position FROM model_call base WHERE base.operation_id=" ++ selected_base_sql ++ "),0) AS frontier " ++
        "FROM model_call current WHERE current.operation_id=?1) " ++
        "SELECT " ++ outputSourceColumns("bounds.boundary") ++
        "FROM bounds JOIN model_call source @index(model_call_context_history) ON source.session_ref=bounds.session_ref " ++
        "WHERE source.admission_position>=CASE WHEN bounds.frontier>=?2 THEN max(bounds.frontier,?3) ELSE bounds.frontier END AND source.admission_position<bounds.boundary AND " ++
        store_schema.oneOf("source.resolution_code", &accepted_resolutions) ++ " " ++ output_source_order,
    .Args = struct { operation: u64, validated_from: u64, validated_before: u64 },
    .Row = OutputSourceRow,
    .cardinality = .each,
});

const output_source_page = 256;

const OutputSources = struct {
    view: *RequestPage,
    rows: u16 = 0,
    corrupt: bool = false,

    pub fn visit(page: *OutputSources, source: *const OutputSourceRow) bool {
        page.rows += 1;
        page.view.output_cursor_id = source.operation_id.get();
        page.view.output_cursor = source.admission_position.get();
        if ((source.purpose == 1 and source.output_item_count == 0) or !source.complete) {
            page.corrupt = true;
            return false;
        }
        return true;
    }

    fn finish(page: *const OutputSources) error{CorruptStore}!void {
        if (page.corrupt) return error.CorruptStore;
        page.view.outputs_validated = page.rows < output_source_page;
    }
};

fn keepOutputBoundary(view: *RequestPage, row: *const output_boundary.Row) error{CorruptStore}!void {
    view.compound_inputs = row.compound_inputs;
    view.output_boundary = row.admission_position.get();
    view.current_declares = .{ .after_previous = row.declares_after_previous, .alone = row.declares_alone, .previous_position = row.previous_position };
    view.selected_base = if (row.operation_id) |id| id.get() else 0;
    view.output_frontier = row.frontier;
    view.anchor = if (row.anchors == 1 and row.anchor_bags == 1) (row.anchor_position orelse return error.CorruptStore).get() else null;
    if (view.selected_base != 0 and view.anchor == null) return error.CorruptStore;
    const request = replay_wire.bindingOf(replay_wire.wireOf(row.current_provider, row.current_codec), row.current_model.slice());
    const recipe = replay_recipe.Recipe.select(request, if (row.operation_id != null) .{
        .position = row.frontier,
        .floor = if (row.base_floor) |floor| floor.get() else 0,
        .binding = try replay_wire.optionalBinding(row.base_provider, row.base_codec, if (row.base_model) |*model| model.slice() else null),
        .writer = if (row.base_host) .host else .provider,
    } else null, if (row.own_floor) |floor| floor.get() else 0);
    const compatible = (view.selected_base != 0) == (recipe.frontier != 0);
    if (!compatible) {
        view.selected_base = 0;
        view.output_frontier = 0;
        view.anchor = null;
        view.output_cursor = 0;
        view.output_cursor_id = 0;
        view.outputs_validated = false;
    }
    const base_floor: u64 = if (compatible) (if (row.base_floor) |floor| floor.get() else 0) else 0;
    const own_floor: u64 = if (row.own_floor) |floor| floor.get() else 0;
    if (own_floor != 0 and own_floor < base_floor) return error.CorruptStore;
    view.floor = .{
        .position = recipe.floor,
        .first_message = row.first_message,
        .own = own_floor > base_floor,
    };
}

fn checkOutputsStep(a: *ReadAccess, view: *RequestPage) !bool {
    if (view.outputs_validated) return true;
    if (view.output_frontier == null) {
        var first: reads_domain.First(output_boundary.Row) = .{};
        a.readEach(output_boundary, .{ .operation = view.binding.operation_id }, 1, &first);
        try store_access.runAs(a, error.CorruptStore);
        try keepOutputBoundary(view, &(first.row orelse return error.CorruptStore));
        return false;
    }
    var page: OutputSources = .{ .view = view };
    a.readEach(output_source, .{
        .operation = view.binding.operation_id,
        // SQLite: the planner seeks an index on a range bound, never on
        // an OR of cursor terms.
        .from = @max(view.output_frontier.?, view.output_cursor),
        .after_position = view.output_cursor,
        .boundary = view.output_boundary,
        .after_operation = view.output_cursor_id,
    }, output_source_page, &page);
    try store_access.runAs(a, error.CorruptStore);
    try page.finish();
    return view.outputs_validated;
}

fn entryAfter(a: *ReadAccess, view: *RequestPage, after_position: u64) !?*const HistoricalEntry {
    std.debug.assert(view.outputs_validated and view.active_tool_group_source_id == null);
    if (view.read_ahead != .none) {
        const from_cursor = view.read_ahead == .resumed or view.tool_group_source_cursor == 0;
        if (from_cursor and view.tool_group_scan_after == after_position) view.read_ahead = .none else dropReadAhead(view);
    }
    var scan_tool_groups = !view.tool_group_initialized;
    const rewound = view.tool_group_initialized and after_position < view.tool_group_scan_after;
    if (rewound) view.entries_end = 0;
    if (rewound and after_position < view.tool_group_rewind_floor) {
        view.tool_group_source_cursor = 0;
        view.group_scan = .{};
        view.page.?.groups_end = 0;
        view.page.?.groups_next = 0;
        view.next_tool_group = null;
        view.next_tool_group_source_id = null;
        scan_tool_groups = true;
    } else if (view.next_tool_group) |*group| {
        if (group.position <= after_position) {
            view.next_tool_group = null;
            view.next_tool_group_source_id = null;
            scan_tool_groups = true;
        }
    }
    if (scan_tool_groups) {
        view.tool_group_initialized = false;
        view.tool_group_rewind_floor = after_position;
        if (try readNextHistoricalToolGroup(a, view, after_position)) |group| {
            view.tool_group_source_cursor = group.source_operation_id;
            if (group.position > after_position) {
                view.next_tool_group = .{ .position = group.position, .kind = .tool_results };
                view.next_tool_group_source_id = group.source_operation_id;
            } else return error.HistoricalPending;
        }
        view.tool_group_initialized = true;
    }
    view.tool_group_scan_after = after_position;
    const ordinary = try nextOrdinaryHistoricalEntry(a, view, after_position) orelse return activateHistoricalToolGroup(view);
    if (view.next_tool_group) |*group| {
        if (group.position < ordinary.position) return activateHistoricalToolGroup(view);
    }
    if (ordinary.source_action) |source| {
        if (source.ordinal() == null) {
            const saved = try action_read_domain.readResolution(a, &source.session, source.id);
            const final = try saved.value() orelse {
                const reference = if (ordinary.content) |*value| value else return error.CorruptStore;
                if (ordinary.input != null or reference.stand_in == null) return error.CorruptStore;
                return ordinary;
            };
            if (ordinary.input) |input| {
                if (!std.meta.eql(input.value, final)) return error.CorruptStore;
            } else {
                const reference = if (ordinary.content) |*value| value else return error.CorruptStore;
                const text = switch (final.reference) {
                    .bytes => |text| text,
                    .parts => return error.CorruptStore,
                };
                if (reference.content_id != final.content_id or reference.length != text.length or
                    !std.mem.eql(u8, &reference.digest, &text.digest)) return error.CorruptStore;
            }
        }
    }
    return ordinary;
}

const historical_entries = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT e.session_position,CASE e.entry_kind WHEN 4 THEN 5 WHEN 5 THEN 6 ELSE e.entry_kind END AS entry_kind," ++ content_domain.Field.columns("content", "e.content_id") ++ ",NULL AS model,NULL AS provider,NULL AS codec,NULL AS item_kind,(e.catalog_content_id IS NULL OR " ++ skills_domain.instructionConsistentSql("e") ++ ") AND (e.entry_kind<>1 OR EXISTS(SELECT 1 FROM admission m WHERE m.admission_id=e.source_admission_id AND m.session_ref=e.session_ref AND m.content_id=e.content_id AND " ++ rules.render(sourced_input.actionConsistent("m")) ++ ")) AS consistent," ++
        "(SELECT m.sender_session_ref FROM admission m WHERE e.entry_kind=1 AND m.admission_id=e.source_admission_id) AS sender,(SELECT " ++ rules.render(sourced_input.actionId("m")) ++ " FROM admission m WHERE e.entry_kind=1 AND m.admission_id=e.source_admission_id) AS source_action,e.session_ref AS source_session,NULL AS effort," ++
        "(SELECT v.ordinal FROM action_value v WHERE v.admission_id=e.source_admission_id) AS source_ordinal,NULL AS tool_set_id,NULL AS declares," ++ pageBytesSql("content", "bytes") ++ " " ++
        "FROM model_call current JOIN conversation_entry e ON e.session_ref=current.session_ref " ++
        content_domain.Field.join("content", "e.content_id") ++
        "WHERE current.operation_id=?1 AND e.session_position>?2 AND e.session_position<current.admission_position " ++
        "AND e.entry_kind IN (1,2,4,5) AND (e.entry_kind IN (2,5) OR e.session_position>?3 OR e.session_position=?4" ++
        " OR " ++ history_floor_domain.firstMessageSkillSql("e", "?4") ++ ") UNION ALL " ++
        "SELECT item.session_position,3,NULL,NULL,NULL,NULL,NULL,r.model,r.provider,r.codec,item.item_kind," ++
        store_schema.oneOf("owner.resolution_code", &accepted_resolutions) ++ " AND owner.session_ref=item.session_ref " ++
        "AND owner_turn.session_ref=item.session_ref " ++
        "AND owner.attempt_ordinal=item.item_attempt_ordinal AND owner.admission_position<item.session_position " ++
        "AND owner.admission_position<current.admission_position AND " ++
        "(item.item_kind!=3 OR " ++ store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ ") AND " ++
        "((" ++ store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ ")=EXISTS(SELECT 1 FROM model_output_item tool_call WHERE tool_call.operation_id=owner.operation_id AND tool_call.item_kind=3)),NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL " ++
        "FROM model_call current JOIN conversation_entry item ON item.session_ref=current.session_ref " ++
        "LEFT JOIN model_call owner ON owner.operation_id=item.source_operation_id " ++
        "LEFT JOIN turn owner_turn ON owner_turn.turn_id=owner.turn_id " ++
        "LEFT JOIN session_revision r ON r.session_ref=owner.session_ref AND r.revision=owner.settings_revision " ++
        "WHERE current.operation_id=?1 AND item.entry_kind IN (3,6) AND item.session_position>?2 AND item.session_position<current.admission_position " ++
        "AND " ++ servedItemSql("?3", "?5") ++ " UNION ALL " ++
        "SELECT earlier.admission_position,4,NULL,NULL,NULL,NULL,NULL,revision.model,revision.provider,revision.codec,NULL,NULL,NULL,NULL,NULL," ++ operation_effort.effectiveSql("earlier") ++ ",NULL,earlier.tool_set_id," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declared_members_where("earlier.tool_set_id", "earlier.admission_position", "?6") ++ "),NULL " ++
        "FROM model_call current JOIN model_call earlier ON earlier.session_ref=current.session_ref " ++
        "JOIN session_revision revision ON revision.session_ref=earlier.session_ref AND revision.revision=earlier.settings_revision " ++
        "WHERE current.operation_id=?1 AND earlier.admission_position>?2 AND earlier.admission_position<current.admission_position " ++
        "AND (earlier.admission_position>?3 OR earlier.operation_id=?5) " ++
        std.fmt.comptimePrint("ORDER BY 1 LIMIT {d}", .{entry_batch}),
    .Args = struct { operation: u64, after: u64, floor: u64, first_message: u64, base: u64, anchor: u64 },
    .Row = struct {
        session_position: rsql.Positive,
        entry_kind: u8,
        content_ref: ?rsql.Positive,
        content_length: ?u64,
        content_digest: ?[32]u8,
        content_private: ?bool,
        content_form: ?u8,
        model: ?Bounded(model_capability.max_model_bytes),
        provider: ?connection.Name,
        codec: ?provider_name.Codec,
        item_kind: ?u8,
        consistent: ?bool,
        sender: ?Bounded(session_id.max_reference_bytes),
        source_action: ?rsql.Positive,
        source_session: ?Bounded(session_id.bytes),
        effort: ?model_capability.ReasoningEffort,
        source_ordinal: ?rsql.Positive,
        tool_set_id: ?rsql.Positive,
        declares: ?bool,
        bytes: ?InlineBytes,
    },
    .cardinality = .each,
    .compound = true,
});

fn declarationAnchor(keys: Keys) u64 {
    const anchor = keys.anchor orelse 0;
    return if (keys.floor == 0) anchor else @max(anchor, keys.floor + 1);
}

pub const Keys = struct {
    floor: u64 = 0,
    first_message: u64 = 0,
    base: u64 = 0,
    anchor: ?u64 = null,
};

fn keysOf(view: *const RequestPage) Keys {
    return .{ .floor = view.floor.position, .first_message = view.floor.first_message, .base = view.selected_base, .anchor = view.anchor };
}

fn dropReadAhead(view: *RequestPage) void {
    if (view.read_ahead == .unclaimed) view.tool_group_source_cursor = 0;
    view.read_ahead = .none;
    view.group_scan = .{};
    view.entries_end = 0;
    view.entries_done_after = null;
    GroupRead.discard(view);
}

const declared_members_from = "tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id";

fn declared_members_where(comptime set: []const u8, comptime position: []const u8, comptime anchor: []const u8) []const u8 {
    return "member.tool_set_id=" ++ set ++ " AND tool.owner<>'provider' AND " ++ tool_defs.sql.offered("tool.owner") ++ " AND member.tool_record_id NOT IN (" ++
        "SELECT previous_member.tool_record_id FROM tool_set_member previous_member WHERE previous_member.tool_set_id=coalesce((" ++
        "SELECT previous.tool_set_id FROM model_call previous " ++
        "WHERE previous.session_ref=current.session_ref AND previous.admission_position<" ++ position ++
        " AND " ++ anchored.sql("previous.admission_position", anchor) ++ " ORDER BY previous.admission_position DESC LIMIT 1),0))";
}

const anchored = struct {
    fn holds(position: u64, anchor: u64) bool {
        return position >= anchor;
    }

    fn sql(comptime position: []const u8, comptime anchor: []const u8) []const u8 {
        return position ++ ">=" ++ anchor;
    }
};

const EntryBatch = struct {
    view: *RequestPage,
    decoded: *historical_entries.Row,
    failure: ?error{CorruptStore} = null,

    pub fn visit(batch: *EntryBatch, row: *const historical_entries.Row) bool {
        const view = batch.view;
        view.entries[view.entries_end] = historicalEntry(view, row) catch |err| {
            batch.failure = err;
            return false;
        };
        view.entries_end += 1;
        view.page.?.keep(.batch, row.content_ref, &row.bytes);
        return true;
    }
};

const historical_catalog_sources = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ skills_domain.sourcesConsistentSql("current.session_ref", "catalog_entry.session_position<current.admission_position") ++
        " AS consistent FROM model_call current WHERE current.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = struct { consistent: bool },
    .cardinality = .one,
});

fn bufferedEntry(view: *RequestPage, after_position: u64) ?*const HistoricalEntry {
    while (view.entries_next < view.entries_end) : (view.entries_next += 1) {
        if (view.entries[view.entries_next].position > after_position) return &view.entries[view.entries_next];
    }
    return null;
}

fn needsBatch(view: *RequestPage, after_position: u64) bool {
    if (bufferedEntry(view, after_position) != null) return false;
    return if (view.entries_done_after) |last| after_position < last else true;
}

fn batchLast(view: *const RequestPage) u64 {
    return if (view.entries_end == entry_batch) view.entries[view.entries_end - 1].position else std.math.maxInt(u64);
}

const BatchRead = struct {
    entries: EntryBatch,
    sources: historical_catalog_sources.Row,
    items: Page.Items,
    parts: Page.Parts,
    tools: Page.Tools,
    ahead: bool,

    const corrupt = .{
        .{ page_items, error.CorruptStore },
        .{ page_parts, error.CorruptStore },
        .{ declared_tools, error.CorruptStore },
        .{ set_tools, error.CorruptStore },
    };

    fn queue(read: *BatchRead, a: anytype, view: *RequestPage, keys: Keys, walk: ?Page.ToolWalk, after_position: u64) void {
        const page = view.page.?;
        view.entries_next = 0;
        view.entries_end = 0;
        view.entries_done_after = null;
        if (view.inline_readers == 0) page.batch.count = 0;
        page.items_end = 0;
        const operation = view.binding.operation_id;
        read.entries = .{ .view = view, .decoded = page.decoded(historical_entries.Row) };
        a.read(historical_catalog_sources, .{ .operation = operation }, &read.sources);
        a.readEach(historical_entries, .{
            .operation = operation,
            .after = after_position,
            .floor = keys.floor,
            .first_message = keys.first_message,
            .base = keys.base,
            .anchor = declarationAnchor(keys),
        }, entry_batch, &read.entries);
        read.items = .{ .view = view, .decoded = page.decoded(page_items.Row) };
        a.readEach(page_items, .{ .operation = operation, .after = after_position, .floor = keys.floor, .base = keys.base }, entry_batch, &read.items);
        page.queueParts(a, view, keys, &read.parts, after_position + 1, 0);
        read.ahead = if (walk) |wanted| !page.toolsReach(wanted, 0) else false;
        if (read.ahead) page.queueTools(a, view, keys, &read.tools, walk.?, 0);
    }

    fn discard(read: *const BatchRead, view: *RequestPage) void {
        view.entries_end = 0;
        if (read.ahead) view.page.?.tools_walk = .{};
    }

    fn finish(read: *const BatchRead, view: *RequestPage, after_position: u64) !void {
        errdefer read.discard(view);
        const page = view.page.?;
        if (!read.sources.consistent) return error.CorruptStore;
        if (read.entries.failure) |err| return err;
        if (view.entries_end < entry_batch)
            view.entries_done_after = if (view.entries_end == 0) after_position else view.entries[view.entries_end - 1].position;
        page.parts_complete = read.parts.past or page.parts_end < Page.part_batch;
        if (read.ahead) page.tools_complete = page.tools_end < tool_batch;
    }
};

fn nextOrdinaryHistoricalEntry(a: *ReadAccess, view: *RequestPage, after_position: u64) !?*const HistoricalEntry {
    if (!needsBatch(view, after_position)) return bufferedEntry(view, after_position);
    var read: BatchRead = undefined;
    read.queue(a, view, keysOf(view), view.aheadWalk(), after_position);
    store_access.runNamed(a, BatchRead.corrupt, error.HistoricalEntryReadFailed) catch |err| {
        read.discard(view);
        return err;
    };
    try read.finish(view, after_position);
    return if (view.entries_end == 0) null else &view.entries[0];
}

const page_inline_bytes = 16 * 1024;

const InlineBytes = rsql.Blob(page_inline_bytes);

const tool_batch = 16;
const group_batch = 16;
const result_batch = 16;

fn pageBytesSql(comptime table: []const u8, comptime name: []const u8) []const u8 {
    return "CASE WHEN " ++ table ++ ".byte_length BETWEEN 1 AND " ++ std.fmt.comptimePrint("{d}", .{page_inline_bytes}) ++ " THEN " ++ content_domain.Field.bytes(table) ++ " END AS " ++ name;
}

fn servedItemSql(comptime floor: []const u8, comptime base: []const u8) []const u8 {
    return "(owner.admission_position IS NULL OR owner.admission_position>" ++ floor ++ " OR owner.operation_id=" ++ base ++ ")";
}

const page_items = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT item.session_position,item.source_operation_id AS operation_id,item.source_item_ordinal AS item_ordinal,item.item_kind,item.item_phase AS phase,item.item_omits_reasoning_text AS replay_omits_reasoning_text,item.item_part_count AS part_count," ++
        content_domain.Field.columns("bag", "item.item_extras_content_id") ++ "," ++ pageBytesSql("bag", "bag_bytes") ++ "," ++ content_domain.Field.columns("message", "item.content_id") ++ "," ++ pageBytesSql("message", "message_bytes") ++ "," ++
        content_domain.Field.columns("name", "item.call_name_content_id") ++ "," ++ pageBytesSql("name", "name_bytes") ++ "," ++ content_domain.Field.columns("call_id", "item.call_id_content_id") ++ "," ++ pageBytesSql("call_id", "call_id_bytes") ++ "," ++
        content_domain.Field.columns("arguments", "item.call_arguments_content_id") ++ "," ++ pageBytesSql("arguments", "arguments_bytes") ++ " " ++
        "FROM model_call current JOIN conversation_entry item ON item.session_ref=current.session_ref " ++
        "LEFT JOIN model_call owner ON owner.operation_id=item.source_operation_id " ++
        content_domain.Field.join("bag", "item.item_extras_content_id") ++ content_domain.Field.join("message", "item.content_id") ++ content_domain.Field.join("name", "item.call_name_content_id") ++
        content_domain.Field.join("call_id", "item.call_id_content_id") ++ content_domain.Field.join("arguments", "item.call_arguments_content_id") ++
        "WHERE current.operation_id=?1 AND item.entry_kind IN (3,6) AND item.session_position>?2 AND item.session_position<current.admission_position AND " ++
        servedItemSql("?3", "?4") ++ " ORDER BY item.session_position " ++ std.fmt.comptimePrint("LIMIT {d}", .{entry_batch}),
    .Args = struct { operation: u64, after: u64, floor: u64, base: u64 },
    .Row = struct {
        session_position: rsql.Positive,
        operation_id: rsql.Positive,
        item_ordinal: u64,
        item_kind: u8,
        phase: u8,
        replay_omits_reasoning_text: bool,
        part_count: u64,
        bag_ref: rsql.Positive,
        bag_length: ?u64,
        bag_digest: ?[32]u8,
        bag_private: ?bool,
        bag_form: ?u8,
        bag_bytes: ?InlineBytes,
        message_ref: ?rsql.Positive,
        message_length: ?u64,
        message_digest: ?[32]u8,
        message_private: ?bool,
        message_form: ?u8,
        message_bytes: ?InlineBytes,
        name_ref: ?rsql.Positive,
        name_length: ?u64,
        name_digest: ?[32]u8,
        name_private: ?bool,
        name_form: ?u8,
        name_bytes: ?InlineBytes,
        call_id_ref: ?rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        call_id_form: ?u8,
        call_id_bytes: ?InlineBytes,
        arguments_ref: ?rsql.Positive,
        arguments_length: ?u64,
        arguments_digest: ?[32]u8,
        arguments_private: ?bool,
        arguments_form: ?u8,
        arguments_bytes: ?InlineBytes,
    },
    .cardinality = .each,
});

const page_parts = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH batch AS (SELECT item.source_operation_id AS operation_id,item.source_item_ordinal AS item_ordinal,item.session_position " ++
        "FROM model_call current JOIN conversation_entry item ON item.session_ref=current.session_ref " ++
        "LEFT JOIN model_call owner ON owner.operation_id=item.source_operation_id " ++
        "WHERE current.operation_id=?1 AND item.entry_kind IN (3,6) AND item.session_position>=?2 AND item.session_position<current.admission_position AND " ++
        servedItemSql("?4", "?5") ++ " ORDER BY item.session_position " ++ std.fmt.comptimePrint("LIMIT {d}", .{entry_batch}) ++ ") " ++
        "SELECT batch.session_position,part.part_ordinal,part.part_array,part.part_kind,part.text_length," ++
        content_domain.Field.columns("own", "part.text_content_id") ++ "," ++ pageBytesSql("own", "own_bytes") ++ "," ++ content_domain.Field.columns("bag", "part.extras_content_id") ++ "," ++ pageBytesSql("bag", "bag_bytes") ++ " " ++
        "FROM batch JOIN model_output_part part ON part.operation_id=batch.operation_id AND part.item_ordinal=batch.item_ordinal AND part.part_array<>3 " ++
        content_domain.Field.join("own", "part.text_content_id") ++ content_domain.Field.join("bag", "part.extras_content_id") ++
        "WHERE batch.session_position>?2 OR part.part_ordinal>=?3 ORDER BY batch.session_position,part.part_ordinal " ++
        std.fmt.comptimePrint("LIMIT {d}", .{Page.part_batch}),
    .Args = struct { operation: u64, first: u64, part: u64, floor: u64, base: u64 },
    .Row = struct {
        session_position: rsql.Positive,
        part_ordinal: u64,
        part_array: u8,
        part_kind: u8,
        text_length: ?u64,
        own_ref: ?rsql.Positive,
        own_length: ?u64,
        own_digest: ?[32]u8,
        own_private: ?bool,
        own_form: ?u8,
        own_bytes: ?InlineBytes,
        bag_ref: rsql.Positive,
        bag_length: ?u64,
        bag_digest: ?[32]u8,
        bag_private: ?bool,
        bag_form: ?u8,
        bag_bytes: ?InlineBytes,
    },
    .cardinality = .each,
});

const Page = struct {
    row: [row_bytes]u8 align(row_align),
    items: [entry_batch]Item,
    items_end: usize,
    parts: [part_batch]Part,
    parts_next: usize,
    parts_end: usize,
    parts_complete: bool,
    tools: [tool_batch]Tool,
    tools_end: usize,
    tools_walk: ToolWalk,
    tools_from: u64,
    tools_complete: bool,
    groups: [group_batch]Group,
    groups_end: usize,
    groups_next: usize,
    results: [result_batch]Result,
    results_end: usize,
    results_next: usize,
    results_complete: bool,
    batch: Shelf(entry_batch * 6 + part_batch * 2 + 1),
    held: Shelf(tool_batch * 2),
    bytes: [arena_bytes]u8,

    const inline_bytes = page_inline_bytes;
    const Bytes = InlineBytes;
    const part_batch = 32;
    const call_batch = 64;

    const Group = struct { source: u64, expected: u64, called: u64, whole: bool, seen: u64, position: u64, last_item: ?u64 };
    const arena_bytes = 128 * 1024;

    const rows = .{ historical_settings.Row, historical_entries.Row, page_items.Row, page_parts.Row, ToolRow, GroupCallRow, group_results.Row };
    const row_align = 16;
    const row_bytes = bytes: {
        var most: usize = 0;
        for (rows) |Row| {
            std.debug.assert(@alignOf(Row) <= row_align);
            most = @max(most, @sizeOf(Row));
        }
        break :bytes most;
    };

    fn exchange(page: *Page) *RequestPage.Read {
        comptime std.debug.assert(@sizeOf(RequestPage.Read) <= row_bytes and @alignOf(RequestPage.Read) <= row_align);
        return @ptrCast(&page.row);
    }

    fn messagePart(page: *Page) *HistoricalInputPart {
        const offset = comptime std.mem.alignForward(usize, @sizeOf(RequestPage.Read), @alignOf(HistoricalInputPart));
        comptime std.debug.assert(@alignOf(HistoricalInputPart) <= row_align and offset + @sizeOf(HistoricalInputPart) <= row_bytes);
        return @ptrCast(@alignCast(page.row[offset..].ptr));
    }

    fn decoded(page: *Page, comptime Row: type) *Row {
        comptime {
            var listed = false;
            for (rows) |Listed| listed = listed or Listed == Row;
            std.debug.assert(listed);
        }
        return @ptrCast(&page.row);
    }

    fn Shelf(comptime capacity: usize) type {
        return struct {
            ids: [capacity]u64,
            stops: [capacity]u32,
            count: usize,
        };
    }

    const Side = enum { batch, held };

    const ToolWalk = struct {
        set: u64 = 0,
        position: u64 = 0,
    };

    const Item = struct {
        session_position: rsql.Positive,
        operation_id: rsql.Positive,
        item_ordinal: u64,
        item_kind: u8,
        phase: u8,
        replay_omits_reasoning_text: bool,
        part_count: u64,
        bag_ref: rsql.Positive,
        bag_length: ?u64,
        bag_digest: ?[32]u8,
        bag_private: ?bool,
        bag_form: ?u8,
        message_ref: ?rsql.Positive,
        message_length: ?u64,
        message_digest: ?[32]u8,
        message_private: ?bool,
        message_form: ?u8,
        name_ref: ?rsql.Positive,
        name_length: ?u64,
        name_digest: ?[32]u8,
        name_private: ?bool,
        name_form: ?u8,
        call_id_ref: ?rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        call_id_form: ?u8,
        arguments_ref: ?rsql.Positive,
        arguments_length: ?u64,
        arguments_digest: ?[32]u8,
        arguments_private: ?bool,
        arguments_form: ?u8,
    };

    const Part = struct {
        session_position: rsql.Positive,
        part_ordinal: u64,
        part_array: u8,
        part_kind: u8,
        text_length: ?u64,
        own_ref: ?rsql.Positive,
        own_length: ?u64,
        own_digest: ?[32]u8,
        own_private: ?bool,
        own_form: ?u8,
        bag_ref: rsql.Positive,
        bag_length: ?u64,
        bag_digest: ?[32]u8,
        bag_private: ?bool,
        bag_form: ?u8,
    };

    const Tool = struct {
        ordinal: u64,
        name: Bounded(tool_defs.max_name_bytes),
        owner: tool_defs.Owner,
        description_ref: rsql.Positive,
        description_length: ?u64,
        description_digest: ?[32]u8,
        description_private: ?bool,
        description_form: ?u8,
        input_schema_ref: rsql.Positive,
        input_schema_length: ?u64,
        input_schema_digest: ?[32]u8,
        input_schema_private: ?bool,
        input_schema_form: ?u8,
    };

    const Result = struct {
        call_ordinal: u64,
        call_id_ref: ?rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        call_id_form: ?u8,
        output_ref: ?rsql.Positive,
        output_length: ?u64,
        output_digest: ?[32]u8,
        output_private: ?bool,
        output_form: ?u8,
    };

    fn store(page: *Page, comptime side: Side, row: anytype, out: anytype) void {
        const columns = @typeInfo(@TypeOf(row.*)).@"struct";
        const kept = @typeInfo(@TypeOf(out.*)).@"struct";
        comptime {
            var bytes: usize = 0;
            for (columns.field_types) |Field| bytes += @intFromBool(Field == ?Bytes);
            std.debug.assert(kept.field_names.len + bytes == columns.field_names.len);
        }
        inline for (kept.field_names) |name| @field(out, name) = @field(row, name);
        inline for (columns.field_names, columns.field_types) |name, Field| if (Field == ?Bytes) {
            const id = name[0 .. name.len - "_bytes".len] ++ "_ref";
            page.keep(side, @field(row, id), &@field(row, name));
        };
    }

    fn free(page: *const Page) struct { start: usize, end: usize } {
        return .{
            .start = if (page.batch.count == 0) 0 else page.batch.stops[page.batch.count - 1],
            .end = if (page.held.count == 0) arena_bytes else page.held.stops[page.held.count - 1],
        };
    }

    fn keep(page: *Page, comptime side: Side, id: anytype, bytes: *const ?Bytes) void {
        const content = (@as(?rsql.Positive, id) orelse return).get();
        const whole = if (bytes.*) |*value| value.slice() else return;
        const room = page.free();
        const shelf = &@field(page, @tagName(side));
        if (shelf.count == shelf.ids.len or whole.len > room.end - room.start) return;
        if (std.mem.findScalar(u64, shelf.ids[0..shelf.count], content) != null) return;
        const start = if (side == .batch) room.start else room.end - whole.len;
        @memcpy(page.bytes[start..][0..whole.len], whole);
        shelf.ids[shelf.count] = content;
        shelf.stops[shelf.count] = @intCast(if (side == .batch) start + whole.len else start);
        shelf.count += 1;
    }

    fn find(page: *const Page, id: u64, length: u64) ?[]const u8 {
        const whole = if (std.mem.findScalar(u64, page.batch.ids[0..page.batch.count], id)) |index|
            page.bytes[if (index == 0) 0 else page.batch.stops[index - 1]..page.batch.stops[index]]
        else if (std.mem.findScalar(u64, page.held.ids[0..page.held.count], id)) |index|
            page.bytes[page.held.stops[index]..if (index == 0) arena_bytes else page.held.stops[index - 1]]
        else
            return null;
        return if (whole.len == length) whole else null;
    }

    pub const Items = struct {
        view: *RequestPage,
        decoded: *page_items.Row,
        pub fn visit(items: *Items, row: *const page_items.Row) bool {
            const page = items.view.page.?;
            if (row.session_position.get() > batchLast(items.view)) return false;
            page.store(.batch, row, &page.items[page.items_end]);
            page.items_end += 1;
            return true;
        }
    };

    pub const Parts = struct {
        view: *RequestPage,
        decoded: *page_parts.Row,
        past: bool = false,
        pub fn visit(parts: *Parts, row: *const page_parts.Row) bool {
            const page = parts.view.page.?;
            if (row.session_position.get() > batchLast(parts.view)) {
                parts.past = true;
                return false;
            }
            page.store(.batch, row, &page.parts[page.parts_end]);
            page.parts_end += 1;
            return true;
        }
    };

    pub const Tools = struct {
        page: *Page,
        decoded: *ToolRow,
        pub fn visit(tools: *Tools, row: *const ToolRow) bool {
            const page = tools.page;
            page.store(.held, row, &page.tools[page.tools_end]);
            page.tools_end += 1;
            return true;
        }
    };

    pub const Results = struct {
        page: *Page,
        decoded: *group_results.Row,
        pub fn visit(results: *Results, row: *const group_results.Row) bool {
            const page = results.page;
            page.store(.batch, row, &page.results[page.results_end]);
            page.results_end += 1;
            return true;
        }
    };

    fn queueResults(page: *Page, a: *ReadAccess, view: *RequestPage, visitor: *Results) void {
        page.results_end = 0;
        page.results_next = 0;
        visitor.* = .{ .page = page, .decoded = page.decoded(group_results.Row) };
        a.readEach(group_results, .{
            .operation = view.binding.operation_id,
            .source = view.active_tool_group_source_id.?,
            .from = view.active_tool_group_count,
        }, result_batch, visitor);
    }

    fn queueParts(page: *Page, a: anytype, view: *RequestPage, keys: Keys, visitor: *Parts, first: u64, part: u64) void {
        page.parts_next = 0;
        page.parts_end = 0;
        page.parts_complete = false;
        visitor.* = .{ .view = view, .decoded = page.decoded(page_parts.Row) };
        a.readEach(page_parts, .{ .operation = view.binding.operation_id, .first = first, .part = part, .floor = keys.floor, .base = keys.base }, part_batch, visitor);
    }

    fn queueTools(page: *Page, a: anytype, view: *RequestPage, keys: Keys, visitor: *Tools, walk: ToolWalk, ordinal: u64) void {
        if (view.inline_readers == 0) page.held.count = 0;
        page.tools_end = 0;
        page.tools_walk = walk;
        page.tools_from = ordinal;
        page.tools_complete = false;
        visitor.* = .{ .page = page, .decoded = page.decoded(ToolRow) };
        if (walk.position == 0)
            a.readEach(set_tools, .{ .set = walk.set, .ordinal = ordinal }, tool_batch, visitor)
        else
            a.readEach(declared_tools, .{
                .operation = view.binding.operation_id,
                .set = walk.set,
                .ordinal = ordinal,
                .position = walk.position,
                .anchor = declarationAnchor(keys),
            }, tool_batch, visitor);
    }

    fn toolsReach(page: *const Page, walk: ToolWalk, ordinal: u64) bool {
        if (page.tools_walk.set != walk.set or page.tools_walk.position != walk.position or ordinal < page.tools_from) return false;
        return page.tools_complete or page.toolAt(ordinal) != null;
    }

    fn toolAt(page: *const Page, ordinal: u64) ?*const Tool {
        for (page.tools[0..page.tools_end]) |*tool| {
            if (tool.ordinal >= ordinal) return tool;
        }
        return null;
    }
};

fn historicalEntry(view: *RequestPage, row: *const historical_entries.Row) error{CorruptStore}!HistoricalEntry {
    const kind: HistoricalEntryKind = switch (row.entry_kind) {
        1 => .user,
        2 => .instruction,
        3 => .provider_output,
        4 => .operation,
        5 => .skill,
        6 => .agents_md,
        else => return error.CorruptStore,
    };
    if (kind == .operation) return .{
        .position = row.session_position.get(),
        .kind = .operation,
        .requested_model = row.model orelse return error.CorruptStore,
        .producer_wire = replay_wire.wireOf(row.provider orelse return error.CorruptStore, row.codec orelse return error.CorruptStore),
        .effort = row.effort,
        .tool_set_id = (row.tool_set_id orelse return error.CorruptStore).get(),
        .declares = row.declares orelse return error.CorruptStore,
    };
    var content: ?HistoricalContent = null;
    var input: ?HistoricalInput = null;
    var requested_model: ?Bounded(model_capability.max_model_bytes) = null;
    var producer_wire: ?replay_binding.Wire = null;
    var item_kind: ?OutputItemKind = null;
    if (kind == .provider_output) {
        if (row.consistent != true) return error.CorruptStore;
        const model = row.model orelse return error.CorruptStore;
        if (model.len == 0) return error.CorruptStore;
        item_kind = std.enums.fromInt(OutputItemKind, row.item_kind orelse return error.CorruptStore) orelse return error.CorruptStore;
        requested_model = model;
        producer_wire = replay_wire.wireOf(row.provider orelse return error.CorruptStore, row.codec orelse return error.CorruptStore);
    } else {
        if (row.consistent != true) return error.CorruptStore;
        switch (try content_domain.Field.maybe(row, "content") orelse return error.CorruptStore) {
            .unavailable => content = HistoricalContent.unavailable(view, ""),
            .present => |found| {
                const metadata = found.metadata;
                if (metadata.private) return error.CorruptStore;
                switch (try input_parts.Form.decode(metadata.form)) {
                    .bytes => content = .{ .view = view, .content_id = @intCast(found.content_id), .length = metadata.byte_length, .digest = metadata.digest },
                    .parts => {
                        if (kind != .user) return error.CorruptStore;
                        input = .{ .view = view, .value = try content_domain.Value.of(found.content_id, metadata.form, metadata.byte_length, metadata.digest) };
                    },
                }
            },
        }
    }
    return .{
        .position = row.session_position.get(),
        .kind = kind,
        .requested_model = requested_model,
        .producer_wire = producer_wire,
        .item_kind = item_kind,
        .sender = row.sender,
        .source_action = if (row.source_action) |action| source: {
            const session = row.source_session orelse return error.CorruptStore;
            if (!session_id.valid(session.slice())) return error.CorruptStore;
            break :source .{ .id = action.get(), .session = session.bytes, .ordinal_or_zero = if (row.source_ordinal) |ordinal| ordinal.get() else 0 };
        } else null,
        .content = content,
        .input = input,
    };
}

fn activateHistoricalToolGroup(view: *RequestPage) !?*const HistoricalEntry {
    const entry = if (view.next_tool_group) |*value| value else return null;
    view.active_tool_group_source_id = view.next_tool_group_source_id orelse return error.CorruptStore;
    view.active_tool_group_count = 0;
    view.active_tool_group_expected = view.next_tool_group_count;
    view.page.?.results_end = 0;
    view.page.?.results_next = 0;
    view.page.?.results_complete = false;
    return entry;
}

const HistoricalToolGroup = struct {
    position: u64,
    source_operation_id: u64,
};

const group_sources_from = "FROM model_call current JOIN model_call source @index(model_call_session_history) " ++
    "ON source.session_ref=current.session_ref WHERE current.operation_id=?1 AND source.operation_id>=?2 " ++
    "AND source.operation_id<current.operation_id AND source.admission_position>?3 AND " ++
    store_schema.resolutionIs("source.resolution_code", .tool_proposals) ++ " ORDER BY source.operation_id LIMIT " ++
    std.fmt.comptimePrint("{d}", .{group_batch});

const group_sources = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ outputSourceColumns("current.admission_position") ++ "," ++ reads_domain.expectedCallsSql("source.operation_id") ++ "," ++
        "(SELECT count(*) FROM model_output_item called WHERE called.operation_id=source.operation_id AND called.call_ordinal IS NOT NULL) AS called " ++ group_sources_from,
    .Args = struct { operation: u64, from: u64, floor: u64 },
    .Row = struct { operation_id: rsql.Positive, admission_position: rsql.Positive, output_item_count: u64, purpose: u8, complete: bool, expected: u64, called: u64 },
    .cardinality = .each,
});

fn actionCompleteSql(comptime action: []const u8) []const u8 {
    return "(" ++ action ++ ".background_position IS NOT NULL OR " ++ action ++ ".resolution_code IS NOT NULL)";
}

const group_calls = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH sources AS (SELECT source.operation_id " ++ group_sources_from ++ ") " ++
        "SELECT sources.operation_id AS source,item.call_ordinal AS ordinal,item.item_ordinal,item.item_kind," ++
        "" ++ rules.render(tool_fulfillment.position("item", "action")) ++ " AS accepted_position," ++
        "CASE WHEN (item.rejection_code IS NOT NULL OR (" ++ actionCompleteSql("action") ++ " AND " ++
        "action.session_ref=op.session_ref AND action.tool_kind=item.action_kind)) AND served.call_name_content_id=item.name_content_id " ++
        "AND served.call_id_content_id=item.call_id_content_id AND served.call_arguments_content_id=item.arguments_content_id THEN 1 ELSE 0 END AS outcome_consistent," ++
        "result.private AS result_private," ++ reads_domain.proposal_columns ++ " " ++
        "FROM sources JOIN model_output_item item ON item.operation_id=sources.operation_id AND item.item_kind=3 AND item.call_ordinal IS NOT NULL " ++
        "LEFT JOIN conversation_entry served @index(conversation_entry_item) ON served.source_operation_id=item.operation_id AND served.source_item_ordinal=item.item_ordinal " ++
        reads_domain.proposal_joins ++
        content_domain.Field.join("result", rules.render(tool_fulfillment.content("item", "action"))) ++
        "WHERE sources.operation_id>?2 OR item.call_ordinal>=?4 " ++
        "ORDER BY sources.operation_id,item.call_ordinal LIMIT " ++ std.fmt.comptimePrint("{d}", .{Page.call_batch}),
    .Args = struct { operation: u64, from: u64, floor: u64, call: u64 },
    .Row = GroupCallRow,
    .cardinality = .each,
});

const GroupCallRow = struct {
    source: rsql.Positive,
    ordinal: u64,
    item_ordinal: ?u64,
    item_kind: ?u64,
    accepted_position: ?rsql.Positive,
    outcome_consistent: bool,
    result_private: ?bool,
    operation_id: ?rsql.Positive,
    turn_id: ?rsql.Positive,
    call_ordinal: ?u64,
    action_id: ?rsql.Positive,
    rejection_code: ?tool_proposal.Rejection,
    name_content_id: ?rsql.Positive,
    call_id_content_id: ?rsql.Positive,
    arguments_content_id: ?rsql.Positive,
    consistent: bool,
    field_metadata: ?activity_read.FieldCertificate.Bytes,
    length0: ?u64,
    digest0: ?[32]u8,
    private0: ?bool,
    length1: ?u64,
    digest1: ?[32]u8,
    private1: ?bool,
    length2: ?u64,
    digest2: ?[32]u8,
    private2: ?bool,
};

const group_bounds = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT current.admission_position AS boundary," ++
        "(SELECT max(last.operation_id) FROM model_call last @index(model_call_session_history) " ++
        "WHERE last.session_ref=current.session_ref AND last.operation_id<current.operation_id) AS last_source " ++
        "FROM model_call current WHERE current.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = struct { boundary: rsql.Positive, last_source: ?rsql.Positive },
    .cardinality = .optional,
});

const GroupRead = struct {
    bounds: group_bounds.Result,
    sources: Sources,
    calls: Calls,

    const Sources = struct {
        view: *RequestPage,
        rows: usize = 0,

        pub fn visit(sources: *Sources, row: *const group_sources.Row) bool {
            const page = sources.view.page.?;
            const scan = &sources.view.group_scan;
            const source = row.operation_id.get();
            const resumed = source == scan.source;
            page.groups[page.groups_end] = .{
                .source = source,
                .expected = row.expected,
                .called = row.called,
                .whole = row.complete and row.output_item_count != 0,
                .seen = if (resumed) scan.calls else 0,
                .position = if (resumed) scan.position else 0,
                .last_item = if (resumed) scan.last_item else null,
            };
            page.groups_end += 1;
            sources.rows += 1;
            return true;
        }
    };

    const Calls = struct {
        view: *RequestPage,
        decoded: *GroupCallRow,
        index: usize = 0,
        rows: usize = 0,
        failed: bool = false,

        pub fn visit(calls: *Calls, row: *const GroupCallRow) bool {
            calls.take(row) catch {
                calls.failed = true;
                return false;
            };
            return true;
        }

        fn take(calls: *Calls, row: *const GroupCallRow) error{CorruptStore}!void {
            const page = calls.view.page.?;
            calls.rows += 1;
            const source = row.source.get();
            while (calls.index < page.groups_end and page.groups[calls.index].source != source) {
                if (page.groups[calls.index].seen != page.groups[calls.index].expected) return error.CorruptStore;
                calls.index += 1;
            }
            if (calls.index == page.groups_end) return error.CorruptStore;
            const group = &page.groups[calls.index];
            const item = row.item_ordinal orelse return error.CorruptStore;
            if (row.ordinal != group.seen or group.seen == group.expected or row.item_kind != 3) return error.CorruptStore;
            if (group.last_item) |last| if (item <= last) return error.CorruptStore;
            try reads_domain.certifyCall(row);
            if ((row.operation_id orelse return error.CorruptStore).get() != source or row.call_ordinal != row.ordinal) return error.CorruptStore;
            if (!row.outcome_consistent or (row.result_private orelse false)) return error.CorruptStore;
            group.position = @max(group.position, (row.accepted_position orelse return error.CorruptStore).get());
            group.last_item = item;
            group.seen += 1;
        }
    };

    const corrupt = .{
        .{ group_sources, error.CorruptStore },
        .{ group_calls, error.CorruptStore },
    };

    fn queue(read: *GroupRead, a: anytype, view: *RequestPage, keys: Keys) void {
        const page = view.page.?;
        const scan = &view.group_scan;
        page.groups_end = 0;
        page.groups_next = 0;
        const operation = view.binding.operation_id;
        const from = if (scan.source != 0) scan.source else view.tool_group_source_cursor + 1;
        read.sources = .{ .view = view };
        read.calls = .{ .view = view, .decoded = page.decoded(GroupCallRow) };
        a.read(group_bounds, .{ .operation = operation }, &read.bounds);
        a.readEach(group_sources, .{ .operation = operation, .from = from, .floor = keys.floor }, group_batch, &read.sources);
        a.readEach(group_calls, .{ .operation = operation, .from = from, .floor = keys.floor, .call = scan.calls }, Page.call_batch, &read.calls);
    }

    fn discard(view: *RequestPage) void {
        view.page.?.groups_end = 0;
    }

    fn finish(read: *const GroupRead, view: *RequestPage) error{CorruptStore}!void {
        errdefer discard(view);
        const page = view.page.?;
        const scan = &view.group_scan;
        scan.* = .{};
        const bounds = read.bounds orelse {
            if (page.groups_end != 0) return error.CorruptStore;
            scan.done = true;
            return;
        };
        if (read.calls.failed) return error.CorruptStore;
        const cut = read.calls.rows == Page.call_batch;
        for (page.groups[0..page.groups_end], 0..) |*group, index| {
            if (group.called != group.expected) return error.CorruptStore;
            if (group.seen != group.expected) {
                if (!cut or index < read.calls.index) return error.CorruptStore;
                scan.* = .{ .source = group.source, .calls = group.seen, .position = group.position, .last_item = group.last_item };
                page.groups_end = index;
                return;
            }
            if (!group.whole or group.expected == 0 or group.position == 0 or group.position >= bounds.boundary.get()) return error.CorruptStore;
        }
        if (read.sources.rows < group_batch) {
            scan.done = true;
            scan.passed = if (bounds.last_source) |last| last.get() else 0;
        }
    }
};

fn readNextHistoricalToolGroup(a: *ReadAccess, view: *RequestPage, after_position: u64) !?HistoricalToolGroup {
    const page = view.page.?;
    const scan = &view.group_scan;
    if (page.groups_next == page.groups_end and !scan.done) {
        var groups: GroupRead = undefined;
        groups.queue(a, view, keysOf(view));
        var read: BatchRead = undefined;
        const rides = needsBatch(view, after_position);
        if (rides) read.queue(a, view, keysOf(view), view.aheadWalk(), after_position);
        store_access.runNamed(a, BatchRead.corrupt ++ GroupRead.corrupt, error.HistoricalEntryReadFailed) catch |err| {
            GroupRead.discard(view);
            if (rides) read.discard(view);
            return err;
        };
        const batch: anyerror!void = if (rides) read.finish(view, after_position) else {};
        try groups.finish(view);
        try batch;
        if (page.groups_end == 0 and !scan.done) return error.HistoricalPending;
    }
    if (page.groups_next == page.groups_end) {
        view.tool_group_source_cursor = @max(view.tool_group_source_cursor, scan.passed);
        return null;
    }
    const group = &page.groups[page.groups_next];
    page.groups_next += 1;
    view.next_tool_group_count = group.expected;
    return .{ .position = group.position, .source_operation_id = group.source };
}

fn outputAt(view: *RequestPage, position: u64) error{CorruptStore}!HistoricalOutput {
    const page = view.page orelse return error.CorruptStore;
    const row = for (page.items[0..page.items_end]) |*item| {
        if (item.session_position.get() == position) break item;
    } else return error.CorruptStore;
    const kind = std.enums.fromInt(OutputItemKind, row.item_kind) orelse return error.CorruptStore;
    const phase = std.enums.fromInt(output_format.NeutralPhase, row.phase) orelse return error.CorruptStore;
    if (row.part_count != 0 and kind != .reasoning and kind != .message) return error.CorruptStore;
    const name = try content_domain.Field.maybe(row, "name");
    if ((name != null) != (kind == .function_call)) return error.CorruptStore;
    const message = try content_domain.Field.maybe(row, "message");
    if ((message != null) != (kind == .message)) return error.CorruptStore;
    var text: ?RequestPage.MessageText = null;
    if (message) |field| text = switch (field) {
        .present => |found| whole: {
            const content = try viewContent(view, found.content_id, &found.metadata, false);
            if (content.length == 0 and !std.mem.eql(u8, &content.digest, &content_string.digest(""))) return error.CorruptStore;
            break :whole .{ .content_id = content.content_id, .length = content.length, .digest = content.digest };
        },
        .unavailable => .{ .content_id = 0, .length = 0, .digest = content_string.digest(""), .unavailable = true },
    };
    var call: ?[3]HistoricalContent = null;
    if (name) |field| call = .{
        try HistoricalContent.of(view, field, false, ""),
        try HistoricalContent.of(view, try content_domain.Field.maybe(row, "call_id") orelse return error.CorruptStore, false, ""),
        try HistoricalContent.of(view, try content_domain.Field.maybe(row, "arguments") orelse return error.CorruptStore, false, "{}"),
    };
    const bag = try HistoricalContent.bagOf(view, row);
    view.output_parts = .{ .position = position, .operation_id = row.operation_id.get(), .item_ordinal = row.item_ordinal, .kind = kind, .count = row.part_count, .text = text };
    return .{
        .kind = kind,
        .phase = phase,
        .omit_reasoning_text = row.replay_omits_reasoning_text,
        .bag = bag,
        .call = call,
    };
}

fn partsExhausted(view: *RequestPage) bool {
    const position = view.output_parts.?.position;
    const page = view.page.?;
    while (page.parts_next < page.parts_end and page.parts[page.parts_next].session_position.get() < position) page.parts_next += 1;
    return page.parts_next == page.parts_end and !page.parts_complete;
}

pub fn messagePartFrom(a: *ReadAccess, view: *RequestPage) !RequestPage.MessageProgress {
    return switch (try view.message_cursor.?.value.step(a)) {
        .raw, .certified => .pending,
        .rows => rows: {
            try store_access.runAs(a, error.CorruptStore);
            break :rows .pending;
        },
        .done => .{ .ready = null },
        .part => |part| ready: {
            const value = view.page.?.messagePart();
            value.* = .{
                .kind = part.kind,
                .content = .{ .view = view, .content_id = @intCast(part.content_id), .length = part.reference.length, .digest = part.reference.digest },
            };
            break :ready .{ .ready = value };
        },
    };
}

fn readHistoricalParts(self: *Store, view: *RequestPage) !void {
    return self.queue().run(readHistoricalPartsHeld, .{ self, view });
}

fn readHistoricalPartsHeld(self: *Store, view: *RequestPage) !void {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, partsFrom(&access, view));
}

fn partsFrom(a: *ReadAccess, view: *RequestPage) !void {
    const cursor = &view.output_parts.?;
    const page = view.page.?;
    var parts: Page.Parts = undefined;
    page.queueParts(a, view, keysOf(view), &parts, cursor.position, cursor.next);
    try store_access.runAs(a, error.HistoricalEntryReadFailed);
    page.parts_complete = parts.past or page.parts_end < Page.part_batch;
}

fn nextPart(view: *RequestPage) error{CorruptStore}!?HistoricalPart {
    const cursor = &view.output_parts.?;
    const page = view.page.?;
    const row = if (page.parts_next < page.parts_end and page.parts[page.parts_next].session_position.get() == cursor.position)
        &page.parts[page.parts_next]
    else {
        if (cursor.next != cursor.count) return error.CorruptStore;
        if (cursor.text) |text| if (!text.unavailable and text.next != text.length) return error.CorruptStore;
        view.output_parts = null;
        return null;
    };
    if (cursor.next == cursor.count or row.part_ordinal != cursor.next) return error.CorruptStore;
    const array = std.enums.fromInt(output_format.PartArray, row.part_array) orelse return error.CorruptStore;
    const kind = std.enums.fromInt(output_format.PartKind, row.part_kind) orelse return error.CorruptStore;
    if (!partFits(cursor.kind, array, kind)) return error.CorruptStore;
    const text: ?HistoricalContent = switch (kind) {
        .opaque_block => if (row.text_length != null or row.own_ref != null) return error.CorruptStore else null,
        .output_text, .refusal => ranged: {
            const length = row.text_length orelse return error.CorruptStore;
            const whole = &cursor.text.?;
            if (row.own_ref != null) return error.CorruptStore;
            if (whole.unavailable) break :ranged HistoricalContent.unavailable(view, "");
            if (length > whole.length - whole.next) return error.CorruptStore;
            defer whole.next += length;
            break :ranged .{ .view = view, .content_id = whole.content_id, .length = length, .digest = whole.digest, .text_start = whole.next };
        },
        .summary_text, .reasoning_text => if (row.text_length != null) return error.CorruptStore else try HistoricalContent.of(
            view,
            try content_domain.Field.maybe(row, "own") orelse return error.CorruptStore,
            null,
            "",
        ),
    };
    const neutral = cursor.replay == .neutral;
    const bag_field = try content_domain.Field.of(row, "bag");
    const bag = if (neutral) null else try HistoricalContent.bagOf(view, row);
    if (kind == .opaque_block and bag == null and !neutral and bag_field == .present) return error.CorruptStore;
    if (array != cursor.array) {
        if (cursor.closed[@backingInt(array) - 1]) return error.CorruptStore;
        if (cursor.array != .none) cursor.closed[@backingInt(cursor.array) - 1] = true;
        cursor.array = array;
    }
    cursor.next += 1;
    page.parts_next += 1;
    return .{ .array = array, .kind = kind, .text = text, .bag = bag };
}

fn partFits(item: OutputItemKind, array: output_format.PartArray, kind: output_format.PartKind) bool {
    return switch (item) {
        .message => array == .content and (kind == .opaque_block or kind == .output_text or kind == .refusal),
        .reasoning => switch (array) {
            .summary => kind == .opaque_block or kind == .summary_text,
            .content => kind == .opaque_block or kind == .reasoning_text,
            .none => false,
        },
        .function_call, .compaction, .web_search_call => false,
    };
}

fn readHistoricalToolResult(
    self: *Store,
    view: *RequestPage,
) !?HistoricalToolResult {
    return self.queue().run(readHistoricalToolResultHeld, .{ self, view });
}

fn readHistoricalToolResultHeld(
    self: *Store,
    view: *RequestPage,
) !?HistoricalToolResult {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, nextGroupResult(&access, view));
}

const output_reference = rules.render(tool_fulfillment.content("tool_call", "action"));

const group_results = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool_call.call_ordinal," ++ content_domain.Field.columns("call_id", "tool_call.call_id_content_id") ++ "," ++ pageBytesSql("call_id", "call_id_bytes") ++ "," ++
        content_domain.Field.columns("output", output_reference) ++ "," ++ pageBytesSql("output", "output_bytes") ++ " " ++
        "FROM model_call current " ++
        "CROSS JOIN model_call source ON source.operation_id=?2 AND source.session_ref=current.session_ref " ++
        "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=source.operation_id AND tool_call.item_kind=3 LEFT JOIN action_operation action " ++
        "ON action.parent_operation_id=tool_call.operation_id AND action.call_ordinal=tool_call.call_ordinal " ++
        content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++ content_domain.Field.join("output", output_reference) ++
        "WHERE current.operation_id=?1 AND " ++ store_schema.resolutionIs("source.resolution_code", .tool_proposals) ++ " " ++
        "AND " ++ rules.render(tool_fulfillment.position("tool_call", "action")) ++ "<current.admission_position " ++
        "AND tool_call.call_ordinal>=?3 ORDER BY tool_call.call_ordinal LIMIT " ++ std.fmt.comptimePrint("{d}", .{result_batch}),
    .Args = struct { operation: u64, source: u64, from: u64 },
    .Row = struct {
        call_ordinal: u64,
        call_id_ref: ?rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        call_id_form: ?u8,
        call_id_bytes: ?InlineBytes,
        output_ref: ?rsql.Positive,
        output_length: ?u64,
        output_digest: ?[32]u8,
        output_private: ?bool,
        output_form: ?u8,
        output_bytes: ?InlineBytes,
    },
    .cardinality = .each,
});

fn nextGroupResult(a: *ReadAccess, view: *RequestPage) !?HistoricalToolResult {
    std.debug.assert(view.active_tool_group_source_id != null);
    const page = view.page.?;
    if (page.results_next == page.results_end and !page.results_complete) {
        var results: Page.Results = undefined;
        page.queueResults(a, view, &results);
        try store_access.runAs(a, error.HistoricalEntryReadFailed);
        page.results_complete = page.results_end < result_batch;
    }
    if (page.results_next == page.results_end) {
        if (view.active_tool_group_count != view.active_tool_group_expected) return error.CorruptStore;
        view.active_tool_group_source_id = null;
        view.active_tool_group_count = 0;
        return null;
    }
    const row = &page.results[page.results_next];
    if (row.call_ordinal != view.active_tool_group_count or view.active_tool_group_count >= view.active_tool_group_expected)
        return error.CorruptStore;
    const call_id = try HistoricalContent.of(view, try content_domain.Field.maybe(row, "call_id") orelse return error.CorruptStore, false, "");
    var input: ?HistoricalInput = null;
    var output: ?HistoricalContent = null;
    switch (try content_domain.Field.maybe(row, "output") orelse return error.CorruptStore) {
        .present => |found| {
            if (found.metadata.private) return error.CorruptStore;
            const value = try found.value();
            if (value.reference == .parts) input = .{ .view = view, .value = value } else output = try viewContent(view, found.content_id, &found.metadata, false);
        },
        .unavailable => output = HistoricalContent.unavailable(view, ""),
    }
    page.results_next += 1;
    view.active_tool_group_count += 1;
    return .{ .call_id = call_id, .output = output, .input = input };
}

fn viewContent(view: *RequestPage, content_id: u64, row: *const content_metadata.Row, private: ?bool) error{CorruptStore}!HistoricalContent {
    if (private) |want| if (row.private != want) return error.CorruptStore;
    return .{ .view = view, .content_id = @intCast(content_id), .length = row.byte_length, .digest = row.digest };
}

test "the current call declares what its set adds over the latest earlier call, or its whole set when that call is before the anchor or absent" {
    const cases = [_]struct { previous: ?u64, anchor: u64, after_previous: bool, alone: bool, declares: bool }{
        .{ .previous = null, .anchor = 0, .after_previous = false, .alone = true, .declares = true },
        .{ .previous = null, .anchor = 0, .after_previous = true, .alone = false, .declares = false },
        .{ .previous = 4, .anchor = 0, .after_previous = false, .alone = true, .declares = false },
        .{ .previous = 4, .anchor = 4, .after_previous = true, .alone = false, .declares = true },
        .{ .previous = 4, .anchor = 5, .after_previous = false, .alone = true, .declares = true },
        .{ .previous = 4, .anchor = 5, .after_previous = true, .alone = false, .declares = false },
    };
    for (cases) |case| {
        const facts: RequestPage.CurrentDeclares = .{ .after_previous = case.after_previous, .alone = case.alone, .previous_position = case.previous };
        try std.testing.expectEqual(case.declares, facts.of(case.anchor));
    }
}
