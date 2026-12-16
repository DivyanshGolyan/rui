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
const packed_parts = @import("../../packed_parts.zig");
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

    fn bagOf(view: *RequestPage, field: content_domain.Field) error{CorruptStore}!?HistoricalContent {
        const bag = switch (field) {
            .present => |found| try viewContent(view, found.content_id, &found.metadata, true),
            .unavailable => return null,
        };
        return if (bag.length == 0) null else bag;
    }
};

pub const ModelOperationKind = output_format.ModelOperationKind;

pub const HistoricalSettings = struct {
    saved_prefix: ?PrefixSeal = null,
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
        return compaction_writer.hostWrote(false, settings.codec, settings.compaction_instructions != null);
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
    tool_group_source: ?u64 = null,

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
    read_ahead: bool = false,
    scan_after: u64 = 0,
    active_tool_group_source_id: ?u64 = null,
    active_tool_group_count: u64 = 0,
    active_tool_group_item: ?u64 = null,
    active_tool_group_items: u64 = 0,
    outputs_validated: bool = false,
    output_frontier: ?u64 = null,
    selected_base: u64 = 0,
    floor: Floor = .{},
    anchor: ?u64 = null,
    output_boundary: u64 = 0,
    current_declares: bool = true,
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
    compound_inputs: ?bool = null,
    session_head: ?rsql.SessionHead = null,
    message_cursor: ?Mapped(content_parts.Cursor) = null,
    resumes_from: ?Resume = null,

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

    fn startBatch(view: *RequestPage) void {
        const page = view.page.?;
        view.entries_next = 0;
        view.entries_end = 0;
        view.entries_done_after = null;
        if (view.inline_readers == 0) page.shelve(.batch, 0);
        page.items_end = 0;
        page.parts_next = 0;
        page.parts_end = 0;
        page.results_prefetched = 0;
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
        if (!self.current_declares) return null;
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
        if (self.compound_inputs == null) _ = try self.ask(.{ .settings = out });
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
        std.debug.assert(self.active and self.session_head != null);
        _ = try self.ask(.{ .record_seal = seal.* });
    }

    pub fn admissionPosition(self: *const RequestPage) u64 {
        std.debug.assert(self.active and self.outputs_validated);
        return self.output_boundary;
    }

    pub fn resumeKeys(self: *const RequestPage) Keys {
        std.debug.assert(self.active and self.output_frontier != null);
        return self.keys();
    }

    fn keys(view: *const RequestPage) Keys {
        return .{ .floor = view.floor.position, .first_message = view.floor.first_message, .base = view.selected_base, .anchor = view.anchor };
    }

    fn dropReadAhead(view: *RequestPage) void {
        if (view.page) |page| page.results_prefetched = 0;
        view.read_ahead = false;
        view.entries_end = 0;
        view.entries_done_after = null;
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
        std.debug.assert(reference.belongsTo(self));
        const first = reference.text_start orelse 0;
        out.* = .{
            .view = self,
            .reference = reference,
            .window = .of(reference.content_id, .{ .length = first + reference.length, .digest = reference.digest }, .request),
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
        page.scratch = null;
        page.scratch_owner = null;
        page.items_end = 0;
        page.parts_next = 0;
        page.parts_end = 0;
        page.tools_end = 0;
        page.tools_walk = .{};
        page.tools_from = 0;
        page.tools_complete = false;
        page.results_end = 0;
        page.results_next = 0;
        page.results_complete = true;
        page.results_prefetched = 0;
        page.batch.count = 0;
        page.held.count = 0;
        page.room = .{};
        page.refreshRoom();
        self.page = page;
    }

    fn bindRows(self: *RequestPage, owner: *Store) error{OutOfMemory}!void {
        const page = self.page.?;
        if (page.scratch != null) return;
        page.scratch = try owner.acquireRequestRows();
        page.scratch_owner = owner;
    }

    fn pageBytes(self: *RequestPage, reference: HistoricalContent) ?[]const u8 {
        const page = self.page orelse return null;
        const whole = if (reference.text_start != null) self.output_parts.?.text.?.length else reference.length;
        return page.find(@intCast(reference.content_id), whole);
    }

    pub fn close(self: *RequestPage) void {
        std.debug.assert(self.active and self.readers == 0);
        if (self.page) |page| {
            if (page.scratch_owner) |owner| owner.releaseRequestRows();
            std.heap.c_allocator.rawFree(std.mem.asBytes(page), .of(Page), @returnAddress());
        }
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
    description_bytes: rsql.Spill,
    input_schema_ref: rsql.Positive,
    input_schema_length: ?u64,
    input_schema_digest: ?[32]u8,
    input_schema_private: ?bool,
    input_schema_form: ?u8,
    input_schema_bytes: rsql.Spill,
};

const declared_tools = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT 0 AS slot," ++ tool_columns ++ "FROM model_call current JOIN " ++ declared_members_from ++ " " ++ tool_texts ++
        "WHERE current.operation_id=?1 AND member.ordinal>=?3 AND " ++ declaredMembersWhere("?2", previousToolSetSql("current.session_ref", "?4", "?5")) ++ " ORDER BY member.ordinal " ++
        std.fmt.comptimePrint("LIMIT {d}", .{tool_batch}),
    .Args = struct { operation: u64, set: u64, ordinal: u64, position: u64, anchor: u64 },
    .Row = set_tools.Row,
    .cardinality = .each,
});

const tool_rows = tool_batch * max_starts;

const set_tools = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT k.slot," ++ tool_columns ++ "FROM @rows(?1) k JOIN tool_set_member member ON member.tool_set_id=k.tool_set AND member.ordinal>=k.ordinal AND member.ordinal<k.ordinal+" ++ std.fmt.comptimePrint("{d} ", .{tool_batch}) ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++ tool_texts ++ "ORDER BY 1,member.ordinal " ++ std.fmt.comptimePrint("LIMIT {d}", .{tool_rows}),
    .Args = rsql.RowListOf(struct { slot: u64, tool_set: u64, ordinal: u64 }, max_starts),
    .Row = WithBoundary(struct { slot: u64 }, ToolRow),
    .cardinality = .each,
});

fn readTools(self: *Store, view: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !void {
    return self.queue().run(readToolsHeld, .{ self, view, walk, ordinal });
}

fn readToolsHeld(self: *Store, view: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !void {
    try view.bindRows(self);
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, toolsFrom(&access, view, walk, ordinal));
}

fn toolsFrom(a: *ReadAccess, view: *RequestPage, walk: Page.ToolWalk, ordinal: u64) !void {
    const page = view.page.?;
    var tools: Page.Tools = undefined;
    page.queueTools(a, view, view.keys(), &tools, walk, ordinal);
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
    try view.bindRows(self);
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.attempt_binding, settingsOf(&access, view, out));
}

const SettingsRow = struct {
    turn_id: i64,
    attempt_ordinal: i64,
    resolved: bool,
    interrupted: bool,
    model: Bounded(model_capability.max_model_bytes),
    tool_set_id: rsql.Positive,
    member_count: u64,
    provider_count: u64,
    provider: connection.Name,
    session: rsql.SessionHead,
    parent_ref: ?Bounded(session_id.max_reference_bytes),
    workspace: Bounded(workspace_path.max_bytes),
    compaction_trigger: ?u64,
    output_reservation: ?u64,
    output_limit: u32,
    reasoning_effort: ?model_capability.ReasoningEffort,
    effort_update: bool,
    codec: Bounded(40),
    plain_codec: bool,
    purpose: u8,
    starting_effort: ?model_capability.ReasoningEffort,
    prefix_seal: ?[prefix_seal.encoded_bytes]u8,
    instructions_ref: rsql.Positive,
    instructions_length: ?u64,
    instructions_digest: ?[32]u8,
    instructions_private: ?bool,
    instructions_form: ?u8,
    instructions_bytes: rsql.Spill,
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
};

fn historicalSettings(comptime first: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT " ++ (if (first) "k.slot," else "") ++ model_settlement_domain.standing_columns ++ ",r.model,o.tool_set_id AS tool_set_id,tool_set.member_count," ++
            tool_set.providerCountSql("tool_set") ++ " AS provider_count,r.provider," ++ rsql.session_head_columns ++ ",s.parent_ref,r.workspace,o.compaction_trigger,o.output_reservation,o.output_limit," ++
            operation_effort.effectiveSql("o") ++ " AS reasoning_effort,(" ++ operation_effort.emittedSql("o") ++ ") AS effort_update,r.codec,r.codec_options IS NULL AS plain_codec,o.purpose," ++
            "o.starting_effort,state.prefix_seal," ++
            content_domain.Field.columns("instructions", "baseline.instructions_content_id") ++ "," ++ pageBytesSql("instructions", "instructions_bytes") ++ "," ++
            content_domain.Field.columns("output_schema", "r.output_schema_content_id") ++ "," ++
            content_domain.Field.columns("summary_instructions", "summary_instructions.content_id") ++
            (if (first) "," ++ stored_boundary_columns else " ") ++
            (if (first) "FROM @rows(?1) k JOIN model_call o ON o.operation_id=k.operation " else "FROM model_call o ") ++
            "JOIN session s ON s.session_ref=o.session_ref JOIN session_state state ON state.session_ref=o.session_ref " ++
            "JOIN session_state s_state ON s_state.session_ref=o.session_ref JOIN session_revision r ON r.session_ref=o.session_ref " ++
            "AND r.revision=o.settings_revision JOIN tool_set ON tool_set.tool_set_id=o.tool_set_id JOIN session_revision baseline ON baseline.session_ref=o.session_ref AND baseline.revision=1 " ++
            content_domain.Field.join("instructions", "baseline.instructions_content_id") ++ content_domain.Field.join("output_schema", "r.output_schema_content_id") ++
            content_domain.Field.join("summary_instructions", "r.compaction_instructions_content_id") ++
            (if (first) stored_boundary_joins else "WHERE o.operation_id=?1"),
        .Args = if (first) rsql.RowListOf(struct { slot: u64, operation: u64 }, max_starts) else struct { operation: u64 },
        .Row = if (first) WithBoundary(struct { slot: u64 }, WithBoundary(SettingsRow, StoredBoundary)) else SettingsRow,
        .cardinality = .each,
    });
}

const historical_settings = historicalSettings(true);
const settings_only = historicalSettings(false);

fn settingsOf(a: *ReadAccess, view: *RequestPage, out: *HistoricalSettings) !void {
    if (view.output_frontier != null and view.compound_inputs == null) return walkBoundary(a, view);
    var read: SettingsRead = .init(view, out, &a.store.selector);
    var starts: Starts = .{};
    if (read.first) starts.add(&read) else read.repeat.queue(&read, a);
    starts.queue(a);
    try store_access.runAs(a, error.OperationReadFailed);
    if (read.standing == null) {
        _ = try model_settlement_domain.attemptKind(a, view.binding);
        return error.CorruptStore;
    }
    try read.settle(starts.cutOf(&read));
    if (view.compound_inputs == null) return walkBoundary(a, view);
}

fn walkBoundary(a: *ReadAccess, view: *RequestPage) !void {
    view.outputs_validated = false;
    if (!try checkOutputsStep(a, view)) return error.CorruptStore;
}

pub const RequestStart = struct {
    view: *RequestPage,
    settings: *HistoricalSettings,
    remembered: ?Remembered = null,
    opened: bool = false,

    pub const Remembered = struct {
        context: *anyopaque,
        of: *const fn (context: *anyopaque, session: []const u8) ?Resume,
    };

    pub fn reserve(start: RequestStart) bool {
        start.view.* = .{ .binding = undefined, .active = false };
        start.view.allocatePage() catch return false;
        return true;
    }

    pub fn open(start: RequestStart, binding: AttemptBinding) bool {
        const reserved = start.view.page;
        start.view.open(binding);
        start.view.page = reserved;
        start.view.allocatePage() catch {
            start.view.close();
            return false;
        };
        return true;
    }

    pub fn unasked(start: RequestStart) bool {
        if (start.view.read != null) return false;
        start.view.allocatePage() catch return false;
        return true;
    }

    pub fn release(start: RequestStart) void {
        const view = start.view;
        if (view.active) return;
        const page = view.page orelse return;
        std.debug.assert(page.scratch == null);
        std.heap.c_allocator.rawFree(std.mem.asBytes(page), .of(Page), @returnAddress());
        view.page = null;
    }

    pub fn handOver(from: RequestStart, to: RequestStart) void {
        const view = from.view;
        std.debug.assert(view.active and view.readers == 0 and view.inline_readers == 0 and view.message_cursor == null and view.output_parts == null);
        to.view.* = view.*;
        to.settings.* = from.settings.*;
        rebind(to.settings, to.view);
        for (to.view.entries[0..to.view.entries_end]) |*entry| rebind(entry, to.view);
        if (to.view.read) |read| switch (read.question) {
            .settings => |out| if (out == from.settings) {
                read.question = .{ .settings = to.settings };
            },
            else => {},
        };
        view.active = false;
        view.page = null;
    }

    fn rebind(holder: anytype, view: *RequestPage) void {
        const Holder = @TypeOf(holder.*);
        inline for (@typeInfo(Holder).@"struct".field_names) |name| switch (@FieldType(Holder, name)) {
            HistoricalContent, HistoricalInput => @field(holder, name).view = view,
            ?HistoricalContent, ?HistoricalInput => if (@field(holder, name)) |*value| {
                value.view = view;
            },
            else => {},
        };
    }

    pub fn resumeFor(start: RequestStart, session: []const u8) void {
        const remembered = start.remembered orelse return;
        start.view.resumes_from = remembered.of(remembered.context, session);
    }
};

pub const Resume = struct {
    after_position: u64,
    keys: Keys,
    tool_set: u64,
    tools: RequestPage.ToolsAhead,
};

const ReadAhead = struct {
    from: Resume,
    batch: BatchRead = undefined,

    fn walk(ahead: *const ReadAhead) ?Page.ToolWalk {
        return switch (ahead.from.tools) {
            .none, .declared => null,
            .all => .{ .set = ahead.from.tool_set, .position = 0 },
        };
    }

    fn settle(ahead: *ReadAhead, view: *RequestPage, cut: StartCut) void {
        view.read_ahead = true;
        const from = &ahead.from;
        if (cut.tools) {
            view.page.?.tools_walk = .{};
            ahead.batch.ahead = false;
        }
        const kept = !cut.entries and std.meta.eql(from.keys, view.keys()) and kept: {
            ahead.batch.finish(view, from.after_position) catch break :kept false;
            break :kept true;
        };
        if (!kept) {
            ahead.batch.discard(view);
            return view.dropReadAhead();
        }
        view.scan_after = from.after_position;
    }
};

const StartCut = struct { entries: bool = false, tools: bool = false };

fn Keyed(comptime Member: type, comptime cap: u64, comptime limit: u64) type {
    return struct {
        members: [max_starts]?*Member = @splat(null),
        taken: [max_starts]u64 = @splat(0),
        rows: u64 = 0,
        last: usize = 0,
        failed: bool = false,

        fn room(keyed: *@This()) *rsql.Spill.Room {
            for (keyed.members) |member| if (member) |found| return found.spillRoom();
            unreachable;
        }

        fn route(keyed: *@This(), slot: u64) ?*Member {
            keyed.rows += 1;
            if (slot >= max_starts or keyed.members[slot] == null) {
                keyed.failed = true;
                return null;
            }
            keyed.last = slot;
            if (keyed.taken[slot] == cap) return null;
            keyed.taken[slot] += 1;
            return keyed.members[slot].?;
        }

        fn cut(keyed: *const @This(), slot: usize) bool {
            return keyed.members[slot] != null and keyed.rows >= limit and (slot > keyed.last or (slot == keyed.last and keyed.taken[slot] < cap));
        }
    };
}

test "a keyed read keeps each member's rows up to its cap, and a member the shared limit may have cut reads alone" {
    const Member = struct { rows: u64 = 0 };
    const cases = [_]struct { slots: []const u64, cut: [3]bool, kept: [3]u64 }{
        .{ .slots = &.{ 0, 0, 1 }, .cut = .{ false, false, false }, .kept = .{ 2, 1, 0 } },
        .{ .slots = &.{ 0, 0, 0, 1, 1, 2 }, .cut = .{ false, false, true }, .kept = .{ 2, 2, 1 } },
        .{ .slots = &.{ 0, 0, 1, 1, 1, 1 }, .cut = .{ false, false, true }, .kept = .{ 2, 2, 0 } },
        .{ .slots = &.{ 0, 1, 1, 1, 1, 1 }, .cut = .{ false, false, true }, .kept = .{ 1, 2, 0 } },
        .{ .slots = &.{ 0, 0, 0, 0, 0, 0 }, .cut = .{ false, true, true }, .kept = .{ 2, 0, 0 } },
    };
    for (cases) |case| {
        var members: [3]Member = .{ .{}, .{}, .{} };
        var keyed: Keyed(Member, 2, 6) = .{};
        for (&members, 0..) |*member, slot| keyed.members[slot] = member;
        for (case.slots) |slot| if (keyed.route(slot)) |member| {
            member.rows += 1;
        };
        try std.testing.expect(!keyed.failed);
        for (members, case.cut, case.kept, 0..) |member, cut, kept, slot| {
            try std.testing.expectEqual(kept, member.rows);
            try std.testing.expectEqual(cut, keyed.cut(slot));
        }
    }
    var keyed: Keyed(Member, 2, 6) = .{};
    try std.testing.expect(keyed.route(1) == null and keyed.failed);
}

const StartScan = struct {
    decoded: *start_scan.Row,
    keyed: Keyed(EntryBatch, entry_batch + result_batch, start_scan_rows) = .{},
    results: [max_starts]u64 = @splat(0),

    pub fn spillRoom(scan: *StartScan) *rsql.Spill.Room {
        return scan.keyed.room();
    }

    pub fn visit(scan: *StartScan, row: *const start_scan.Row) bool {
        if (row.entry_kind == result_entry_kind and row.slot < max_starts) {
            if (scan.results[row.slot] == result_batch) {
                scan.keyed.rows += 1;
                return true;
            }
            scan.results[row.slot] += 1;
        }
        const batch = scan.keyed.route(row.slot) orelse return !scan.keyed.failed;
        if (batch.failure == null) _ = batch.take(row);
        return true;
    }
};

pub const SettingsRead = struct {
    view: *RequestPage,
    out: *HistoricalSettings,
    selector: *const Bounded(store_path.max_bytes),
    standing: model_settlement_domain.attempt_standing.Result = null,
    found: reads_domain.RowCount = .{},
    repeat: SettingsVisitor(settings_only) = undefined,
    first: bool,
    stored: StoredBoundary = undefined,
    ahead: ?ReadAhead = null,

    pub fn init(view: *RequestPage, out: *HistoricalSettings, selector: *const Bounded(store_path.max_bytes)) SettingsRead {
        const first = view.output_frontier == null;
        const from = if (first) view.resumes_from else null;
        view.resumes_from = null;
        return .{ .view = view, .out = out, .selector = selector, .first = first, .ahead = if (from) |found| .{ .from = found } else null };
    }

    pub fn finishStart(read: *SettingsRead, committed: bool) bool {
        if (committed and read.view.read != null) return true;
        read.view.close();
        return false;
    }

    pub fn keepUnanswered(read: *SettingsRead) void {
        if (read.view.read != null) return;
        if (read.ahead) |ahead| read.view.resumes_from = ahead.from;
    }

    pub fn followed(read: *SettingsRead, cut: StartCut) void {
        read.settle(cut) catch return;
        read.view.keepRead(.{ .question = .{ .settings = read.out }, .answer = .settings });
    }

    fn SettingsVisitor(comptime statement: type) type {
        const Row = statement.Row;
        return struct {
            count: reads_domain.RowCount = .{},
            decoded: *Row,
            owner: *SettingsRead,

            fn queue(visitor: *@This(), read: *SettingsRead, a: anytype) void {
                visitor.* = .{ .decoded = read.view.page.?.decoded(Row), .owner = read };
                reads_domain.readRow(a, statement, .{ .operation = read.view.binding.operation_id }, visitor);
            }

            pub fn spillRoom(visitor: *@This()) *rsql.Spill.Room {
                return &visitor.owner.view.page.?.room;
            }

            pub fn visit(visitor: *@This(), row: *const Row) bool {
                return reads_domain.visitRow(visitor, row);
            }

            pub fn keep(visitor: *@This(), row: *const Row) error{CorruptStore}!void {
                try visitor.owner.keepSettings(row);
            }
        };
    }

    fn keepSettings(read: *SettingsRead, row: anytype) error{CorruptStore}!void {
        const view = read.view;
        const out = read.out;
        const page = view.page.?;
        out.session.set(&row.session.ref) catch return error.CorruptStore;
        out.model = row.model;
        out.workspace = row.workspace;
        view.session_head = row.session;
        read.standing = .{
            .turn_id = row.turn_id,
            .attempt_ordinal = row.attempt_ordinal,
            .resolved = row.resolved,
            .interrupted = row.interrupted,
            .compaction = row.purpose == 1,
        };
        page.keep(.batch, row.instructions_ref, row.instructions_bytes.bytes);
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
        out.saved_prefix = try decodePrefixSeal(row.prefix_seal);
        out.provider = row.provider;
        out.codec = std.meta.stringToEnum(provider_name.Codec, row.codec.slice()) orelse return error.CorruptStore;
        if (!row.plain_codec) return error.CorruptStore;
        out.session_affinity = hash.finalResult()[0..16].*;
    }

    fn keepStoredBoundary(read: *SettingsRead) error{CorruptStore}!bool {
        const view = read.view;
        const known = known: {
            const row = try read.stored.boundary() orelse break :known false;
            try keepOutputBoundary(view, &row, requestBinding(read.out), .oracle);
            break :known view.compound_inputs != null and read.stored.declaresKnown(view.tool_set_id, declarationAnchor(view.keys()));
        };
        if (known) return true;
        view.output_frontier = 0;
        view.compound_inputs = null;
        view.outputs_validated = false;
        view.current_declares = true;
        return false;
    }

    pub fn settle(read: *SettingsRead, cut: StartCut) !void {
        const view = read.view;
        _ = try model_settlement_domain.attemptKindOf(read.standing, view.binding);
        const count = if (read.first) read.found else read.repeat.count;
        if (!try count.found()) return error.CorruptStore;
        if (read.first and !try read.keepStoredBoundary()) {
            if (read.ahead) |*ahead| {
                ahead.batch.discard(view);
                view.dropReadAhead();
            }
            return;
        }
        if (read.ahead) |*ahead| ahead.settle(view, cut);
    }
};

pub const max_starts = 3;

pub const Starts = struct {
    reads: [max_starts]*SettingsRead = undefined,
    len: usize = 0,
    keys: historical_settings.Args.Buffer = .{},
    args: historical_settings.Args = undefined,
    decoded: *historical_settings.Row = undefined,
    scan_keys: start_scan.Args.Buffer = .{},
    scan_args: start_scan.Args = undefined,
    scan: StartScan = undefined,
    tools: Page.Tools = undefined,

    pub fn add(starts: *Starts, read: *SettingsRead) void {
        std.debug.assert(read.first and starts.len < max_starts);
        starts.keys.add(.{ .slot = starts.len, .operation = read.view.binding.operation_id });
        starts.reads[starts.len] = read;
        starts.len += 1;
    }

    pub fn queue(starts: *Starts, a: anytype) void {
        if (starts.len == 0) return;
        a.store.noteCohort("StartGroup", starts.len, a.store.metricTrips());
        for (starts.reads[0..starts.len]) |read| read.found = .{};
        for (starts.reads[0..starts.len]) |read| read.view.bindRows(a.store) catch return;
        const scratch = starts.reads[0].view.page.?;
        starts.args = starts.keys.args();
        starts.decoded = scratch.decoded(historical_settings.Row);
        a.readEachFrom(historical_settings, &starts.args, 2 * starts.len, starts);
        starts.scan = .{ .decoded = scratch.decoded(start_scan.Row) };
        starts.tools = .{ .decoded = scratch.decoded(set_tools.Row) };
        for (starts.reads[0..starts.len], 0..) |read, slot| {
            const ahead = if (read.ahead) |*found| found else continue;
            const view = read.view;
            const page = view.page.?;
            const from = &ahead.from;
            view.startBatch();
            ahead.batch.entries = .{ .view = view, .decoded = undefined };
            starts.scan.keyed.members[slot] = &ahead.batch.entries;
            starts.scan_keys.add(.{
                .slot = slot,
                .operation = view.binding.operation_id,
                .after = from.after_position,
                .floor = from.keys.floor,
                .first_message = from.keys.first_message,
                .base = from.keys.base,
                .anchor = declarationAnchor(from.keys),
                .empty_digest = content_domain.empty_content.digest,
            });
            const walk = ahead.walk();
            ahead.batch.ahead = if (walk) |wanted| !page.toolsReach(wanted, 0) else false;
            if (!ahead.batch.ahead) continue;
            page.startTools(view, walk.?, 0);
            starts.tools.keyed.members[slot] = page;
            starts.tools.keys.add(.{ .slot = slot, .tool_set = walk.?.set, .ordinal = 0 });
        }
        if (starts.scan_keys.count != 0) {
            starts.scan_args = starts.scan_keys.args();
            a.readEachFrom(start_scan, &starts.scan_args, start_scan_rows, &starts.scan);
        }
        if (starts.tools.keys.count != 0) {
            starts.tools.args = starts.tools.keys.args();
            a.readEachFrom(set_tools, &starts.tools.args, tool_rows, &starts.tools);
        }
    }

    pub fn spillRoom(starts: *Starts) *rsql.Spill.Room {
        return &starts.reads[0].view.page.?.room;
    }

    pub fn visit(starts: *Starts, row: *const historical_settings.Row) bool {
        if (row.slot >= starts.len) {
            for (starts.reads[0..starts.len]) |read| read.found.failure = error.CorruptStore;
            return false;
        }
        const read = starts.reads[row.slot];
        read.found.rows +|= 1;
        if (read.found.rows > 1) {
            read.found.failure = error.CorruptStore;
            return true;
        }
        read.keepSettings(row) catch |err| {
            read.found.failure = err;
            return true;
        };
        inline for (@typeInfo(StoredBoundary).@"struct".field_names) |name| @field(read.stored, name) = @field(row, name);
        return true;
    }

    fn cutOf(starts: *const Starts, read: *const SettingsRead) StartCut {
        const slot = for (starts.reads[0..starts.len], 0..) |each, index| {
            if (each == read) break index;
        } else return .{};
        return .{
            .entries = starts.scan.keyed.failed or starts.scan.keyed.cut(slot),
            .tools = starts.tools.keyed.failed,
        };
    }

    pub fn followed(starts: *Starts) void {
        for (starts.reads[0..starts.len]) |read| read.followed(starts.cutOf(read));
    }

    pub fn answerFrom(a: *ReadAccess, pages: []const *RequestPage) !void {
        std.debug.assert(pages.len <= max_starts);
        var reads: [max_starts]SettingsRead = undefined;
        var starts: Starts = .{};
        for (pages, reads[0..pages.len]) |page, *read| {
            read.* = .init(page, page.read.?.question.settings, &a.store.selector);
            starts.add(read);
        }
        starts.queue(a);
        try store_access.runAs(a, error.OperationReadFailed);
        for (pages, reads[0..pages.len]) |page, *read| {
            if (read.standing == null) return error.CorruptStore;
            try read.settle(starts.cutOf(read));
            page.keepRead(.{ .question = page.read.?.question, .answer = .settings });
        }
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
        .entry => |after_position| .{ .entry = try @call(.never_inline, readHistoricalEntry, .{ self, page, after_position }) },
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
            try @call(.never_inline, Store.recordPrefixSeal, .{ self, page.binding, page.session_head.?, seal });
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
    try view.bindRows(self);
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
    try view.bindRows(self);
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
    .sql = "SELECT state.prefix_seal FROM model_call o JOIN session_state state ON state.session_ref=o.session_ref WHERE o.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = struct { prefix_seal: ?[prefix_seal.encoded_bytes]u8 },
    .cardinality = .one,
});

pub fn prefixSealOf(a: *ReadAccess, binding: AttemptBinding) !?PrefixSeal {
    var row: session_prefix_seal.Row = undefined;
    a.read(session_prefix_seal, .{ .operation = binding.operation_id }, &row);
    try store_access.runAs(a, error.CorruptStore);
    return decodePrefixSeal(row.prefix_seal);
}

fn decodePrefixSeal(encoded: ?[prefix_seal.encoded_bytes]u8) error{CorruptStore}!?PrefixSeal {
    const bytes = encoded orelse return null;
    return try PrefixSeal.decode(&bytes);
}

const record_prefix_seal = rsql.Write(.{
    .sql = "UPDATE session_state SET prefix_seal=?2 WHERE session_ref=@session(?1) AND open_turn_id=?3 AND open_call_id=?4",
    .Args = struct { session: rsql.SessionHead, seal: [prefix_seal.encoded_bytes]u8, turn_id: u64, operation_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
});

const sealed_session = rsql.Write(.{
    .sql = "UPDATE session SET label=label WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
});

pub const RecordSeal = struct {
    pub const rounds = transition.rounds(.{});
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { binding: AttemptBinding, session: rsql.SessionHead, seal: *const PrefixSeal };
    pub const Result = void;
    pub const Ordinary = error{StaleAttemptBinding};
    pub const Guards = error{StaleAttemptBinding};
    pub const Declined = error{};

    input: Input,

    pub fn step(t: *RecordSeal, r: *transition.Round(RecordSeal), ran: ?rounds.At) !transition.Next(RecordSeal) {
        std.debug.assert(ran == null);
        const binding = t.input.binding;
        r.write(sealed_session, .{ .session = t.input.session });
        r.write(record_prefix_seal, .{ .session = t.input.session, .seal = t.input.seal.encode(), .turn_id = binding.turn_id, .operation_id = binding.operation_id });
        return .commit;
    }

    pub fn committed(_: *const RecordSeal) Result {}
};

const saved_base_sql = "(SELECT saved.operation_id FROM model_call saved @index(model_call_admission) " ++
    "WHERE saved.session_ref=o.session_ref AND saved.admission_position=state.context_base_position " ++
    "AND saved.admission_position<o.admission_position AND saved.purpose=1 AND " ++
    store_schema.resolutionIs("saved.resolution_code", .compacted) ++ " LIMIT 1)";

const selected_base_sql = "CASE WHEN state.context_base_position=0 THEN NULL " ++
    "ELSE coalesce(" ++ saved_base_sql ++ "," ++ compaction_writer.newestBaseSql("o.session_ref", "o.admission_position") ++ ") END";

const anchor_sql = "(SELECT CASE WHEN count(*)=1 AND count(bag.content_id)=1 THEN min(anchor.session_position) END " ++
    "FROM model_output_item anchor @index(model_output_compaction_anchor) " ++
    content_domain.Field.join("bag", "coalesce(anchor.extras_content_id,anchor.message_content_id)") ++
    "WHERE anchor.operation_id=base.operation_id AND anchor.item_kind=" ++ compaction_writer.itemKindSql("base", null) ++ ")";

const selected_floor_sql = replay_recipe.Recipe.floorSql(compaction_writer.replaysSql("base", replay_wire.revisionSide("base_revision"), replay_wire.revisionSide("r")), "base.history_floor", "o.history_floor");
const first_message_sql = "CASE WHEN coalesce(o.history_floor,base.history_floor) IS NULL THEN 0 ELSE coalesce((SELECT min(first.session_position) " ++
    "FROM conversation_entry first @index(conversation_entry_activity_assistant) WHERE first.session_ref=o.session_ref AND first.entry_kind=1),0) END";

fn boundaryColumns(comptime compound: []const u8) []const u8 {
    return "o.admission_position,base.operation_id,coalesce(base.admission_position,0) AS frontier," ++
        "o.history_floor AS own_floor,base.history_floor AS base_floor," ++ compaction_writer.hostWroteSql("base", null) ++ " AS base_host," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++ "," ++
        "CASE WHEN base.operation_id IS NOT NULL THEN " ++ anchor_sql ++ " END AS anchor_position," ++
        first_message_sql ++ " AS first_message," ++ compound ++ " AS compound_inputs,state.first_parts_position AS first_parts," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declaredMembersWhere("o.tool_set_id", previousToolSetSql("o.session_ref", "o.admission_position", "0")) ++ ") AS declares_after_previous," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declaredMembersWhere("o.tool_set_id", previousToolSetSql("o.session_ref", "0", "0")) ++ ") AS declares_alone," ++
        "(SELECT max(previous.admission_position) FROM model_call previous WHERE previous.session_ref=o.session_ref AND previous.admission_position<o.admission_position) AS previous_position ";
}

const compound_inputs_sql = "(" ++
    "EXISTS(SELECT 1 FROM conversation_entry message " ++
    "WHERE message.session_ref=o.session_ref AND message.entry_kind=1 AND message.session_position<o.admission_position " ++
    "AND " ++ content_domain.Field.isParts("message.content_id") ++ " AND (message.session_position>" ++ selected_floor_sql ++ " OR message.session_position=(" ++ first_message_sql ++ "))) OR " ++
    "EXISTS(SELECT 1 FROM model_call source JOIN model_output_item called ON called.operation_id=source.operation_id AND called.item_kind=3 " ++
    "LEFT JOIN action_operation action ON action.parent_operation_id=called.operation_id AND action.call_ordinal=called.call_ordinal " ++
    "WHERE source.session_ref=o.session_ref AND source.admission_position>" ++ selected_floor_sql ++ " " ++
    "AND source.admission_position<o.admission_position AND " ++ store_schema.resolutionIs("source.resolution_code", .tool_proposals) ++ " " ++
    "AND " ++ rules.render(tool_fulfillment.position("called", "action")) ++ "<o.admission_position AND " ++ content_domain.Field.isParts(rules.render(tool_fulfillment.content("called", "action"))) ++ "))";
const compound_oracle_sql = if (@import("builtin").is_test) compound_inputs_sql else "0";

const boundary_joins = "LEFT JOIN model_call base ON base.operation_id=" ++ selected_base_sql ++ " " ++ base_revision_join;
const base_revision_join = "LEFT JOIN session_revision base_revision ON base_revision.session_ref=base.session_ref AND base_revision.revision=base.settings_revision ";

const base_oracle_sql = if (@import("builtin").is_test) "CASE WHEN state.context_base_position=0 THEN NULL ELSE " ++ saved_base_sql ++ " END" else "NULL";

const stored_boundary_columns = "o.admission_position,state.context_base_position AS stored_base," ++ base_oracle_sql ++ " AS oracle_base,base.operation_id,coalesce(base.admission_position,0) AS frontier," ++
    "o.history_floor AS own_floor,base.history_floor AS base_floor," ++ compaction_writer.hostWroteSql("base", "base_revision") ++ " AS base_host," ++
    replay_wire.operationBindingAsSql("base_revision", "base") ++ ",CASE WHEN bag.content_id IS NOT NULL THEN anchor.session_position END AS anchor_position," ++
    first_message_sql ++ " AS first_message," ++ compound_oracle_sql ++ " AS compound_inputs,state.first_parts_position AS first_parts," ++
    previousToolSetSql("o.session_ref", "o.admission_position", "0") ++ " AS previous_tool_set," ++
    tool_set.declarableCountSql("tool_set") ++ " AS declarable," ++
    "(SELECT max(previous.admission_position) FROM model_call previous WHERE previous.session_ref=o.session_ref AND previous.admission_position<o.admission_position) AS previous_position ";

const stored_boundary_joins = "LEFT JOIN model_call base ON base.operation_id=state.context_base_operation AND base.admission_position<o.admission_position AND base.purpose=1 AND " ++
    store_schema.resolutionIs("base.resolution_code", .compacted) ++ " " ++ base_revision_join ++
    "LEFT JOIN model_output_item anchor @index(model_output_compaction_anchor) ON anchor.operation_id=base.operation_id AND anchor.item_kind=" ++
    compaction_writer.itemKindSql("base", "base_revision") ++ " " ++ content_domain.Field.join("bag", "coalesce(anchor.extras_content_id,anchor.message_content_id)");

const StoredBoundary = struct {
    admission_position: rsql.Positive,
    stored_base: u64,
    oracle_base: ?u64,
    operation_id: ?rsql.Positive,
    frontier: u64,
    own_floor: ?rsql.Positive,
    base_floor: ?rsql.Positive,
    base_host: bool,
    base_provider: ?connection.Name,
    base_codec: ?provider_name.Codec,
    base_model: ?Bounded(model_capability.max_model_bytes),
    anchor_position: ?rsql.Positive,
    first_message: u64,
    compound_inputs: bool,
    first_parts: ?u64,
    previous_tool_set: ?u64,
    declarable: u64,
    previous_position: ?u64,

    fn boundary(stored: *const StoredBoundary) error{CorruptStore}!?Boundary {
        if (@import("builtin").is_test and stored.oracle_base != if (stored.operation_id) |id| id.get() else null) return error.CorruptStore;
        if (stored.stored_base != 0 and stored.operation_id == null) return null;
        var out: Boundary = undefined;
        inline for (@typeInfo(Boundary).@"struct".field_names) |name| {
            if (comptime @hasField(StoredBoundary, name)) @field(out, name) = @field(stored, name);
        }
        out.declares_after_previous = false;
        out.declares_alone = stored.declarable != 0;
        return out;
    }

    fn declaresKnown(stored: *const StoredBoundary, tool_set_id: u64, anchor: u64) bool {
        const previous = stored.previous_position orelse return true;
        return !anchored.holds(previous, anchor) or stored.previous_tool_set == tool_set_id;
    }
};

const Boundary = struct {
    admission_position: rsql.Positive,
    operation_id: ?rsql.Positive,
    frontier: u64,
    own_floor: ?rsql.Positive,
    base_floor: ?rsql.Positive,
    base_host: bool,
    base_provider: ?connection.Name,
    base_codec: ?provider_name.Codec,
    base_model: ?Bounded(model_capability.max_model_bytes),
    anchor_position: ?rsql.Positive,
    first_message: u64,
    compound_inputs: bool,
    first_parts: ?u64,
    declares_after_previous: bool,
    declares_alone: bool,
    previous_position: ?u64,
};

const Compound = enum { read, oracle };

fn WithBoundary(comptime Head: type, comptime Tail: type) type {
    const head = @typeInfo(Head).@"struct";
    const tail = @typeInfo(Tail).@"struct";
    const count = head.field_names.len + tail.field_names.len;
    var names: [count][]const u8 = undefined;
    for (head.field_names ++ tail.field_names, 0..) |name, i| names[i] = name;
    const attrs: [count]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    return @Struct(.auto, null, &names, head.field_types ++ tail.field_types, &attrs);
}

const output_boundary = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ replay_wire.operationBindingAsSql("r", "current") ++ "," ++ boundaryColumns(compound_inputs_sql) ++
        "FROM model_call o LEFT JOIN session_state state ON state.session_ref=o.session_ref " ++
        "JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision " ++
        boundary_joins ++ "WHERE o.operation_id=?1",
    .Args = struct { operation: u64 },
    .Row = WithBoundary(struct {
        current_provider: connection.Name,
        current_codec: provider_name.Codec,
        current_model: Bounded(model_capability.max_model_bytes),
    }, Boundary),
    .cardinality = .each,
});

fn keepOutputBoundary(view: *RequestPage, row: anytype, request: replay_binding.Binding, compound: Compound) error{CorruptStore}!void {
    const parts_before = if (row.first_parts) |first| first != 0 and first < row.admission_position.get() else true;
    view.compound_inputs = switch (compound) {
        .read => row.compound_inputs,
        .oracle => if (parts_before) null else if (row.compound_inputs) return error.CorruptStore else false,
    };
    view.output_boundary = row.admission_position.get();
    view.selected_base = if (row.operation_id) |id| id.get() else 0;
    view.output_frontier = row.frontier;
    view.anchor = if (row.anchor_position) |position| position.get() else null;
    if (view.selected_base != 0 and view.anchor == null) return error.CorruptStore;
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
    }
    view.outputs_validated = true;
    const base_floor: u64 = if (compatible) (if (row.base_floor) |floor| floor.get() else 0) else 0;
    const own_floor: u64 = if (row.own_floor) |floor| floor.get() else 0;
    if (own_floor != 0 and own_floor < base_floor) return error.CorruptStore;
    view.floor = .{
        .position = recipe.floor,
        .first_message = row.first_message,
        .own = own_floor > base_floor,
    };
    const declares: RequestPage.CurrentDeclares = .{ .after_previous = row.declares_after_previous, .alone = row.declares_alone, .previous_position = row.previous_position };
    view.current_declares = declares.of(declarationAnchor(view.keys()));
}

fn checkOutputsStep(a: *ReadAccess, view: *RequestPage) !bool {
    if (view.outputs_validated) return true;
    var first: reads_domain.First(output_boundary.Row) = .{};
    a.readEach(output_boundary, .{ .operation = view.binding.operation_id }, 1, &first);
    try store_access.runAs(a, error.CorruptStore);
    const row = &(first.row orelse return error.CorruptStore);
    const request = replay_wire.bindingOf(replay_wire.wireOf(row.current_provider, row.current_codec), row.current_model.slice());
    try keepOutputBoundary(view, row, request, .read);
    return view.outputs_validated;
}

fn entryAfter(a: *ReadAccess, view: *RequestPage, after_position: u64) !?*const HistoricalEntry {
    std.debug.assert(view.outputs_validated and view.active_tool_group_source_id == null);
    if (view.read_ahead) {
        if (view.scan_after == after_position) view.read_ahead = false else view.dropReadAhead();
    } else if (after_position < view.scan_after) view.entries_end = 0;
    view.scan_after = after_position;
    const ordinary = try nextOrdinaryHistoricalEntry(a, view, after_position) orelse return null;
    if (ordinary.tool_group_source) |source| {
        view.active_tool_group_source_id = source;
        view.active_tool_group_count = 0;
        view.active_tool_group_item = null;
        view.page.?.startGroup(ordinary.position);
        return ordinary;
    }
    if (ordinary.source_action) |source| {
        if (source.ordinal() == null) {
            const saved = try action_read_domain.readResolution(a, &source.session, source.id) orelse return ordinary;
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

const item_fields = [_][]const u8{ "bag", "name", "call_id", "arguments", "part_text", "part_bag" };
const item_field_references = .{ "e.item_extras_content_id", "e.call_name_content_id", "e.call_id_content_id", "e.call_arguments_content_id", packed_parts.leadingReferenceSql("e.item_parts", .text_content_id), packed_parts.leadingReferenceSql("e.item_parts", .extras_content_id) };

fn itemFieldColumns() []const u8 {
    comptime var sql: []const u8 = "";
    inline for (item_fields, item_field_references) |field, reference|
        sql = sql ++ "," ++ content_domain.Field.columns(field, reference) ++ "," ++ pageBytesSql(field, field ++ "_bytes");
    return sql;
}

fn nullColumns(comptime count: usize) []const u8 {
    comptime var sql: []const u8 = "";
    inline for (0..count) |_| sql = sql ++ ",NULL";
    return sql;
}

fn itemFieldJoins() []const u8 {
    comptime var sql: []const u8 = "";
    inline for (item_fields, item_field_references) |field, reference|
        sql = sql ++ content_domain.Field.join(field, reference);
    return sql;
}

const item_consistent_sql = store_schema.oneOf("owner.resolution_code", &accepted_resolutions) ++ " AND owner.session_ref=e.session_ref " ++
    "AND owner_turn.session_ref=e.session_ref AND owner.attempt_ordinal=e.item_attempt_ordinal AND owner.admission_position<e.session_position " ++
    "AND owner.admission_position<current.admission_position AND (e.item_kind!=3 OR " ++ store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ ") AND " ++
    "((" ++ store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ ")=EXISTS(SELECT 1 FROM model_output_item tool_call WHERE tool_call.operation_id=owner.operation_id AND tool_call.item_kind=3)) AND " ++
    "(e.item_kind<>3 OR EXISTS(SELECT 1 FROM conversation_entry tool_group @index(conversation_entry_item) WHERE tool_group.source_operation_id=owner.operation_id AND tool_group.source_item_ordinal IS NULL) " ++
    "OR EXISTS(SELECT 1 FROM model_output_item called LEFT JOIN action_operation action ON action.parent_operation_id=called.operation_id AND action.call_ordinal=called.call_ordinal " ++
    "WHERE called.operation_id=owner.operation_id AND called.item_kind=3 AND coalesce(" ++ rules.render(tool_fulfillment.position("called", "action")) ++ ",current.admission_position)>=current.admission_position))";

const entry_consistent_sql = "(e.catalog_content_id IS NULL OR " ++ skills_domain.instructionConsistentSql("e") ++ ") AND (e.entry_kind<>1 OR EXISTS(SELECT 1 FROM admission m WHERE m.admission_id=e.source_admission_id AND m.session_ref=e.session_ref AND m.content_id=e.content_id AND " ++ rules.render(sourced_input.actionConsistent("m")) ++ "))";

const entry_from = "FROM model_call current JOIN conversation_entry e ON e.session_ref=current.session_ref LEFT JOIN model_call owner ON owner.operation_id=e.source_operation_id ";
const entry_where = "WHERE current.operation_id=?1 AND e.session_position>?2 AND e.session_position<current.admission_position " ++
    "AND ((e.entry_kind IN (1,2,4,5) AND (e.entry_kind IN (2,5) OR e.session_position>?3 OR e.session_position=?4" ++
    " OR " ++ history_floor_domain.firstMessageSkillSql("e", "?4") ++ ")) OR (e.entry_kind IN (3,6) AND " ++ servedItemSql("?3", "?5") ++ ") " ++
    "OR (e.entry_kind=7 AND owner.admission_position>?3)) ";
const entry_columns_joins = "LEFT JOIN turn owner_turn ON owner_turn.turn_id=owner.turn_id " ++
    "LEFT JOIN session_revision r ON e.entry_kind IN (3,6) AND r.session_ref=owner.session_ref AND r.revision=owner.settings_revision " ++
    content_domain.Field.join("content", "e.content_id") ++ itemFieldJoins();
const call_from = "FROM model_call current JOIN model_call earlier ON earlier.session_ref=current.session_ref " ++
    "JOIN session_revision revision ON revision.session_ref=earlier.session_ref AND revision.revision=earlier.settings_revision ";
const call_where = "WHERE current.operation_id=?1 AND earlier.admission_position>?2 AND earlier.admission_position<current.admission_position " ++
    "AND (earlier.admission_position>?3 OR earlier.operation_id=?5) ";
/// MySQL: a join or EXISTS on session_revision becomes a semijoin that sorts every later call of the Session;
/// a per-row check keeps the walk in admission order, so the page limit stops it.
const page_calls_from = "FROM model_call current JOIN model_call earlier @index(model_call_admission) ON earlier.session_ref=current.session_ref ";
const page_calls_revision = "AND (SELECT 1 FROM session_revision revision WHERE revision.session_ref=earlier.session_ref AND revision.revision=earlier.settings_revision) IS NOT NULL ";
const page_limit = std.fmt.comptimePrint("LIMIT {d}", .{entry_batch});

fn callColumnsSql(comptime anchor: []const u8) []const u8 {
    return "earlier.admission_position,4,NULL,NULL,NULL,NULL,NULL,revision.model,revision.provider,revision.codec,NULL,NULL,NULL,NULL,NULL," ++ operation_effort.effectiveSql("earlier") ++ ",NULL,earlier.tool_set_id," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declaredMembersWhere("earlier.tool_set_id", previousToolSetSql("current.session_ref", "earlier.admission_position", anchor)) ++ "),NULL,NULL,NULL,NULL,NULL,NULL,NULL" ++
        nullColumns(6 + 6 * item_fields.len) ++ " ";
}

fn entriesSql() []const u8 {
    const previous = previousToolSetSql("current.session_ref", "earlier.admission_position", "?6");
    const pages = "WITH page_entries AS (SELECT e.session_position AS page_position " ++ entry_from ++ entry_where ++ "ORDER BY e.session_position " ++ page_limit ++ ")," ++
        "page_calls AS (SELECT earlier.session_ref,earlier.settings_revision,earlier.admission_position,earlier.tool_set_id," ++
        "earlier.operation_id,earlier.effort_source_revision,earlier.previous_reasoning_effort,earlier.reasoning_effort," ++ previous ++ " AS previous_tool_set " ++
        page_calls_from ++ call_where ++ page_calls_revision ++ "ORDER BY earlier.admission_position " ++ page_limit ++ ")," ++
        "page_results AS (SELECT " ++ result_keys ++ "FROM page_entries JOIN model_call current ON current.operation_id=?1 " ++
        "JOIN conversation_entry e ON e.session_ref=current.session_ref AND e.session_position=page_entries.page_position " ++ result_keys_where ++ ") ";
    const entries = "FROM page_entries JOIN model_call current ON current.operation_id=?1 " ++
        "JOIN conversation_entry e ON e.session_ref=current.session_ref AND e.session_position=page_entries.page_position " ++
        "LEFT JOIN model_call owner ON owner.operation_id=e.source_operation_id " ++ entry_columns_joins;
    const calls = "FROM page_calls earlier JOIN session_revision revision ON revision.session_ref=earlier.session_ref AND revision.revision=earlier.settings_revision ";
    return pages ++ "SELECT e.session_position,CASE e.entry_kind WHEN 4 THEN 5 WHEN 5 THEN 6 WHEN 6 THEN 3 ELSE e.entry_kind END AS entry_kind," ++ content_domain.Field.columns("content", "e.content_id") ++ ",r.model,r.provider,r.codec,e.item_kind," ++
        "CASE WHEN e.entry_kind IN (3,6) THEN " ++ item_consistent_sql ++ " WHEN e.entry_kind=7 THEN owner.session_ref=e.session_ref AND " ++ store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ " ELSE " ++ entry_consistent_sql ++ " END AS consistent," ++
        "(SELECT m.sender_session_ref FROM admission m WHERE e.entry_kind=1 AND m.admission_id=e.source_admission_id) AS sender,(SELECT " ++ rules.render(sourced_input.actionId("m")) ++ " FROM admission m WHERE e.entry_kind=1 AND m.admission_id=e.source_admission_id) AS source_action,e.session_ref AS source_session,NULL AS effort," ++
        "(SELECT v.ordinal FROM action_value v WHERE v.admission_id=e.source_admission_id) AS source_ordinal,NULL AS tool_set_id,NULL AS declares," ++ pageBytesSql("content", "bytes") ++ ",CASE WHEN e.entry_kind=7 THEN e.source_operation_id END AS group_source," ++
        "e.source_operation_id AS operation_id,e.source_item_ordinal AS item_ordinal,e.item_phase AS phase,e.item_omits_reasoning_text AS replay_omits_reasoning_text,e.item_part_count AS part_count,e.item_parts," ++
        "(SELECT p.first_ordinal FROM model_output_page p WHERE p.operation_id=e.source_operation_id AND p.item_ordinal=e.source_item_ordinal ORDER BY p.first_ordinal DESC LIMIT 1) AS last_page," ++
        content_domain.emptyPrivateId("?7") ++ " AS empty_bag_id" ++ itemFieldColumns() ++ ",NULL AS call_ordinal,NULL AS group_items,NULL AS action_gone " ++ entries ++ "UNION ALL " ++
        "SELECT earlier.admission_position,4,NULL,NULL,NULL,NULL,NULL,revision.model,revision.provider,revision.codec,NULL,NULL,NULL,NULL,NULL," ++ operation_effort.effectiveSql("earlier") ++ ",NULL,earlier.tool_set_id," ++
        "EXISTS(SELECT 1 FROM " ++ declared_members_from ++ " WHERE " ++ declaredMembersWhere("earlier.tool_set_id", "earlier.previous_tool_set") ++ "),NULL,NULL,NULL,NULL,NULL,NULL,NULL" ++
        nullColumns(6 + 6 * item_fields.len) ++ " " ++ calls ++ "UNION ALL " ++ result_rows_sql ++ "ORDER BY 1,2,23 " ++ page_and_results_limit;
}

const entry_kind_sql = "CASE e.entry_kind WHEN 4 THEN 5 WHEN 5 THEN 6 WHEN 6 THEN 3 ELSE e.entry_kind END";
const entry_case_consistent_sql = "WHEN e.entry_kind IN (3,6) THEN " ++ item_consistent_sql ++ " WHEN e.entry_kind=7 THEN owner.session_ref=e.session_ref AND " ++
    store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ " ELSE " ++ entry_consistent_sql ++ " END";
const sender_sql = "(SELECT m.sender_session_ref FROM admission m WHERE e.entry_kind=1 AND m.admission_id=e.source_admission_id) AS sender,(SELECT " ++
    rules.render(sourced_input.actionId("m")) ++ " FROM admission m WHERE e.entry_kind=1 AND m.admission_id=e.source_admission_id) AS source_action,";
const source_ordinal_sql = "(SELECT v.ordinal FROM action_value v WHERE v.admission_id=e.source_admission_id)";
const last_page_sql = "(SELECT p.first_ordinal FROM model_output_page p WHERE p.operation_id=e.source_operation_id AND p.item_ordinal=e.source_item_ordinal ORDER BY p.first_ordinal DESC LIMIT 1)";

fn keyedArgs(comptime sql: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100 * sql.len + 1000);
        const names = .{ "w.operation", "w.after", "w.floor", "w.first_message", "w.base", "w.anchor", "w.empty_digest" };
        var out: []const u8 = "";
        var i: usize = 0;
        while (i < sql.len) : (i += 1) {
            if (sql[i] == '?' and i + 1 < sql.len and sql[i + 1] >= '1' and sql[i + 1] <= '7' and (i + 2 == sql.len or sql[i + 2] < '0' or sql[i + 2] > '9')) {
                out = out ++ names[sql[i + 1] - '1'];
                i += 1;
            } else out = out ++ sql[i .. i + 1];
        }
        return out;
    }
}

fn sideSql(comptime entry: []const u8, comptime result: ?[]const u8) []const u8 {
    return "CASE WHEN side.n=0 THEN " ++ entry ++ (if (result) |value| " ELSE " ++ value else "") ++ " END";
}

const start_item_results = [_]?[]const u8{ null, null, "tool_call.call_id_content_id", null, null, null };

fn startItemFields(comptime joins: bool) []const u8 {
    comptime var sql: []const u8 = "";
    inline for (item_fields, item_field_references, start_item_results) |field, reference, result| {
        const keyed = sideSql(reference, result);
        sql = sql ++ if (joins) content_domain.Field.join(field, keyed) else "," ++ content_domain.Field.columns(field, keyed) ++ "," ++ pageBytesSql(field, field ++ "_bytes");
    }
    return sql;
}

const start_scan_rows = (entry_batch + result_batch) * max_starts;
const start_scan_limit = std.fmt.comptimePrint("LIMIT {d}", .{start_scan_rows});

/// MySQL: a prepared statement is planned again on every EXECUTE, about 1.3 ms for this shape whatever its rows,
/// so a cohort's starts share one read; a scan from the remembered tail joins few rows.
fn startScanSql() []const u8 {
    const content = sideSql("e.content_id", output_reference);
    return "WITH wanted AS (SELECT k.slot,k.operation,k.after,k.floor,k.first_message,k.base,k.anchor,k.empty_digest FROM @rows(?1) k)," ++
        "side AS (SELECT 0 AS n UNION ALL SELECT 1) " ++
        "SELECT w.slot,e.session_position,CASE WHEN side.n=1 THEN " ++ std.fmt.comptimePrint("{d}", .{result_entry_kind}) ++ " ELSE " ++ entry_kind_sql ++ " END AS entry_kind," ++
        content_domain.Field.columns("content", content) ++ ",r.model,r.provider,r.codec," ++ sideSql("e.item_kind", "item.item_kind") ++ " AS item_kind," ++
        "CASE WHEN side.n=1 THEN " ++ served_consistent_sql ++ " " ++ entry_case_consistent_sql ++ " AS consistent," ++ sender_sql ++
        sideSql("e.session_ref", null) ++ " AS source_session,NULL AS effort," ++ sideSql(source_ordinal_sql, null) ++ " AS source_ordinal,NULL AS tool_set_id,NULL AS declares," ++
        pageBytesSql("content", "bytes") ++ ",CASE WHEN e.entry_kind=7 THEN e.source_operation_id END AS group_source," ++
        sideSql("e.source_operation_id", null) ++ " AS operation_id," ++ sideSql("e.source_item_ordinal", "item.source_item_ordinal") ++ " AS item_ordinal," ++
        sideSql("e.item_phase", null) ++ " AS phase," ++ sideSql("e.item_omits_reasoning_text", null) ++ " AS replay_omits_reasoning_text," ++
        sideSql("e.item_part_count", null) ++ " AS part_count," ++ sideSql("e.item_parts", null) ++ " AS item_parts," ++ sideSql(last_page_sql, null) ++ " AS last_page," ++
        sideSql(content_domain.emptyPrivateId("w.empty_digest"), null) ++ " AS empty_bag_id" ++ startItemFields(false) ++
        ",CASE WHEN side.n=1 THEN tool_call.call_ordinal END AS call_ordinal,CASE WHEN side.n=1 THEN owner.output_item_count END AS group_items," ++
        "CASE WHEN side.n=1 THEN action.action_id IS NULL END AS action_gone " ++
        "FROM wanted w JOIN model_call current ON current.operation_id=w.operation JOIN conversation_entry e ON e.session_ref=current.session_ref " ++
        "LEFT JOIN model_call owner ON owner.operation_id=e.source_operation_id JOIN side " ++
        "LEFT JOIN conversation_entry item @index(conversation_entry_item) ON side.n=1 AND e.entry_kind=7 AND owner.session_ref=current.session_ref " ++
        "AND owner.admission_position>w.floor AND " ++ store_schema.resolutionIs("owner.resolution_code", .tool_proposals) ++ " " ++
        "AND item.source_operation_id=owner.operation_id AND item.source_item_ordinal>=0 " ++ groupResultJoinsOnly() ++
        "LEFT JOIN turn owner_turn ON owner_turn.turn_id=owner.turn_id " ++
        "LEFT JOIN session_revision r ON e.entry_kind IN (3,6) AND side.n=0 AND r.session_ref=owner.session_ref AND r.revision=owner.settings_revision " ++
        content_domain.Field.join("content", content) ++ startItemFields(true) ++
        keyedArgs(entry_where) ++ "AND (side.n=0 OR item.source_item_ordinal IS NOT NULL) UNION ALL " ++
        "SELECT w.slot," ++ keyedArgs(callColumnsSql("?6")) ++ "FROM wanted w JOIN model_call current ON current.operation_id=w.operation " ++
        "JOIN model_call earlier ON earlier.session_ref=current.session_ref " ++
        "JOIN session_revision revision ON revision.session_ref=earlier.session_ref AND revision.revision=earlier.settings_revision " ++ keyedArgs(call_where) ++
        "ORDER BY 1,2,3,24 " ++ start_scan_limit;
}

const start_scan = HistoricalEntries(.start);

const result_entry_kind = 8;
const page_and_results_limit = std.fmt.comptimePrint("LIMIT {d}", .{entry_batch + result_batch});

const result_keys = "e.session_position AS result_position,item.source_item_ordinal AS result_ordinal ";
const result_keys_where = "JOIN model_call source ON source.operation_id=e.source_operation_id AND source.session_ref=current.session_ref " ++
    "JOIN conversation_entry item @index(conversation_entry_item) ON item.source_operation_id=source.operation_id AND item.source_item_ordinal>=0 " ++
    "WHERE current.operation_id=?1 AND e.entry_kind=7 AND source.admission_position>?3 AND " ++ store_schema.resolutionIs("source.resolution_code", .tool_proposals) ++ " " ++
    "ORDER BY e.session_position,item.source_item_ordinal " ++ std.fmt.comptimePrint("LIMIT {d}", .{result_batch});

const result_rows_sql = std.fmt.comptimePrint("SELECT page_result.result_position,{d},", .{result_entry_kind}) ++ content_domain.Field.columns("content", output_reference) ++
    ",NULL,NULL,NULL,item.item_kind," ++ served_consistent_sql ++ nullColumns(7) ++ "," ++ pageBytesSql("content", "bytes") ++ ",source.operation_id,NULL,item.source_item_ordinal" ++
    nullColumns(6 + 6 * 2) ++ "," ++ content_domain.Field.columns("call_id", "tool_call.call_id_content_id") ++ "," ++ pageBytesSql("call_id", "call_id_bytes") ++ nullColumns(6 * 3) ++
    ",tool_call.call_ordinal,source.output_item_count,action.action_id IS NULL " ++
    "FROM page_results page_result JOIN model_call current ON current.operation_id=?1 " ++
    "JOIN conversation_entry e ON e.session_ref=current.session_ref AND e.session_position=page_result.result_position " ++
    "JOIN model_call source ON source.operation_id=e.source_operation_id " ++
    "JOIN conversation_entry item @index(conversation_entry_item) ON item.source_operation_id=source.operation_id AND item.source_item_ordinal=page_result.result_ordinal " ++
    groupResultJoins("content");

const historical_entries = HistoricalEntries(.seek);

fn HistoricalEntries(comptime scan: enum { seek, start }) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = switch (scan) {
            .seek => entriesSql(),
            .start => startScanSql(),
        },
        .Args = switch (scan) {
            .seek => struct { operation: u64, after: u64, floor: u64, first_message: u64, base: u64, anchor: u64, empty_digest: [32]u8 },
            .start => rsql.RowListOf(struct { slot: u64, operation: u64, after: u64, floor: u64, first_message: u64, base: u64, anchor: u64, empty_digest: [32]u8 }, max_starts),
        },
        .Row = switch (scan) {
            .seek => EntryRow,
            .start => WithBoundary(struct { slot: u64 }, EntryRow),
        },
        .cardinality = .each,
        .compound = true,
    });
}

const EntryRow = struct {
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
    bytes: rsql.Spill,
    group_source: ?rsql.Positive,
    operation_id: ?rsql.Positive,
    item_ordinal: ?u64,
    phase: ?u8,
    replay_omits_reasoning_text: ?bool,
    part_count: ?u64,
    item_parts: ?PackedPage,
    last_page: ?u64,
    empty_bag_id: ?rsql.Positive,
    bag_ref: ?rsql.Positive,
    bag_length: ?u64,
    bag_digest: ?[32]u8,
    bag_private: ?bool,
    bag_form: ?u8,
    bag_bytes: rsql.Spill,
    name_ref: ?rsql.Positive,
    name_length: ?u64,
    name_digest: ?[32]u8,
    name_private: ?bool,
    name_form: ?u8,
    name_bytes: rsql.Spill,
    call_id_ref: ?rsql.Positive,
    call_id_length: ?u64,
    call_id_digest: ?[32]u8,
    call_id_private: ?bool,
    call_id_form: ?u8,
    call_id_bytes: rsql.Spill,
    arguments_ref: ?rsql.Positive,
    arguments_length: ?u64,
    arguments_digest: ?[32]u8,
    arguments_private: ?bool,
    arguments_form: ?u8,
    arguments_bytes: rsql.Spill,
    part_text_ref: ?rsql.Positive,
    part_text_length: ?u64,
    part_text_digest: ?[32]u8,
    part_text_private: ?bool,
    part_text_form: ?u8,
    part_text_bytes: rsql.Spill,
    part_bag_ref: ?rsql.Positive,
    part_bag_length: ?u64,
    part_bag_digest: ?[32]u8,
    part_bag_private: ?bool,
    part_bag_form: ?u8,
    part_bag_bytes: rsql.Spill,
    call_ordinal: ?u64,
    group_items: ?u64,
    action_gone: ?bool,
};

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

const declared_members_from = "tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id";

fn declaredMembersWhere(comptime set: []const u8, comptime previous: []const u8) []const u8 {
    return "member.tool_set_id=" ++ set ++ " AND tool.owner<>'provider' AND " ++ tool_defs.sql.offered("tool.owner") ++ " AND member.tool_record_id NOT IN (" ++
        "SELECT previous_member.tool_record_id FROM tool_set_member previous_member WHERE previous_member.tool_set_id=coalesce(" ++ previous ++ ",0))";
}

fn previousToolSetSql(comptime session: []const u8, comptime position: []const u8, comptime anchor: []const u8) []const u8 {
    return "(SELECT previous.tool_set_id FROM model_call previous @index(model_call_admission) " ++
        "WHERE previous.session_ref=" ++ session ++ " AND previous.admission_position<" ++ position ++
        " AND " ++ anchored.sql("previous.admission_position", anchor) ++ " ORDER BY previous.admission_position DESC LIMIT 1)";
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
    decoded: *EntryRow,
    failure: ?error{CorruptStore} = null,

    pub fn spillRoom(batch: *EntryBatch) *rsql.Spill.Room {
        return &batch.view.page.?.room;
    }

    pub fn visit(batch: *EntryBatch, row: *const EntryRow) bool {
        return batch.take(row);
    }

    fn take(batch: *EntryBatch, row: anytype) bool {
        const view = batch.view;
        if (row.entry_kind == result_entry_kind) {
            view.page.?.prefetchResult(row) catch |err| {
                batch.failure = err;
                return false;
            };
            return true;
        }
        if (view.entries_end == entry_batch) return true;
        view.entries[view.entries_end] = historicalEntry(view, row) catch |err| {
            batch.failure = err;
            return false;
        };
        view.entries_end += 1;
        const page = view.page.?;
        page.keep(.batch, row.content_ref, row.bytes.bytes);
        if (row.entry_kind == 3) {
            page.empty_bag_id = rsql.Positive.optional(row.empty_bag_id);
            const item = &page.items[page.items_end];
            const fields = @typeInfo(Page.Item).@"struct";
            inline for (fields.field_names, fields.field_types) |name, Field| {
                const column = comptime if (std.mem.startsWith(u8, name, "message_")) "content_" ++ name["message_".len..] else name;
                const value = @field(row, column);
                @field(item, name) = if (@typeInfo(@TypeOf(value)) == .optional and @typeInfo(Field) != .optional) value orelse {
                    batch.failure = error.CorruptStore;
                    return false;
                } else value;
            }
            page.items_end += 1;
            inline for (item_fields) |field| page.keep(.batch, @field(row, field ++ "_ref"), @field(row, field ++ "_bytes").bytes);
        }
        return true;
    }
};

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

const BatchRead = struct {
    entries: EntryBatch,
    tools: Page.Tools,
    ahead: bool,

    const corrupt = .{
        .{ declared_tools, error.CorruptStore },
        .{ set_tools, error.CorruptStore },
    };

    fn queue(read: *BatchRead, a: anytype, view: *RequestPage, keys: Keys, walk: ?Page.ToolWalk, after_position: u64) void {
        const page = view.page.?;
        view.startBatch();
        const operation = view.binding.operation_id;
        read.entries = .{ .view = view, .decoded = page.decoded(EntryRow) };
        a.readEach(historical_entries, .{
            .operation = operation,
            .after = after_position,
            .floor = keys.floor,
            .first_message = keys.first_message,
            .base = keys.base,
            .anchor = declarationAnchor(keys),
            .empty_digest = content_domain.empty_content.digest,
        }, entry_batch + result_batch, &read.entries);
        read.ahead = if (walk) |wanted| !page.toolsReach(wanted, 0) else false;
        if (read.ahead) page.queueTools(a, view, keys, &read.tools, walk.?, 0);
    }

    fn discard(read: *const BatchRead, view: *RequestPage) void {
        view.entries_end = 0;
        view.page.?.results_prefetched = 0;
        if (read.ahead) view.page.?.tools_walk = .{};
    }

    fn finish(read: *const BatchRead, view: *RequestPage, after_position: u64) !void {
        errdefer read.discard(view);
        const page = view.page.?;
        if (read.entries.failure) |err| return err;
        page.entry_bytes_count = page.batch.count;
        if (view.entries_end < entry_batch)
            view.entries_done_after = if (view.entries_end == 0) after_position else view.entries[view.entries_end - 1].position;
        if (read.ahead) page.tools_complete = page.tools_end < tool_batch;
    }
};

fn nextOrdinaryHistoricalEntry(a: *ReadAccess, view: *RequestPage, after_position: u64) !?*const HistoricalEntry {
    if (!needsBatch(view, after_position)) return bufferedEntry(view, after_position);
    var read: BatchRead = undefined;
    read.queue(a, view, view.keys(), view.aheadWalk(), after_position);
    store_access.runNamed(a, BatchRead.corrupt, error.HistoricalEntryReadFailed) catch |err| {
        read.discard(view);
        return err;
    };
    try read.finish(view, after_position);
    return if (view.entries_end == 0) null else &view.entries[0];
}

const page_inline_bytes = 16 * 1024;

const tool_batch = 16;
const result_batch = 16;

fn pageBytesSql(comptime table: []const u8, comptime name: []const u8) []const u8 {
    return "CASE WHEN " ++ table ++ ".byte_length BETWEEN 1 AND " ++ std.fmt.comptimePrint("{d}", .{page_inline_bytes}) ++ " THEN " ++ content_domain.Field.bytes(table) ++ " END AS " ++ name;
}

fn servedItemSql(comptime floor: []const u8, comptime base: []const u8) []const u8 {
    return "(owner.admission_position IS NULL OR owner.admission_position>" ++ floor ++ " OR owner.operation_id=" ++ base ++ ")";
}

const PackedPage = Bounded(packed_parts.max_bytes);
const overflow_page = rsql.Read(.{
    .sql = "SELECT p.first_ordinal,p.item_parts FROM model_output_page p WHERE p.operation_id=?1 AND p.item_ordinal=?2 AND p.first_ordinal>=?3 ORDER BY p.first_ordinal LIMIT 1",
    .Args = struct { operation: u64, item: u64, first: u64 },
    .Row = struct { first_ordinal: u64, item_parts: PackedPage },
    .cardinality = .one,
});

const part_ids = packed_parts.capacity * 2;
const part_content = rsql.Read(.{
    .sql = "SELECT " ++ content_domain.Field.columns("c", "c.content_id") ++ "," ++ pageBytesSql("c", "c_bytes") ++ content_domain.IdBatch(part_ids).from,
    .Args = content_domain.IdBatch(part_ids).Args,
    .Row = struct {
        c_ref: rsql.Positive,
        c_length: ?u64,
        c_digest: ?[32]u8,
        c_private: ?bool,
        c_form: ?u8,
        c_bytes: rsql.Spill,
    },
    .cardinality = .each,
});

pub const RowScratch = struct {
    held: ?Pointer = null,
    pages: usize = 0,
    lock: std.Io.Mutex = .init,

    const kinds = .{ historical_settings.Row, SettingsRow, EntryRow, start_scan.Row, part_content.Row, overflow_page.Row, set_tools.Row, group_results.Row };
    const alignment = 16;
    const Rows = [
        bytes: {
            var most: usize = 0;
            for (kinds) |Row| {
                std.debug.assert(@alignOf(Row) <= alignment);
                most = @max(most, @sizeOf(Row));
            }
            break :bytes most;
        }
    ]u8;
    pub const Pointer = *align(alignment) Rows;

    pub fn acquire(shared: *RowScratch, io: std.Io) error{OutOfMemory}!Pointer {
        shared.lock.lockUncancelable(io);
        defer shared.lock.unlock(io);
        if (shared.held == null) {
            const bytes = std.heap.c_allocator.rawAlloc(@sizeOf(Rows), .fromByteUnits(alignment), @returnAddress()) orelse return error.OutOfMemory;
            shared.held = @ptrCast(@alignCast(bytes));
        }
        shared.pages += 1;
        return shared.held.?;
    }

    pub fn release(shared: *RowScratch, io: std.Io) void {
        shared.lock.lockUncancelable(io);
        defer shared.lock.unlock(io);
        shared.pages -= 1;
        if (shared.pages != 0) return;
        std.heap.c_allocator.rawFree(shared.held.?[0..], .fromByteUnits(alignment), @returnAddress());
        shared.held = null;
    }
};

test "pages on many threads share one decode scratch, freed when the last page lets go" {
    var shared: RowScratch = .{};
    const Holder = struct {
        fn churn(scratch: *RowScratch, io: std.Io) void {
            for (0..4000) |round| {
                const rows = scratch.acquire(io) catch return;
                rows[round % rows.len] = 1;
                scratch.release(io);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Holder.churn, .{ &shared, std.testing.io });
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(0, shared.pages);
    try std.testing.expect(shared.held == null);
}

const Page = struct {
    scratch: ?RowScratch.Pointer,
    scratch_owner: ?*Store,
    exchange_read: RequestPage.Read,
    message_part: HistoricalInputPart,
    items: [entry_batch]Item,
    items_end: usize,
    empty_bag_id: ?u64,
    parts: [part_batch]Part,
    parts_next: usize,
    parts_end: usize,
    tools: [tool_batch]Tool,
    tools_end: usize,
    tools_walk: ToolWalk,
    tools_from: u64,
    tools_complete: bool,
    results: [result_batch]Result,
    result_positions: [result_batch]u64,
    results_prefetched: usize,
    results_end: usize,
    results_next: usize,
    results_complete: bool,
    entry_bytes_count: usize,
    batch: Shelf(entry_batch * (2 + item_fields.len) + part_batch * 2 + 1),
    held: Shelf(tool_batch * 2),
    bytes: [arena_bytes]u8,
    room: rsql.Spill.Room,

    const part_batch = packed_parts.capacity;

    const arena_bytes = 128 * 1024;

    fn exchange(page: *Page) *RequestPage.Read {
        return &page.exchange_read;
    }

    fn messagePart(page: *Page) *HistoricalInputPart {
        return &page.message_part;
    }

    fn decoded(page: *Page, comptime Row: type) *Row {
        comptime {
            var listed = false;
            for (RowScratch.kinds) |Listed| listed = listed or Listed == Row;
            std.debug.assert(listed);
        }
        return @ptrCast(page.scratch.?);
    }

    fn Shelf(comptime capacity: usize) type {
        return struct {
            ids: [capacity]u64,
            starts: [capacity]u32,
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
        item_parts: ?PackedPage,
        last_page: ?u64,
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
        part_text_ref: ?rsql.Positive,
        part_text_length: ?u64,
        part_text_digest: ?[32]u8,
        part_text_private: ?bool,
        part_text_form: ?u8,
        part_bag_ref: ?rsql.Positive,
        part_bag_length: ?u64,
        part_bag_digest: ?[32]u8,
        part_bag_private: ?bool,
        part_bag_form: ?u8,

        fn leadingReferences(item: *const Item, parts: []Part) error{CorruptStore}!void {
            const text = try content_domain.Field.maybe(item, "part_text");
            const bag = try content_domain.Field.maybe(item, "part_bag");
            for (parts) |*part| {
                const record = &part.record;
                if (text) |field| if (record.text_content_id == item.part_text_ref.?.get()) {
                    part.own = field;
                    part.own_read = true;
                };
                if (bag) |field| if (record.extras_content_id == item.part_bag_ref.?.get()) {
                    part.bag = field;
                    part.bag_read = true;
                };
            }
        }
    };

    const Part = struct {
        position: u64,
        record: packed_parts.Part,
        own: content_domain.Field = .unavailable,
        bag: content_domain.Field = .unavailable,
        own_read: bool = false,
        bag_read: bool = false,

        fn known(part: *const Part, empty_bag: ?u64) bool {
            const record = &part.record;
            const text = record.text_content_id == null or part.own_read;
            return text and ((record.text_length != null and record.extras_content_id == empty_bag) or part.bag_read);
        }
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
        item_ordinal: u64,
        is_call: bool,
        items: ?u64,
        call_ordinal: ?u64,
        served_consistent: bool,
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
        action_gone: bool,
    };

    fn prefetchResult(page: *Page, row: anytype) error{CorruptStore}!void {
        if (page.results_prefetched == result_batch) return error.CorruptStore;
        page.result_positions[page.results_prefetched] = row.session_position.get();
        page.results[page.results_prefetched] = .{
            .item_ordinal = row.item_ordinal orelse return error.CorruptStore,
            .is_call = row.item_kind == 3,
            .items = row.group_items,
            .call_ordinal = row.call_ordinal,
            .served_consistent = row.consistent orelse return error.CorruptStore,
            .call_id_ref = row.call_id_ref,
            .call_id_length = row.call_id_length,
            .call_id_digest = row.call_id_digest,
            .call_id_private = row.call_id_private,
            .call_id_form = row.call_id_form,
            .output_ref = row.content_ref,
            .output_length = row.content_length,
            .output_digest = row.content_digest,
            .output_private = row.content_private,
            .output_form = row.content_form,
            .action_gone = row.action_gone orelse return error.CorruptStore,
        };
        page.results_prefetched += 1;
        page.keep(.batch, row.call_id_ref, row.call_id_bytes.bytes);
        page.keep(.batch, row.content_ref, row.bytes.bytes);
    }

    fn startGroup(page: *Page, position: u64) void {
        var start: usize = 0;
        while (start < page.results_prefetched and page.result_positions[start] != position) start += 1;
        var end = start;
        while (end < page.results_prefetched and page.result_positions[end] == position) end += 1;
        page.results_next = start;
        page.results_end = end;
        const exhausted = page.results_prefetched < result_batch or end < page.results_prefetched;
        page.results_complete = end > start and exhausted;
    }

    fn store(page: *Page, comptime side: Side, row: anytype, out: anytype) void {
        const columns = @typeInfo(@TypeOf(row.*)).@"struct";
        const kept = @typeInfo(@TypeOf(out.*)).@"struct";
        comptime {
            var bytes: usize = 0;
            for (columns.field_types) |Field| bytes += @intFromBool(Field == rsql.Spill);
            std.debug.assert(kept.field_names.len + bytes + @intFromBool(@hasField(@TypeOf(row.*), "slot")) == columns.field_names.len);
        }
        inline for (kept.field_names) |name| @field(out, name) = @field(row, name);
        inline for (columns.field_names, columns.field_types) |name, Field| if (Field == rsql.Spill) {
            const id = name[0 .. name.len - "_bytes".len] ++ "_ref";
            page.keep(side, @field(row, id), @field(row, name).bytes);
        };
    }

    fn free(page: *const Page) struct { start: usize, end: usize } {
        var start: usize = 0;
        for (page.batch.stops[0..page.batch.count]) |stop| start = @max(start, stop);
        var end: usize = arena_bytes;
        for (page.held.starts[0..page.held.count]) |held| end = @min(end, held);
        return .{ .start = start, .end = end };
    }

    fn shelve(page: *Page, comptime side: Side, count: usize) void {
        @field(page, @tagName(side)).count = count;
        page.refreshRoom();
    }

    fn refreshRoom(page: *Page) void {
        const room = page.free();
        page.room.free = page.bytes[room.start..room.end];
    }

    fn keep(page: *Page, comptime side: Side, id: anytype, bytes: ?[]const u8) void {
        const content = (@as(?rsql.Positive, id) orelse return).get();
        const whole = bytes orelse return;
        const shelf = &@field(page, @tagName(side));
        if (shelf.count == shelf.ids.len) return;
        if (std.mem.findScalar(u64, shelf.ids[0..shelf.count], content) != null) return;
        const start = page.place(side, whole) orelse return;
        shelf.ids[shelf.count] = content;
        shelf.starts[shelf.count] = @intCast(start);
        shelf.stops[shelf.count] = @intCast(start + whole.len);
        page.shelve(side, shelf.count + 1);
    }

    fn place(page: *Page, comptime side: Side, whole: []const u8) ?usize {
        const arena: []const u8 = &page.bytes;
        const room = page.free();
        const offset = @intFromPtr(whole.ptr) -% @intFromPtr(arena.ptr);
        if (offset < arena_bytes) {
            std.debug.assert(offset + whole.len <= arena_bytes);
            if (side == .batch) return offset;
            const row_end = @intFromPtr(page.room.end()) - @intFromPtr(arena.ptr);
            if (whole.len > room.end - row_end) return null;
            std.mem.copyBackwards(u8, page.bytes[room.end - whole.len ..][0..whole.len], whole);
            return room.end - whole.len;
        }
        if (whole.len > room.end - room.start) return null;
        const start = if (side == .batch) room.start else room.end - whole.len;
        @memcpy(page.bytes[start..][0..whole.len], whole);
        return start;
    }

    fn spillRoom(page: *Page) *rsql.Spill.Room {
        return &page.room;
    }

    fn find(page: *const Page, id: u64, length: u64) ?[]const u8 {
        const shelf = if (std.mem.findScalar(u64, page.batch.ids[0..page.batch.count], id)) |index|
            .{ page.batch.starts[index], page.batch.stops[index] }
        else if (std.mem.findScalar(u64, page.held.ids[0..page.held.count], id)) |index|
            .{ page.held.starts[index], page.held.stops[index] }
        else
            return null;
        const whole = page.bytes[shelf[0]..shelf[1]];
        return if (whole.len == length) whole else null;
    }

    const PartContent = struct {
        page: *Page,
        decoded: *part_content.Row,
        damaged: bool = false,

        pub fn spillRoom(visitor: *PartContent) *rsql.Spill.Room {
            return &visitor.page.room;
        }

        pub fn visit(visitor: *PartContent, row: *const part_content.Row) bool {
            const page = visitor.page;
            const field = content_domain.Field.of(row, "c") catch {
                visitor.damaged = true;
                return false;
            };
            page.keep(.batch, row.c_ref, row.c_bytes.bytes);
            for (page.parts[0..page.parts_end]) |*part| {
                if (part.record.text_content_id == row.c_ref.get()) part.own = field;
                if (part.record.extras_content_id == row.c_ref.get()) part.bag = field;
            }
            return true;
        }
    };

    pub const Tools = struct {
        keys: set_tools.Args.Buffer = .{},
        args: set_tools.Args = undefined,
        decoded: *set_tools.Row,
        keyed: Keyed(Page, tool_batch, tool_rows) = .{},

        pub fn spillRoom(tools: *Tools) *rsql.Spill.Room {
            return tools.keyed.room();
        }

        pub fn visit(tools: *Tools, row: *const set_tools.Row) bool {
            const page = tools.keyed.route(row.slot) orelse return !tools.keyed.failed;
            page.store(.held, row, &page.tools[page.tools_end]);
            page.tools_end += 1;
            return true;
        }
    };

    pub const Results = struct {
        page: *Page,
        decoded: *group_results.Row,
        pub fn spillRoom(results: *Results) *rsql.Spill.Room {
            return &results.page.room;
        }

        pub fn visit(results: *Results, row: *const group_results.Row) bool {
            const page = results.page;
            page.store(.batch, row, &page.results[page.results_end]);
            page.results_end += 1;
            return true;
        }
    };

    fn queueResults(page: *Page, a: *ReadAccess, view: *RequestPage, visitor: *Results) void {
        page.results_prefetched = 0;
        page.results_end = 0;
        page.results_next = 0;
        visitor.* = .{ .page = page, .decoded = page.decoded(group_results.Row) };
        a.readEach(group_results, .{
            .operation = view.binding.operation_id,
            .source = view.active_tool_group_source_id.?,
            .from = if (view.active_tool_group_item) |last| last + 1 else 0,
        }, result_batch, visitor);
    }

    fn startTools(page: *Page, view: *const RequestPage, walk: ToolWalk, ordinal: u64) void {
        if (view.inline_readers == 0) page.shelve(.held, 0);
        page.tools_end = 0;
        page.tools_walk = walk;
        page.tools_from = ordinal;
        page.tools_complete = false;
    }

    fn queueTools(page: *Page, a: anytype, view: *RequestPage, keys: Keys, visitor: *Tools, walk: ToolWalk, ordinal: u64) void {
        page.startTools(view, walk, ordinal);
        visitor.* = .{ .decoded = page.decoded(set_tools.Row) };
        visitor.keyed.members[0] = page;
        if (walk.position == 0) {
            visitor.keys.add(.{ .slot = 0, .tool_set = walk.set, .ordinal = ordinal });
            visitor.args = visitor.keys.args();
            a.readEachFrom(set_tools, &visitor.args, tool_batch, visitor);
        } else a.readEach(declared_tools, .{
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

fn historicalEntry(view: *RequestPage, row: anytype) error{CorruptStore}!HistoricalEntry {
    const kind: HistoricalEntryKind = switch (row.entry_kind) {
        1 => .user,
        2 => .instruction,
        3 => .provider_output,
        4 => .operation,
        5 => .skill,
        6 => .agents_md,
        7 => .tool_results,
        else => return error.CorruptStore,
    };
    if (kind == .tool_results) {
        if (row.consistent != true) return error.CorruptStore;
        return .{
            .position = row.session_position.get(),
            .kind = .tool_results,
            .tool_group_source = (row.group_source orelse return error.CorruptStore).get(),
        };
    }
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

fn outputAt(view: *RequestPage, position: u64) error{CorruptStore}!HistoricalOutput {
    const page = view.page orelse return error.CorruptStore;
    const row = for (page.items[0..page.items_end]) |*item| {
        if (item.session_position.get() == position) break item;
    } else return error.CorruptStore;
    const kind = std.enums.fromInt(OutputItemKind, row.item_kind) orelse return error.CorruptStore;
    const phase = std.enums.fromInt(output_format.NeutralPhase, row.phase) orelse return error.CorruptStore;
    if (row.part_count != 0 and kind != .reasoning and kind != .message) return error.CorruptStore;
    if (kind != .web_search_call) {
        if ((row.part_count != 0) != (row.item_parts != null)) return error.CorruptStore;
        const last: ?u64 = if (row.part_count > packed_parts.capacity) packed_parts.pageIndex(row.part_count - 1) * packed_parts.capacity else null;
        if (row.last_page != last) return error.CorruptStore;
    }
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
    const bag = try HistoricalContent.bagOf(view, try content_domain.Field.of(row, "bag"));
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
    const cursor = &view.output_parts.?;
    if (cursor.next == cursor.count) return false;
    const page = view.page.?;
    while (page.parts_next < page.parts_end and page.parts[page.parts_next].position < cursor.position) page.parts_next += 1;
    return page.parts_next == page.parts_end or page.parts[page.parts_next].position != cursor.position;
}

pub fn messagePartFrom(a: *ReadAccess, view: *RequestPage) !RequestPage.MessageProgress {
    try view.bindRows(a.store);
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
    try view.bindRows(self);
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    var access: ReadAccess = .open(&entry);
    defer access.deinit();
    return entry.finishSessionRead(Ordinary.none, partsFrom(&access, view));
}

fn appendParts(page: *Page, position: u64, first: u64, count: u64, bytes: []const u8) error{CorruptStore}!void {
    var buffer: [packed_parts.capacity]packed_parts.Part = undefined;
    const records = try packed_parts.decode(packed_parts.pageIndex(first), bytes, &buffer);
    if (records.len != @min(count - first, packed_parts.capacity)) return error.CorruptStore;
    for (records, 0..) |record, index| {
        if (record.ordinal != first + index or record.array == 3) return error.CorruptStore;
        page.parts[page.parts_end + index] = .{ .position = position, .record = record };
    }
    page.parts_end += records.len;
}

fn partsFrom(a: *ReadAccess, view: *RequestPage) !void {
    const cursor = &view.output_parts.?;
    const page = view.page.?;
    page.parts_next = 0;
    page.parts_end = 0;
    errdefer page.parts_end = 0;
    if (cursor.next == 0) {
        for (page.items[0..page.items_end]) |*item| {
            const position = item.session_position.get();
            if (position < cursor.position or item.part_count == 0) continue;
            if (@min(item.part_count, packed_parts.capacity) > Page.part_batch - page.parts_end) break;
            const bytes = if (item.item_parts) |*value| value.slice() else break;
            const first = page.parts_end;
            appendParts(page, position, 0, item.part_count, bytes) catch break;
            try item.leadingReferences(page.parts[first..page.parts_end]);
            if (item.part_count > packed_parts.capacity) break;
        }
        if (page.parts_end == 0 or page.parts[0].position != cursor.position) return error.CorruptStore;
    } else {
        const row = page.decoded(overflow_page.Row);
        const first = if (cursor.next == packed_parts.capacity) 0 else cursor.next - packed_parts.capacity + 1;
        a.read(overflow_page, .{ .operation = cursor.operation_id, .item = cursor.item_ordinal, .first = first }, row);
        try store_access.runAs(a, error.CorruptStore);
        if (row.first_ordinal != cursor.next) return error.CorruptStore;
        try appendParts(page, cursor.position, cursor.next, cursor.count, row.item_parts.slice());
    }
    if (view.inline_readers == 0) page.shelve(.batch, page.entry_bytes_count);
    for (page.parts[0..page.parts_end]) |*part| {
        if (!part.known(page.empty_bag_id)) break;
    } else return;
    var args: part_content.Args = undefined;
    inline for (@typeInfo(part_content.Args).@"struct".field_names, 0..) |name, index| {
        const record = &page.parts[@min(index / 2, page.parts_end - 1)].record;
        @field(args, name) = if (index % 2 == 0) record.extras_content_id else record.text_content_id orelse record.extras_content_id;
    }
    var visitor: Page.PartContent = .{ .page = page, .decoded = page.decoded(part_content.Row) };
    a.readEachFrom(part_content, &args, part_ids, &visitor);
    try store_access.runAs(a, error.HistoricalEntryReadFailed);
    if (visitor.damaged) return error.CorruptStore;
}

fn nextPart(view: *RequestPage) error{CorruptStore}!?HistoricalPart {
    const cursor = &view.output_parts.?;
    const page = view.page.?;
    if (cursor.next == cursor.count) {
        if (cursor.text) |text| if (!text.unavailable and text.next != text.length) return error.CorruptStore;
        view.output_parts = null;
        return null;
    }
    const part = &page.parts[page.parts_next];
    const row = &part.record;
    if (row.ordinal != cursor.next) return error.CorruptStore;
    const array = std.enums.fromInt(output_format.PartArray, row.array) orelse return error.CorruptStore;
    const kind = std.enums.fromInt(output_format.PartKind, row.kind) orelse return error.CorruptStore;
    if (!partFits(cursor.kind, array, kind)) return error.CorruptStore;
    const text: ?HistoricalContent = switch (kind) {
        .opaque_block => null,
        .output_text, .refusal => ranged: {
            const length = row.text_length orelse return error.CorruptStore;
            const whole = &cursor.text.?;
            if (whole.unavailable) break :ranged HistoricalContent.unavailable(view, "");
            if (length > whole.length - whole.next) return error.CorruptStore;
            defer whole.next += length;
            break :ranged .{ .view = view, .content_id = whole.content_id, .length = length, .digest = whole.digest, .text_start = whole.next };
        },
        .summary_text, .reasoning_text => try HistoricalContent.of(view, part.own, null, ""),
    };
    const neutral = cursor.replay == .neutral;
    const bag = if (neutral) null else try HistoricalContent.bagOf(view, part.bag);
    if (kind == .opaque_block and bag == null and !neutral and part.bag == .present) return error.CorruptStore;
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
        .function_call, .compaction, .web_search_call, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => false,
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

const served_consistent_sql = "coalesce(item.call_name_content_id=tool_call.name_content_id AND item.call_id_content_id=tool_call.call_id_content_id " ++
    "AND item.call_arguments_content_id=tool_call.arguments_content_id,0)";

fn groupResultJoinsOnly() []const u8 {
    return "LEFT JOIN model_output_item tool_call ON tool_call.operation_id=item.source_operation_id AND tool_call.item_ordinal=item.source_item_ordinal AND tool_call.item_kind=3 " ++
        "LEFT JOIN action_operation action ON action.parent_operation_id=tool_call.operation_id AND action.call_ordinal=tool_call.call_ordinal ";
}

fn groupResultJoins(comptime output: []const u8) []const u8 {
    return groupResultJoinsOnly() ++ content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++ content_domain.Field.join(output, output_reference);
}

const group_results = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT item.source_item_ordinal AS item_ordinal,item.item_kind=3 AS is_call,source.output_item_count AS items,tool_call.call_ordinal," ++
        served_consistent_sql ++ " AS served_consistent," ++ content_domain.Field.columns("call_id", "tool_call.call_id_content_id") ++ "," ++ pageBytesSql("call_id", "call_id_bytes") ++ "," ++
        content_domain.Field.columns("output", output_reference) ++ "," ++ pageBytesSql("output", "output_bytes") ++ ",action.action_id IS NULL AS action_gone " ++
        "FROM model_call current " ++
        "CROSS JOIN model_call source ON source.operation_id=?2 AND source.session_ref=current.session_ref " ++
        "CROSS JOIN conversation_entry item @index(conversation_entry_item) ON item.source_operation_id=source.operation_id AND item.source_item_ordinal>=?3 " ++
        groupResultJoins("output") ++
        "WHERE current.operation_id=?1 AND " ++ store_schema.resolutionIs("source.resolution_code", .tool_proposals) ++ " " ++
        "ORDER BY item.source_item_ordinal LIMIT " ++ std.fmt.comptimePrint("{d}", .{result_batch}),
    .Args = struct { operation: u64, source: u64, from: u64 },
    .Row = struct {
        item_ordinal: u64,
        is_call: bool,
        items: ?u64,
        call_ordinal: ?u64,
        served_consistent: bool,
        call_id_ref: ?rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        call_id_form: ?u8,
        call_id_bytes: rsql.Spill,
        output_ref: ?rsql.Positive,
        output_length: ?u64,
        output_digest: ?[32]u8,
        output_private: ?bool,
        output_form: ?u8,
        output_bytes: rsql.Spill,
        action_gone: bool,
    },
    .cardinality = .each,
});

fn nextGroupResult(a: *ReadAccess, view: *RequestPage) !?HistoricalToolResult {
    std.debug.assert(view.active_tool_group_source_id != null);
    const page = view.page.?;
    while (true) {
        if (page.results_next == page.results_end and !page.results_complete) {
            var results: Page.Results = undefined;
            page.queueResults(a, view, &results);
            try store_access.runAs(a, error.HistoricalEntryReadFailed);
            page.results_complete = page.results_end < result_batch;
        }
        if (page.results_next == page.results_end) {
            const read = if (view.active_tool_group_item) |last| last + 1 else 0;
            if (view.active_tool_group_count == 0 or read != view.active_tool_group_items) return error.CorruptStore;
            view.active_tool_group_source_id = null;
            view.active_tool_group_count = 0;
            return null;
        }
        const row = &page.results[page.results_next];
        if (row.item_ordinal != if (view.active_tool_group_item) |last| last + 1 else 0) return error.CorruptStore;
        view.active_tool_group_item = row.item_ordinal;
        view.active_tool_group_items = row.items orelse return error.CorruptStore;
        if (row.is_call) break;
        page.results_next += 1;
    }
    const row = &page.results[page.results_next];
    if (row.call_ordinal != view.active_tool_group_count or !row.served_consistent) return error.CorruptStore;
    const call_id = try HistoricalContent.of(view, try content_domain.Field.maybe(row, "call_id") orelse return error.CorruptStore, false, "");
    var input: ?HistoricalInput = null;
    var output: ?HistoricalContent = null;
    const stored = try content_domain.Field.maybe(row, "output") orelse if (row.action_gone) @as(content_domain.Field, .unavailable) else return error.CorruptStore;
    switch (stored) {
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
