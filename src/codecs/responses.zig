const std = @import("std");
const codec_abi = @import("../codec_abi.zig");
const json = @import("json.zig");
const event_scan = @import("event_scan.zig");
const clock_read = @import("responses_clock.zig");
const import_transcript = @import("../import_transcript.zig");
const Codec = @import("../provider_name.zig").Codec;

pub const dialect: codec_abi.Dialect = .openai_responses;
pub const text_before_calls = false;
pub const tool_result_images = true;

pub const manifest: codec_abi.Manifest = .{
    .observe = .{
        .request_id = "x-request-id",
        .model = "openai-model",
        .alternate_model = "x-openai-model",
        .turn_state = "x-codex-turn-state",
        .primary_used = "x-codex-primary-used-percent",
        .primary_minutes = "x-codex-primary-window-minutes",
        .primary_reset_at = "x-codex-primary-reset-at",
        .secondary_used = "x-codex-secondary-used-percent",
        .secondary_minutes = "x-codex-secondary-window-minutes",
        .secondary_reset_at = "x-codex-secondary-reset-at",
    },
};

const ItemHeader = codec_abi.ItemHeader;
const Pieces = codec_abi.Pieces;

pub const Version = enum {
    one,
    two,
    three,
    open,
    client_clock,
    plan_clock,

    pub fn declaresTools(self: Version) bool {
        return self == .two or self == .three;
    }

    pub fn carriesEffort(self: Version) bool {
        return self == .two;
    }

    pub fn codec(self: Version) Codec {
        return switch (self) {
            .one => .@"openai-responses/1",
            .two => .@"openai-responses/2",
            .client_clock => .@"openai-client-clock/1",
            .plan_clock => .@"openai-plan-clock/1",
            .three => .@"openai-responses/3",
            .open => .@"open-responses/1",
        };
    }

    pub fn reasonsPersistently(self: Version) bool {
        return self.codec().reasonsPersistently();
    }

    pub fn instructsAtTop(self: Version) bool {
        return self == .one or self == .open;
    }

    /// Open Responses: servers may route prefix caching by `prompt_cache_key` (Meta's does, and misses most of its
    /// cache without one); OpenAI's own versions route by the `session-id` header.
    pub fn routesCacheByKey(self: Version) bool {
        return self == .open;
    }

    pub fn compacts(self: Version) bool {
        return self != .open;
    }

    /// Open Responses: servers may accept only `tool_choice` "auto" (Meta's does).
    pub fn forbidsCallsByChoice(self: Version) bool {
        return self != .open;
    }
};

const no_calls = ",\"tool_choice\":\"none\"";
const no_calls_in_words = ",{\"type\":\"input_text\",\"text\":\"" ++ codec_abi.summary_without_calls ++ "\"}";
const compaction_request = no_calls ++ ",\"context_management\":[{\"type\":\"compaction\",\"compact_threshold\":1000}]";

pub const Input = enum(u2) {
    unopened,
    first,
    comma,
    owed,

    const Event = enum { item, open, tools };
    const Step = struct { literal: ?[]const u8, next: Input };

    fn step(input: Input, event: Event) ?Step {
        return switch (event) {
            .item => switch (input) {
                .unopened => .{ .literal = ",\"input\":[", .next = .comma },
                .comma => .{ .literal = ",", .next = .comma },
                .first, .owed => .{ .literal = null, .next = .comma },
            },
            .open => switch (input) {
                .unopened => .{ .literal = ",\"input\":[", .next = .first },
                .comma => .{ .literal = ",", .next = .owed },
                .first => .{ .literal = null, .next = .first },
                .owed => .{ .literal = null, .next = .owed },
            },
            .tools => switch (input) {
                .unopened => .{ .literal = ",\"input\":[", .next = .first },
                .comma => .{ .literal = null, .next = .comma },
                .first => .{ .literal = null, .next = .first },
                .owed => null,
            },
        };
    }
};

const ToolList = enum {
    empty,
    written,

    const Event = enum { open, tool, close };
    const Step = struct { comma: bool, next: ToolList };

    fn step(list: ToolList, event: Event) Step {
        return switch (event) {
            .open, .close => .{ .comma = false, .next = .empty },
            .tool => .{ .comma = list == .written, .next = .written },
        };
    }
};

pub const Carry = struct {
    input: packed struct { state: Input = .unopened, count: u30 = 0 } align(1) = .{},
    version: Version,
    effort: ?codec_abi.ReplayEffort = null,
};

pub fn initial(version: Version, starting_effort: ?codec_abi.Effort) Carry {
    return switch (version) {
        .one, .three, .open, .client_clock, .plan_clock => .{ .version = version },
        .two => .{ .version = .two, .effort = replayed(effortAtTop(starting_effort)) },
    };
}

fn effortAtTop(effort: ?codec_abi.Effort) ?codec_abi.Effort {
    return if (effort == .persistent) null else effort;
}

// OpenAI (probed 2026-12-12): persistent reasoning is no reasoning.effort value; a configuration_update input item
// turns it on and off on both the API and the Codex backend, which refuses a top-level clock tool.
const persistent_on = "{\"type\":\"configuration_update\",\"reasoning\":{\"experimental\":{\"persistent\":{\"deadline\":\"24h\"}}},\"tools\":{\"add\":[{\"definition\":{\"type\":\"clock\"}}]}}";

fn replayed(effort: ?codec_abi.Effort) ?codec_abi.ReplayEffort {
    return switch (effort orelse return null) {
        .none => .none,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
        .max => .max,
        .persistent => .persistent,
    };
}

fn effortUpdate(in_force: ?codec_abi.ReplayEffort, comptime effort: []const u8) []const u8 {
    const update = "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"" ++ effort ++ "\"}";
    return if (in_force == .persistent) update ++ ",\"tools\":{\"remove\":[{\"type\":\"clock\"}]}}" else update ++ "}";
}

pub const Encoder = struct {
    offered_clock: bool = false,
    carry: Carry,
    omit_reasoning_text: bool = false,
    array: codec_abi.PartArray = .none,
    tools: ToolList = .empty,
    compact: bool = false,
    summarize: bool = false,

    input_part_comma: bool = false,

    pub fn encodeItem(self: *Encoder, header: *const ItemHeader, out: *Pieces) error{Declined}!void {
        out.* = .{ .len = 0 };
        switch (header.item) {
            .settings => |*settings| {
                out.literal("{\"model\":\"");
                out.content(0, .json_string_v1);
                out.literal(envelope);
                if (self.carry.version.routesCacheByKey()) out.literal(cache_key);
                const requested = switch (self.carry.version) {
                    .one, .three, .open, .client_clock, .plan_clock => settings.effort,
                    .two => settings.starting_effort,
                };
                if (requested == .persistent and !self.carry.version.reasonsPersistently()) return error.Declined;
                if (self.carry.version.codec().clientClock()) {
                    if (settings.effort != .persistent) return error.Declined;
                    out.literal(",\"reasoning\":{\"effort\":\"disabled\"}");
                } else if (effortAtTop(requested)) |effort| out.literal(switch (effort) {
                    inline else => |value| ",\"reasoning\":{\"effort\":\"" ++ @tagName(value) ++ "\"}",
                });
            },
            .message => |author| {
                if (author == .instruction and self.carry.version.instructsAtTop() and self.carry.input.state == .unopened) {
                    out.literal(",\"instructions\":\"");
                    out.content(0, .json_string_v1);
                    out.literal("\"");
                    try self.moveInput(out, .open);
                    return;
                }
                try self.moveInput(out, .item);
                out.literal(switch (author) {
                    .user => "{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"",
                    .instruction => "{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"",
                });
                if (header.has(1)) {
                    out.content(1, .json_string_v1);
                    out.literal("\"},{\"type\":\"input_text\",\"text\":\"");
                }
                out.content(0, .json_string_v1);
                out.literal("\"}]}");
            },
            .output_open => |output| {
                try self.moveInput(out, .item);
                self.omit_reasoning_text = output.omit_reasoning_text;
                self.array = .none;
                switch (output.kind) {
                    .reasoning => out.literal("{\"type\":\"reasoning\""),
                    .compaction => out.literal("{\"type\":\"compaction\""),
                    .web_search_call => out.literal("{\"type\":\"web_search_call\""),
                    .reasoning_deadline => out.literal("{\"type\":\"reasoning_deadline\""),
                    .current_time_reminder => out.literal("{\"type\":\"current_time_reminder\""),
                    .clock_call => out.literal("{\"type\":\"clock_call\""),
                    .configuration_update => {
                        out.literal("{\"type\":\"configuration_update\"");
                        if (output.returned_effort) |effort| self.carry.effort = effort;
                    },
                    .clock_call_output => out.literal("{\"type\":\"clock_call_output\""),
                    .message => out.literal(switch (output.phase) {
                        .unphased => "{\"type\":\"message\",\"role\":\"assistant\"",
                        .commentary => "{\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"commentary\"",
                        .final_answer => "{\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"final_answer\"",
                    }),
                    .function_call => {
                        out.literal("{\"type\":\"function_call\",\"name\":\"");
                        out.content(0, .json_string_v1);
                        out.literal("\",\"call_id\":\"");
                        out.content(1, .json_string_v1);
                        out.literal("\",\"arguments\":\"");
                        out.content(2, .json_string_v1);
                        if (self.carry.version.declaresTools()) {
                            out.literal("\",\"namespace\":\"");
                            out.content(0, .json_string_v1);
                        }
                        out.literal("\"");
                    },
                }
            },
            .output_part => |part| {
                if (self.omit_reasoning_text and part.array == .content) return;
                if (self.array == part.array) {
                    out.literal(",");
                } else {
                    if (self.array != .none) out.literal("]");
                    out.literal(if (part.array == .content) ",\"content\":[" else ",\"summary\":[");
                    self.array = part.array;
                }
                if (header.has(0)) {
                    out.literal(switch (part.kind) {
                        .output_text => "{\"type\":\"output_text\",\"text\":\"",
                        .refusal => "{\"type\":\"refusal\",\"refusal\":\"",
                        .summary_text => "{\"type\":\"summary_text\",\"text\":\"",
                        .reasoning_text => "{\"type\":\"reasoning_text\",\"text\":\"",
                        .opaque_block => return error.Declined,
                    });
                    out.content(0, .json_string_v1);
                    if (header.has(1)) {
                        out.literal("\",");
                        out.content(1, .verbatim);
                        out.literal("}");
                    } else out.literal("\"}");
                } else {
                    out.literal("{");
                    out.content(1, .verbatim);
                    out.literal("}");
                }
            },
            .output_close => {
                if (self.array != .none) out.literal("]");
                if (header.has(0)) {
                    out.literal(",");
                    out.content(0, .verbatim);
                }
                out.literal("}");
            },
            .tool_result => {
                try self.moveInput(out, .item);
                out.literal("{\"type\":\"function_call_output\",\"call_id\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"output\":\"");
                out.content(1, .json_string_v1);
                out.literal("\"}");
            },
            .image_message_open => |author| {
                try self.moveInput(out, .item);
                self.input_part_comma = false;
                out.literal(switch (author) {
                    .user => "{\"role\":\"user\",\"content\":[",
                    .instruction => "{\"role\":\"developer\",\"content\":[",
                });
            },
            .image_tool_open => {
                try self.moveInput(out, .item);
                self.input_part_comma = false;
                out.literal("{\"type\":\"function_call_output\",\"call_id\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"output\":[");
            },
            .input_text => {
                if (self.input_part_comma) out.literal(",");
                self.input_part_comma = true;
                out.literal("{\"type\":\"input_text\",\"text\":\"");
                out.content(0, .json_string_v1);
                out.literal("\"}");
            },
            .input_image => |mime| {
                if (self.input_part_comma) out.literal(",");
                self.input_part_comma = true;
                out.literal(switch (mime) {
                    inline else => |format| comptime "{\"type\":\"input_image\",\"image_url\":\"data:" ++ format.mime() ++ ";base64,",
                });
                out.base64(0);
                out.literal("\",\"detail\":\"auto\"}");
            },
            .image_message_close, .image_tool_close => out.literal("]}"),
            .operation => |effort| try self.operationEffort(effort, out),
            .effort_update => |effort| if (self.carry.version.carriesEffort()) try self.changeEffort(effort, out) else try self.operationEffort(effort, out),
            .declare_open => {
                if (!self.carry.version.declaresTools()) return error.Declined;
                try self.moveInput(out, .item);
                self.moveTools(out, .open);
                out.literal("{\"type\":\"additional_tools\",\"role\":\"developer\",\"tools\":[");
            },
            .declared_tool => {
                if (!self.carry.version.declaresTools()) return error.Declined;
                self.functionTool(out, false);
            },
            .declare_close => {
                if (!self.carry.version.declaresTools()) return error.Declined;
                self.moveTools(out, .close);
                out.literal("]}");
            },
            .history_start => try self.moveInput(out, .open),
            .history_end => {},
            .compaction_trigger => switch (self.carry.version) {
                .one, .two, .client_clock => {
                    try self.moveInput(out, .item);
                    out.literal("{\"type\":\"compaction_trigger\"}");
                },
                .three, .plan_clock => self.compact = true,
                .open => return error.Declined,
            },
            .summary_request => {
                try self.moveInput(out, .item);
                out.literal("{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"");
                out.content(0, .json_string_v1);
                out.literal(if (self.carry.version.forbidsCallsByChoice()) "\"}]}" else "\"}" ++ no_calls_in_words ++ "]}");
                self.summarize = true;
            },
            .tools_start => {
                try self.moveInput(out, .tools);
                self.moveTools(out, .open);
                out.literal("],\"tools\":[");
            },
            .required_read => {
                if (!self.carry.version.codec().clientClock() or self.offered_clock) return error.Declined;
                self.functionTool(out, true);
                self.offered_clock = true;
            },
            .tool => {
                if (self.carry.version.declaresTools()) return error.Declined;
                self.functionTool(out, false);
            },
            .web_search => {
                self.moveTools(out, .tool);
                out.literal("{\"type\":\"web_search\",\"external_web_access\":true}");
            },
            .text_format => if (header.has(0)) {
                out.literal("],\"text\":{\"verbosity\":\"low\",\"format\":{\"type\":\"json_schema\",\"name\":\"rui_output\",\"strict\":true,\"schema\":");
                out.content(0, .verbatim);
                out.literal("}}");
            } else out.literal("],\"text\":{\"verbosity\":\"low\"}"),
            .request_end => {
                if (self.carry.version.codec().clientClock() and !self.offered_clock) return error.Declined;
                out.literal(if (self.compact) compaction_request ++ "}" else if (self.summarize and self.carry.version.forbidsCallsByChoice()) no_calls ++ "}" else "}");
            },
        }
    }

    fn functionTool(self: *Encoder, out: *Pieces, clock: bool) void {
        self.moveTools(out, .tool);
        out.literal(if (clock)
            "{\"type\":\"namespace\",\"name\":\"clock\",\"description\":\"UTC time\",\"tools\":[{\"type\":\"function\",\"name\":\""
        else
            "{\"type\":\"function\",\"name\":\"");
        out.content(0, .json_string_v1);
        out.literal("\",\"description\":\"");
        out.content(1, .json_string_v1);
        out.literal("\",\"strict\":false,\"parameters\":");
        out.content(2, .verbatim);
        out.literal(if (clock) "}]}" else "}");
    }

    fn operationEffort(self: *Encoder, effort: ?codec_abi.Effort, out: *Pieces) error{Declined}!void {
        const version = self.carry.version;
        if (version.codec().clientClock()) {
            if (effort != .persistent) return error.Declined;
            if (self.carry.effort != null) try self.changeEffort(null, out);
            return;
        }
        const choice = effort orelse return;
        if (!version.reasonsPersistently() and choice == .persistent) return error.Declined;
        if (replayed(choice) == self.carry.effort) return;
        if (!version.carriesEffort() and self.carry.effort == null and choice != .persistent) return;
        try self.changeEffort(choice, out);
    }

    fn changeEffort(self: *Encoder, effort: ?codec_abi.Effort, out: *Pieces) error{Declined}!void {
        const item = if (effort) |choice| switch (choice) {
            .persistent => if (self.carry.effort == .persistent) return else persistent_on,
            inline else => |value| effortUpdate(self.carry.effort, @tagName(value)),
        } else effortUpdate(self.carry.effort, "disabled");
        try self.moveInput(out, .item);
        out.literal(item);
        self.carry.effort = replayed(effort);
    }

    fn moveInput(self: *Encoder, out: *Pieces, event: Input.Event) error{Declined}!void {
        const step = self.carry.input.state.step(event) orelse return error.Declined;
        if (step.literal) |literal| out.literal(literal);
        if (event == .item) {
            out.input_index = self.carry.input.count;
            self.carry.input.count += 1;
        }
        self.carry.input.state = step.next;
    }

    fn moveTools(self: *Encoder, out: *Pieces, event: ToolList.Event) void {
        const step = self.tools.step(event);
        if (step.comma) out.literal(",");
        self.tools = step.next;
    }
};

pub const RequestHeader = enum(u8) { accept, @"session-id", originator };

pub fn requestHeaders(settings: *const codec_abi.Settings, out: *codec_abi.Headers) void {
    out.clear();
    out.add(RequestHeader.accept, "text/event-stream");
    out.add(RequestHeader.@"session-id", &std.fmt.bytesToHex(settings.session_affinity, .lower));
    out.add(RequestHeader.originator, "rui");
}

const RefusalCode = enum {
    insufficient_quota,
    credit_balance_exhausted,
    api_key_spend_limit_exceeded,
    organization_usage_limit_exceeded,
    organization_spend_limit_exceeded,
    project_spend_limit_exceeded,
    usage_limit_reached,
    subscription_sharing_usage_limit_exceeded,
    subscription_sharing_usage_unavailable,
    usage_not_included,
    cyber_policy,
    bio_policy,
    misalignment_policy_violation,
    invalid_prompt,
    model_not_found,
};

fn refusalOf(code: []const u8) ?codec_abi.Refusal {
    return switch (std.meta.stringToEnum(RefusalCode, code) orelse return null) {
        .insufficient_quota,
        .credit_balance_exhausted,
        .api_key_spend_limit_exceeded,
        .organization_usage_limit_exceeded,
        .organization_spend_limit_exceeded,
        .project_spend_limit_exceeded,
        .usage_limit_reached,
        .subscription_sharing_usage_limit_exceeded,
        .subscription_sharing_usage_unavailable,
        => .quota,
        .usage_not_included => .plan,
        .cyber_policy, .bio_policy, .misalignment_policy_violation, .invalid_prompt => .policy,
        .model_not_found => .model_unavailable,
    };
}

comptime {
    for (std.meta.fieldNames(RefusalCode)) |name| std.debug.assert(name.len <= json.max_text_bytes);
}

const Authority = union(enum) { absent, unreadable, text: []const u8 };

fn refusalWord(code: Authority, kind: Authority) ?[]const u8 {
    const named = switch (code) {
        .absent => kind,
        .unreadable, .text => code,
    };
    return switch (named) {
        .text => |text| text,
        .absent, .unreadable => null,
    };
}

const empty_error: codec_abi.ErrorBody = .{ .context_overflow = false, .refusal = null, .resets_at = null, .report = .{ .code = null, .message = null } };

fn classifyWord(body: *codec_abi.ErrorBody, word: []const u8) void {
    if (std.mem.eql(u8, word, "context_length_exceeded")) {
        body.context_overflow = true;
    } else {
        body.refusal = refusalOf(word);
    }
}

pub fn streamFailure(body: codec_abi.ErrorBody) Verdict {
    return .{ .failed = .{
        .reason = if (body.context_overflow) .context_overflow else .reported_provider_failure,
        .refusal = body.refusal,
        .resets_at = body.resets_at,
        .report = body.report,
    } };
}

pub fn classify(scratch: *ClassifyScratch, body: []const u8, out: *codec_abi.ErrorBody) void {
    out.* = empty_error;
    scratch.init();
    scratch.reader.read(body, scratch) catch {
        scratch.error_object = false;
        return;
    };
    scratch.find(out);
}

pub fn effortChangeRefused(scratch: *const ClassifyScratch, status: u16, body: []const u8, effort_input: ?u32) bool {
    if (status != 400 and status != 422) return false;
    if (scratch.envelope.get(.@"error").count != 1 or !scratch.error_object) return false;
    if (scratch.failure.get(.param).count != 1 or scratch.failure.get(.code).count > 1 or scratch.failure.get(.type).count > 1) return false;
    const code = scratch.code[0..scratch.code_length];
    const invalid = for ([_][]const u8{ "unsupported_value", "unsupported_parameter", "invalid_value", "invalid_parameter", "invalid_request_error", "unknown_parameter", "unsupported_item_type" }) |known| {
        if (std.mem.eql(u8, code, known)) break true;
    } else scratch.code_length == 0 and scratch.invalid_request_type;
    if (!invalid) return false;
    var param: json.Text = undefined;
    json.decode(slice(body, scratch.failure.get(.param).string() orelse return false), &param);
    const name = param.slice() orelse return false;
    if (std.mem.eql(u8, name, "reasoning.effort")) return true;
    var buffer: [32]u8 = undefined;
    const input = std.fmt.bufPrint(&buffer, "input[{d}]", .{effort_input orelse return false}) catch unreachable;
    const field = std.mem.cutPrefix(u8, name, input) orelse return false;
    if (std.mem.eql(u8, field, ".reasoning.effort")) return true;
    if (!std.mem.eql(u8, field, ".type")) return false;
    const message = ClassifyScratch.message(&scratch.failure) orelse return false;
    const text = body[@intCast(message.start)..][0..@intCast(message.length)];
    for ([_][]const u8{
        "configuration_update is not supported",
        "'configuration_update' is not supported",
        "Invalid value: 'configuration_update'",
        "Unsupported value: 'configuration_update'",
        "Unsupported item type: 'configuration_update'",
        "Unsupported input type: 'configuration_update'",
    }) |prefix| if (std.mem.startsWith(u8, text, prefix)) return true;
    return false;
}

pub const ClassifyScratch = struct {
    reader: json.Reader = undefined,
    outer: ?Outer,
    inner: ?Inner,
    error_object: bool,
    envelope: std.enums.EnumArray(Outer, Member),
    failure: std.enums.EnumArray(Inner, Member),
    code: [json.max_text_bytes]u8 = undefined,
    code_length: u8,
    kind: [json.max_text_bytes]u8 = undefined,
    kind_length: u8,
    resets_at: ?u64,
    invalid_request_type: bool,

    const Outer = enum { @"error", message, detail };
    const Inner = enum { code, type, message, detail, resets_at, param };

    const Member = struct {
        count: u2 = 0,
        is_string: bool = false,
        range: Range = .{ .start = 0, .length = 0 },

        fn string(self: Member) ?Range {
            return if (self.is_string) self.range else null;
        }

        fn set(self: *Member, range: Range) void {
            self.is_string = true;
            self.range = range;
        }
    };

    fn init(self: *ClassifyScratch) void {
        self.* = .{
            .outer = null,
            .inner = null,
            .error_object = false,
            .envelope = .initFill(.{}),
            .failure = .initFill(.{}),
            .code_length = 0,
            .kind_length = 0,
            .resets_at = null,
            .invalid_request_type = false,
        };
    }

    fn find(self: *const ClassifyScratch, found: *codec_abi.ErrorBody) void {
        const failure = self.envelope.get(.@"error");
        if (failure.count == 0) {
            found.report.message = report(message(&self.envelope));
            return;
        }
        if (failure.count > 1 or !self.error_object) return;
        const code = self.failure.get(.code);
        const kind = self.failure.get(.type);
        const code_authority: Authority = switch (code.count) {
            0 => .absent,
            1 => if (code.is_string) .{ .text = self.code[0..self.code_length] } else .absent,
            else => .unreadable,
        };
        const kind_authority: Authority = if (kind.count == 1 and kind.is_string) .{ .text = self.kind[0..self.kind_length] } else .absent;
        if (refusalWord(code_authority, kind_authority)) |word| {
            classifyWord(found, word);
            if (found.refusal != null and self.failure.get(.resets_at).count == 1) found.resets_at = self.resets_at;
        }
        const named = code.count == 1 and code.is_string and code.range.length != 0;
        found.report.code = report(if (named) code.range else if (kind.count == 1) kind.string() else null);
        found.report.message = report(message(&self.failure));
    }

    fn message(members: anytype) ?Range {
        const text = members.get(.message);
        if (text.count == 1) return text.string();
        const detail = members.get(.detail);
        return if (detail.count == 1) detail.string() else null;
    }

    fn report(range: ?Range) ?codec_abi.ReportRange {
        const value = range orelse return null;
        return .{ .escape = .json_string_v1, .start = value.start, .length = value.length };
    }

    pub fn key(self: *ClassifyScratch, reader: *const json.Reader, depth: u8) void {
        const name = reader.text() orelse "";
        switch (depth) {
            1 => self.outer = std.meta.stringToEnum(Outer, name),
            2 => if (self.inError()) {
                self.inner = std.meta.stringToEnum(Inner, name);
            },
            else => {},
        }
    }

    pub fn begin(self: *ClassifyScratch, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        _ = reader;
        switch (depth) {
            1 => if (self.outer) |outer| {
                start(self.envelope.getPtr(outer));
                if (outer == .@"error") self.error_object = kind == .object;
            },
            2 => if (self.inError()) if (self.inner) |inner| {
                start(self.failure.getPtr(inner));
                if (inner == .code) self.code_length = 0;
                if (inner == .type) self.kind_length = 0;
                if (inner == .resets_at) self.resets_at = null;
            },
            else => {},
        }
    }

    pub fn end(self: *ClassifyScratch, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        switch (depth) {
            1 => if (kind == .string) if (self.outer) |outer| {
                self.envelope.getPtr(outer).set(reader.string());
            },
            2 => if (self.inError()) if (self.inner) |inner| switch (kind) {
                .string => {
                    self.failure.getPtr(inner).set(reader.string());
                    if (inner == .type) self.invalid_request_type = if (reader.text()) |text| std.mem.eql(u8, text, "invalid_request_error") else false;
                    if (inner == .code) if (reader.text()) |text| {
                        @memcpy(self.code[0..text.len], text);
                        self.code_length = @intCast(text.len);
                    };
                    if (inner == .type) if (reader.text()) |text| {
                        @memcpy(self.kind[0..text.len], text);
                        self.kind_length = @intCast(text.len);
                    };
                },
                .number => if (inner == .resets_at) {
                    self.resets_at = reader.integer;
                },
                else => {},
            },
            else => {},
        }
    }

    fn inError(self: *const ClassifyScratch) bool {
        return self.outer == .@"error" and self.error_object;
    }

    fn start(member: *Member) void {
        member.count +|= 1;
        member.is_string = false;
    }
};

const envelope = "\",\"parallel_tool_calls\":true,\"store\":false,\"stream\":true,\"include\":[\"reasoning.encrypted_content\"]";
/// Open Responses: a server pools requests with the same `prompt_cache_key`.
const cache_key = ",\"prompt_cache_key\":\"rui\"";

const Reason = codec_abi.Reason;
const Range = codec_abi.Range;

const Failure = error{
    ContradictoryProviderOutput,
    LateProviderOutput,
    ProviderConnectionClosed,
    MissingProviderField,
    DuplicateJsonField,
    ExpectedJsonString,
    ProviderValueTooLong,
    InvalidProviderIndex,
    TrailingJson,
    Overflow,
    UnexpectedJsonDelimiter,
    UnsupportedEventType,
    UnsupportedItemType,
    EmptyProviderIdentity,
    UnsupportedResponseStatus,
    UnfinishedProviderOutputItem,
    IncompleteProviderOutput,
    TemporaryProviderFailure,
    ContextOverflow,
    ReasoningDeadlineExceeded,
    ReportedProviderFailure,
    ProviderOutputLimit,
} || Judge.Incompatibility || json.Error;

comptime {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(Reason).@"enum".field_names) |name| {
        const error_name = codec_abi.reasonName(@field(Reason, name));
        std.debug.assert(@field(Failure, error_name) != error.OutOfMemory);
    }
    _ = reasonOf;
}

fn reasonOf(err: Failure) Reason {
    @setEvalBranchQuota(100_000);
    switch (err) {
        inline else => |known| inline for (@typeInfo(Reason).@"enum".field_names) |name| {
            if (comptime std.mem.eql(u8, codec_abi.reasonName(@field(Reason, name)), @errorName(known))) return @field(Reason, name);
        } else @compileError("no reason names " ++ @errorName(known)),
    }
}

const Word = enum {
    @"response.output_item.added",
    @"response.output_item.done",
    @"response.completed",
    @"error",
    @"response.failed",
    @"response.incomplete",
    failed,
    incomplete,
    context_length_exceeded,
    reasoning_deadline_exceeded,
    reasoning,
    compaction,
    function_call,
    message,
    web_search_call,
    reasoning_deadline,
    current_time_reminder,
    clock_call,
    clock_call_output,
    configuration_update,
    completed,
    max_output_tokens,
    assistant,
    commentary,
    partial_answer,
    final_answer,
    direct,
    output_text,
    refusal,
    reasoning_text,
    summary_text,
    url_citation,
    clock,
    curr_time,

    fn of(reader: *const json.Reader) ?Word {
        return std.meta.stringToEnum(Word, reader.text() orelse return null);
    }

    fn kind(word: ?Word) ?codec_abi.OutputKind {
        return switch (word orelse return null) {
            .reasoning => .reasoning,
            .compaction => .compaction,
            .function_call => .function_call,
            .message => .message,
            .web_search_call => .web_search_call,
            .reasoning_deadline => .reasoning_deadline,
            .current_time_reminder => .current_time_reminder,
            .clock_call => .clock_call,
            .clock_call_output => .clock_call_output,
            .configuration_update => .configuration_update,
            else => null,
        };
    }
};

const Shape = enum(u8) { absent, string, object, array, null_value, false_value, true_value, number };

fn shapeOf(reader: *const json.Reader, kind: json.Kind) Shape {
    return switch (kind) {
        .object => .object,
        .array => .array,
        .string => .string,
        .number => .number,
        .literal => switch (reader.literalValue()) {
            .true_value => .true_value,
            .false_value => .false_value,
            .null_value => .null_value,
        },
    };
}

fn valueEnd(reader: *const json.Reader, kind: json.Kind) u64 {
    return if (kind == .number) reader.offset else reader.offset + 1;
}

const max_word_bytes = 256;

const Judge = struct {
    version: Version,
    source: enum { assistant_response, compaction, terminal },
    base: u64,
    id: ?Range,
    call: [3]Range,
    frames: [max_frames]Frame,
    values: [values_count]Value,
    depth: u8,
    ignored: u8,
    result: Value,
    item_kind: ?codec_abi.OutputKind,
    cut: bool,

    const max_frames = 5;

    const Name = enum { type, text, refusal, annotations, persistent, effort, experimental, cell_id, executed_tool_calls, tool_calls_complete, id, status, role, phase, internal_chat_message_metadata_passthrough, content, encrypted_content, summary, name, call_id, arguments, caller, async, namespace, encrypted_function_args, reasoning };
    const name_count = @typeInfo(Name).@"enum".field_names.len;
    const Names = std.bit_set.IntegerBitSet(name_count);

    const capacities = [max_frames]usize{
        name_count,
        reach(&.{ type_fields, metadata_fields, reasoning_fields }),
        reach(&.{ type_fields, refusal_fields, output_text_fields, text_fields, experimental_fields }),
        0,
        reach(&.{type_fields}),
    };
    const starts = blk: {
        var start: [max_frames + 1]usize = undefined;
        start[0] = 0;
        for (capacities, 0..) |capacity, depth| start[depth + 1] = start[depth] + capacity;
        break :blk start;
    };
    const values_count = starts[max_frames];

    fn reach(comptime tables: []const Consumed) usize {
        var count: usize = 0;
        for (tables) |table| {
            for (table.plain) |name| count = @max(count, @as(usize, @backingInt(name)) + 1);
            for (table.nested) |field| count = @max(count, @as(usize, @backingInt(field[0])) + 1);
        }
        return count;
    }

    const Reading = enum { output, reasoning, summary };
    const readings = .{ Reading.output, .reasoning, .summary };
    const Readings = struct { all: bool = false, output: bool = false, reasoning: bool = false, summary: bool = false };

    const Incompatibility = error{
        DuplicateJsonField,
        MissingProviderField,
        ExpectedJsonString,
        ProviderValueTooLong,
        EmptyProviderIdentity,
        UnsupportedItemStatus,
        ContinuationUnavailable,
        UnexpectedJsonDelimiter,
        UnsupportedContentBlock,
        UnsupportedReasoningBlock,
        UnsupportedItemType,
        UnsupportedReasoningText,
        UnsupportedProviderOutput,
        UnsupportedAsyncCall,
        InvalidJsonLiteral,
        UnsupportedCallControl,
        UnsupportedMessageRole,
        UnsupportedMessagePhase,
        MalformedProviderOutput,
        UnsupportedAnnotation,
        UnsupportedCaller,
        UnsupportedMetadataAuthority,
    };

    const Value = struct {
        shape: Shape = .absent,
        word: ?Word = null,
        effort: ?codec_abi.ReplayEffort = null,
        length: u64 = 0,
        duplicate: bool = false,
        failure: ?Incompatibility = null,
        output_failure: ?Incompatibility = null,
        reasoning_failure: ?Incompatibility = null,
        summary_failure: ?Incompatibility = null,
        ambiguous: Readings = .{},

        fn is(self: Value, word: Word) bool {
            return self.shape == .string and self.word == word;
        }

        fn failureAs(self: Value, comptime reading: Reading) ?Incompatibility {
            const slot = @tagName(reading) ++ "_failure";
            return self.failure orelse @field(self, slot);
        }

        fn ambiguousAs(self: Value, comptime reading: Reading) bool {
            const slot = @tagName(reading);
            return self.ambiguous.all or @field(self.ambiguous, slot);
        }

        fn itemKind(self: Value) ?codec_abi.OutputKind {
            return if (self.shape == .string) Word.kind(self.word) else null;
        }
    };

    const Kind = enum { item, block, annotation, caller, metadata, reasoning, experimental, blocks, annotations, ignored };

    const Frame = struct {
        kind: Kind,
        object: bool,
        key: ?Name,
        present: Names,
        fields: []Value,
        aggregate: Value,

        fn lookup(self: *const Frame, name: Name) Value {
            return if (self.present.isSet(@backingInt(name))) self.fields[@backingInt(name)] else .{};
        }

        fn get(self: *const Frame, comptime name: Name) Incompatibility!Value {
            const value = self.lookup(name);
            if (value.duplicate) return error.DuplicateJsonField;
            return value;
        }

        fn string(self: *const Frame, comptime name: Name) Incompatibility!Value {
            const value = try self.get(name);
            return switch (value.shape) {
                .string => value,
                .absent => error.MissingProviderField,
                else => error.ExpectedJsonString,
            };
        }

        fn word(self: *const Frame, comptime name: Name) Incompatibility!Value {
            const value = try self.string(name);
            if (value.length > max_word_bytes) return error.ProviderValueTooLong;
            return value;
        }

        fn identity(self: *const Frame, comptime name: Name) Incompatibility!void {
            if ((try self.string(name)).length == 0) return error.EmptyProviderIdentity;
        }

        fn completed(self: *const Frame) Incompatibility!void {
            if ((try self.get(.status)).shape == .absent) return;
            if (!(try self.word(.status)).is(.completed)) return error.UnsupportedItemStatus;
        }

        fn completedOrCut(self: *const Frame) Incompatibility!bool {
            if ((try self.get(.status)).shape == .absent) return false;
            const status = try self.word(.status);
            if (status.is(.incomplete)) return true;
            if (!status.is(.completed)) return error.UnsupportedItemStatus;
            return false;
        }

        fn encrypted(self: *const Frame, required: bool) Incompatibility!void {
            const value = try self.get(.encrypted_content);
            switch (value.shape) {
                .absent, .string => if (required and value.length == 0) return error.ContinuationUnavailable,
                .null_value => if (required) return error.ExpectedJsonString,
                else => return error.ExpectedJsonString,
            }
        }

        fn blocks(self: *const Frame, comptime name: Name, comptime reading: Reading) Incompatibility!void {
            const value = try self.get(name);
            if (value.shape == .absent) return;
            if (value.shape != .array) return error.UnexpectedJsonDelimiter;
            if (value.failureAs(reading)) |err| return err;
        }

        fn consumesDuplicate(self: *const Frame, comptime field_names: []const Name, comptime reading: ?Reading) bool {
            inline for (field_names) |name| {
                const value = self.lookup(name);
                if (value.duplicate) return true;
                if (if (reading) |consumed| value.ambiguousAs(consumed) else value.ambiguous.all) return true;
            }
            return false;
        }
    };

    const Consumed = struct {
        plain: []const Name = &.{},
        nested: []const struct { Name, Reading } = &.{},

        fn join(comptime a: Consumed, comptime b: Consumed) Consumed {
            return .{ .plain = a.plain ++ b.plain, .nested = a.nested ++ b.nested };
        }

        fn reads(comptime self: Consumed, comptime name: Name, comptime reading: ?Reading) bool {
            if (reading == null) for (self.plain) |field| if (field == name) return true;
            for (self.nested) |field| if (field[0] == name and (reading == null or field[1] == reading.?)) return true;
            return false;
        }

        fn duplicateIn(comptime self: Consumed, frame: *const Frame) bool {
            if (frame.consumesDuplicate(self.plain, null)) return true;
            inline for (self.nested) |field| if (frame.consumesDuplicate(&.{field[0]}, field[1])) return true;
            return false;
        }
    };

    const item_fields: Consumed = .{ .plain = &.{ .type, .id, .status, .internal_chat_message_metadata_passthrough } };
    fn kindFields(comptime kind: codec_abi.OutputKind) Consumed {
        return item_fields.join(switch (kind) {
            .reasoning => .{ .plain = &.{ .text, .encrypted_content }, .nested = &.{ .{ .summary, .summary }, .{ .content, .reasoning } } },
            .compaction => .{ .plain = &.{.encrypted_content} },
            .web_search_call => .{ .plain = &.{.encrypted_content} },
            .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => .{},
            .configuration_update => .{ .plain = &.{.reasoning} },
            .function_call => .{ .plain = &.{ .name, .call_id, .arguments, .caller, .async, .namespace, .encrypted_function_args } },
            .message => .{ .plain = &.{ .role, .phase }, .nested = &.{.{ .content, .output }} },
        });
    }
    const type_fields: Consumed = .{ .plain = &.{.type} };
    const refusal_fields: Consumed = .{ .plain = &.{.refusal} };
    const output_text_fields: Consumed = .{ .plain = &.{.text}, .nested = &.{.{ .annotations, .output }} };
    const text_fields: Consumed = .{ .plain = &.{.text} };
    const reasoning_fields: Consumed = .{ .plain = &.{ .effort, .experimental } };
    const experimental_fields: Consumed = .{ .plain = &.{.persistent} };
    const metadata_fields: Consumed = .{ .plain = &.{ .cell_id, .executed_tool_calls, .tool_calls_complete } };

    fn Rules(comptime consumed: Consumed) type {
        return struct {
            frame: *const Frame,
            const Self = @This();

            fn require(comptime name: Name, comptime reading: ?Reading) void {
                if (!comptime consumed.reads(name, reading)) @compileError("a rule reads " ++ @tagName(name) ++ ", which its fields table does not list");
            }
            fn get(self: Self, comptime name: Name) Incompatibility!Value {
                require(name, null);
                return self.frame.get(name);
            }
            fn string(self: Self, comptime name: Name) Incompatibility!Value {
                require(name, null);
                return self.frame.string(name);
            }
            fn word(self: Self, comptime name: Name) Incompatibility!Value {
                require(name, null);
                return self.frame.word(name);
            }
            fn identity(self: Self, comptime name: Name) Incompatibility!void {
                require(name, null);
                return self.frame.identity(name);
            }
            fn completed(self: Self) Incompatibility!void {
                require(.status, null);
                return self.frame.completed();
            }
            fn completedOrCut(self: Self) Incompatibility!bool {
                require(.status, null);
                return self.frame.completedOrCut();
            }
            fn encrypted(self: Self, required: bool) Incompatibility!void {
                require(.encrypted_content, null);
                return self.frame.encrypted(required);
            }
            fn blocks(self: Self, comptime name: Name, comptime reading: Reading) Incompatibility!void {
                require(name, reading);
                return self.frame.blocks(name, reading);
            }
        };
    }

    fn reset(self: *Judge, version: Version, operation: ?codec_abi.Operation) void {
        self.version = version;
        self.source = if (operation) |op| switch (op) {
            .assistant_response => .assistant_response,
            .compaction => .compaction,
        } else .terminal;
        self.base = 0;
        self.id = null;
        self.call = @splat(.{ .start = 0, .length = 0 });
        self.depth = 0;
        self.ignored = 0;
        self.result = .{};
        self.item_kind = null;
        self.cut = false;
    }

    pub fn key(self: *Judge, reader: *const json.Reader, _: u8) void {
        if (self.ignored != 0) return;
        const frame = &self.frames[self.depth - 1];
        frame.key = null;
        const name = std.meta.stringToEnum(Name, reader.text() orelse "") orelse return;
        if (self.source == .terminal and name == .annotations) return;
        if (@backingInt(name) < frame.fields.len) frame.key = name;
    }

    pub fn begin(self: *Judge, _: *const json.Reader, kind: json.Kind, _: u8) void {
        if (kind != .object and kind != .array) return;
        if (self.ignored != 0) {
            self.ignored += 1;
            return;
        }
        const object = kind == .object;
        const child = self.childKind(object);
        if (child == .ignored and self.depth != 0) {
            self.ignored = 1;
            return;
        }
        self.frames[self.depth] = .{
            .kind = child,
            .object = object,
            .key = null,
            .present = .empty,
            .fields = self.values[starts[self.depth]..starts[self.depth + 1]],
            .aggregate = .{ .shape = .array },
        };
        self.depth += 1;
    }

    pub fn end(self: *Judge, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (depth == 1 and kind == .string) {
            var range = reader.string();
            range.start += self.base;
            if (self.frames[0].key) |name| switch (name) {
                .id => self.id = range,
                .name => self.call[0] = range,
                .call_id => self.call[1] = range,
                .arguments => self.call[2] = range,
                else => {},
            };
        }
        switch (kind) {
            .object, .array => {
                if (self.ignored != 0) {
                    self.ignored -= 1;
                    if (self.ignored == 0) self.accept(.{ .shape = shapeOf(reader, kind) });
                    return;
                }
                self.depth -= 1;
                self.accept(self.finishFrame(&self.frames[self.depth]));
            },
            else => {
                if (self.ignored != 0) return;
                var value: Value = .{ .shape = shapeOf(reader, kind) };
                if (kind == .string) {
                    value.length = reader.decoded;
                    value.word = Word.of(reader);
                    if (self.depth != 0 and self.frames[self.depth - 1].key == .effort) {
                        const word = reader.text() orelse "";
                        if (!self.version.codec().clientClock() or !std.mem.eql(u8, word, "disabled"))
                            value.effort = replayed(effortAtTop(std.meta.stringToEnum(codec_abi.Effort, word))) orelse .other;
                    }
                }
                self.accept(value);
            },
        }
    }

    fn verdict(self: *const Judge) Incompatibility!bool {
        if (self.result.shape != .object) return error.UnexpectedJsonDelimiter;
        if (self.result.failure) |err| return err;
        std.debug.assert(!self.result.ambiguous.all);
        return self.replaysReasoningText();
    }

    fn replaysReasoningText(self: *const Judge) bool {
        if (self.item_kind != .reasoning) return false;
        const content = self.frames[0].get(.content) catch unreachable;
        return content.shape == .array and content.length != 0;
    }

    fn answerPhase(self: *const Judge) codec_abi.Phase {
        if (self.item_kind != .message) return .unphased;
        const phase = self.frames[0].get(.phase) catch unreachable;
        if (phase.is(.commentary) or phase.is(.partial_answer)) return .commentary;
        if (phase.is(.final_answer)) return .final_answer;
        return .unphased;
    }

    fn accept(self: *Judge, value: Value) void {
        if (self.depth == 0) {
            self.result = value;
            return;
        }
        const frame = &self.frames[self.depth - 1];
        if (frame.object) {
            if (frame.key) |name| {
                const index = @backingInt(name);
                const duplicate = frame.present.isSet(index);
                frame.present.set(index);
                frame.fields[index] = value;
                frame.fields[index].duplicate = duplicate;
            }
            frame.key = null;
        } else {
            frame.aggregate.length += 1;
            inline for (readings) |reading| {
                const slot = @tagName(reading);
                const failure_slot = slot ++ "_failure";
                const prior = &@field(frame.aggregate, failure_slot);
                if (prior.* == null) prior.* = if (value.shape != .object) error.UnexpectedJsonDelimiter else value.failureAs(reading);
                if (value.ambiguousAs(reading)) @field(frame.aggregate.ambiguous, slot) = true;
            }
        }
    }

    fn childKind(self: *const Judge, object: bool) Kind {
        if (self.depth == 0) return if (object) .item else .ignored;
        const parent = &self.frames[self.depth - 1];
        if (!parent.object) return switch (parent.kind) {
            .blocks => if (object) .block else .ignored,
            .annotations => if (object) .annotation else .ignored,
            else => .ignored,
        };
        const name = parent.key orelse return .ignored;
        if (parent.kind == .item) {
            if (object and name == .reasoning) return .reasoning;
            if (object and name == .caller) return .caller;
            if (object and name == .internal_chat_message_metadata_passthrough) return .metadata;
            if (!object and (name == .content or name == .summary)) return .blocks;
        }
        if (parent.kind == .reasoning and object and name == .experimental) return .experimental;
        if (parent.kind == .block and !object and name == .annotations) return .annotations;
        return .ignored;
    }

    fn finishFrame(self: *Judge, frame: *const Frame) Value {
        if (!frame.object) return frame.aggregate;
        var result: Value = .{ .shape = .object, .ambiguous = ambiguity(frame) };
        self.judge(frame, &result) catch |err| {
            result.failure = err;
        };
        return result;
    }

    fn ambiguity(frame: *const Frame) Readings {
        const declared = frame.lookup(.type);
        return switch (frame.kind) {
            .item => .{ .all = item_fields.duplicateIn(frame) or if (declared.itemKind()) |kind| switch (kind) {
                inline else => |known| (comptime kindFields(known)).duplicateIn(frame),
            } else false },
            .block => .{
                .all = type_fields.duplicateIn(frame),
                .output = if (declared.is(.refusal))
                    refusal_fields.duplicateIn(frame)
                else
                    declared.is(.output_text) and output_text_fields.duplicateIn(frame),
                .reasoning = declared.is(.reasoning_text) and text_fields.duplicateIn(frame),
                .summary = declared.is(.summary_text) and text_fields.duplicateIn(frame),
            },
            .annotation, .caller => .{ .all = type_fields.duplicateIn(frame) },
            .metadata => .{ .all = metadata_fields.duplicateIn(frame) },
            .reasoning => .{ .all = reasoning_fields.duplicateIn(frame) },
            .experimental => .{ .all = experimental_fields.duplicateIn(frame) },
            else => .{},
        };
    }

    fn identity(self: *const Judge) Incompatibility!codec_abi.OutputKind {
        const item = Rules(item_fields){ .frame = &self.frames[0] };
        const kind = (try item.word(.type)).itemKind() orelse return error.UnsupportedItemType;
        const id = try item.get(.id);
        if (kind != .configuration_update or (id.shape != .absent and id.shape != .null_value)) try item.identity(.id);
        return kind;
    }

    fn judge(self: *Judge, frame: *const Frame, result: *Value) Incompatibility!void {
        switch (frame.kind) {
            .item => {
                const item = Rules(item_fields){ .frame = frame };
                const kind = try self.identity();
                const metadata = try item.get(.internal_chat_message_metadata_passthrough);
                if (metadata.shape != .absent) {
                    if (metadata.shape != .object) return error.UnexpectedJsonDelimiter;
                    if (metadata.failure) |err| return err;
                }
                self.item_kind = kind;
                switch (kind) {
                    .reasoning => {
                        const rules = Rules(kindFields(.reasoning)){ .frame = frame };
                        try rules.completed();
                        if ((try rules.get(.text)).shape != .absent) return error.UnsupportedReasoningText;
                        try rules.encrypted(false);
                        try rules.blocks(.summary, .summary);
                        try rules.blocks(.content, .reasoning);
                    },
                    .compaction => {
                        const rules = Rules(kindFields(.compaction)){ .frame = frame };
                        if (self.source != .compaction) return error.UnsupportedProviderOutput;
                        try rules.completed();
                        try rules.encrypted(true);
                    },
                    .web_search_call => {
                        const rules = Rules(kindFields(.web_search_call)){ .frame = frame };
                        if (self.source == .compaction) return error.UnsupportedProviderOutput;
                        const status = try rules.get(.status);
                        if (status.shape != .absent and !(try rules.word(.status)).is(.completed) and !status.is(.failed)) return error.UnsupportedItemStatus;
                        try rules.encrypted(false);
                    },
                    .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => try item.completed(),
                    .configuration_update => {
                        try item.completed();
                        const reasoning = try (Rules(kindFields(.configuration_update)){ .frame = frame }).get(.reasoning);
                        if (reasoning.failure) |err| return err;
                        result.effort = reasoning.effort;
                    },
                    .function_call => {
                        const rules = Rules(kindFields(.function_call)){ .frame = frame };
                        if (self.source == .compaction) return error.UnsupportedProviderOutput;
                        self.cut = try rules.completedOrCut();
                        const caller = try rules.get(.caller);
                        switch (caller.shape) {
                            .absent, .null_value => {},
                            .object => if (caller.failure) |err| return err,
                            else => return error.UnexpectedJsonDelimiter,
                        }
                        switch ((try rules.get(.async)).shape) {
                            .absent, .null_value, .false_value => {},
                            .true_value => return error.UnsupportedAsyncCall,
                            else => return error.InvalidJsonLiteral,
                        }
                        const local = self.version.codec().clientClock() and (try rules.get(.name)).is(.curr_time);
                        if (local and !(try rules.get(.namespace)).is(.clock)) return error.UnsupportedCallControl;
                        inline for (.{ .namespace, .encrypted_function_args }) |name| {
                            const value = try rules.get(name);
                            switch (value.shape) {
                                .absent, .null_value => {},
                                .string => if (value.length != 0 and !(name == .namespace and (local or self.version.declaresTools()))) return error.UnsupportedCallControl,
                                else => return error.ExpectedJsonString,
                            }
                        }
                        inline for (.{ .name, .call_id }) |name| try rules.identity(name);
                        _ = try rules.string(.arguments);
                    },
                    .message => {
                        const rules = Rules(kindFields(.message)){ .frame = frame };
                        self.cut = try rules.completedOrCut();
                        if (self.source != .terminal or (try rules.get(.role)).shape != .absent) {
                            if (!(try rules.word(.role)).is(.assistant)) return error.UnsupportedMessageRole;
                        }
                        const phase = try rules.get(.phase);
                        if (phase.shape != .absent and phase.shape != .null_value) {
                            _ = try rules.word(.phase);
                            if (!phase.is(.commentary) and !phase.is(.partial_answer) and !phase.is(.final_answer)) return error.UnsupportedMessagePhase;
                        }
                        const content = try rules.get(.content);
                        if (content.shape == .absent) return error.MissingProviderField;
                        try rules.blocks(.content, .output);
                        if (content.length == 0) return error.MalformedProviderOutput;
                    },
                }
            },
            .block => {
                const kind = try (Rules(type_fields){ .frame = frame }).word(.type);
                outputBlock(frame, kind) catch |err| {
                    result.output_failure = err;
                };
                textBlock(frame, kind, .reasoning_text) catch |err| {
                    result.reasoning_failure = err;
                };
                textBlock(frame, kind, .summary_text) catch |err| {
                    result.summary_failure = err;
                };
            },
            .annotation => {
                if (!(try (Rules(type_fields){ .frame = frame }).word(.type)).is(.url_citation)) result.output_failure = error.UnsupportedAnnotation;
            },
            .caller => {
                const rules = Rules(type_fields){ .frame = frame };
                if ((try rules.get(.type)).shape == .absent) return error.UnsupportedCaller;
                if (!(try rules.word(.type)).is(.direct)) return error.UnsupportedCaller;
            },
            .reasoning => {
                const rules = Rules(reasoning_fields){ .frame = frame };
                const effort = try rules.get(.effort);
                const experimental = try rules.get(.experimental);
                if (experimental.failure) |err| return err;
                result.effort = experimental.effort orelse effort.effort;
            },
            .experimental => {
                const rules = Rules(experimental_fields){ .frame = frame };
                if ((try rules.get(.persistent)).shape == .object) result.effort = .persistent;
            },
            .metadata => {
                const rules = Rules(metadata_fields){ .frame = frame };
                inline for (metadata_fields.plain) |name| {
                    if ((try rules.get(name)).shape != .absent) return error.UnsupportedMetadataAuthority;
                }
            },
            else => {},
        }
    }

    fn outputBlock(frame: *const Frame, kind: Value) Incompatibility!void {
        if (kind.is(.refusal)) {
            _ = try (Rules(refusal_fields){ .frame = frame }).string(.refusal);
            return;
        }
        if (!kind.is(.output_text)) return error.UnsupportedContentBlock;
        const rules = Rules(output_text_fields){ .frame = frame };
        try rules.blocks(.annotations, .output);
        _ = try rules.string(.text);
    }

    fn textBlock(frame: *const Frame, kind: Value, comptime expected: Word) Incompatibility!void {
        if (!kind.is(expected)) return error.UnsupportedReasoningBlock;
        _ = try (Rules(text_fields){ .frame = frame }).string(.text);
    }
};

const EventType = enum { added, done, completed, error_event, failed, incomplete, unsupported, other };

const Key = enum { type, output_index, item, response, code, @"error", message, detail, resets_at, status, id, model, output, usage, incomplete_details, reason, input_tokens, output_tokens, input_tokens_details, cached_tokens, cache_write_tokens, element, other };

const EventKey = enum { type, output_index, item, response, code, @"error", message, detail, resets_at };
const ReportKey = enum { code, type, message, detail, resets_at };
const ResponseKey = enum { status, id, model, output, usage, @"error", incomplete_details };
const UsageKey = enum { input_tokens, output_tokens, input_tokens_details };
const DetailKey = enum { cached_tokens, cache_write_tokens };

fn subset(comptime T: type, key: Key) ?T {
    const table = comptime table: {
        @setEvalBranchQuota(20_000);
        var by_key: std.enums.EnumArray(Key, ?T) = undefined;
        for (std.meta.tags(Key)) |tag| by_key.set(tag, std.meta.stringToEnum(T, @tagName(tag)));
        break :table by_key;
    };
    return table.get(key);
}

const Named = struct {
    count: u2 = 0,
    shape: Shape = .absent,
    word: ?Word = null,
    decoded: u64 = 0,
    range: Range = .{ .start = 0, .length = 0 },
    digits: json.Digits = .plain,
    integer: ?u64 = null,

    fn begin(self: *Named, reader: *const json.Reader) void {
        self.count +|= 1;
        self.shape = .absent;
        self.word = null;
        self.range = .{ .start = reader.offset, .length = 0 };
    }

    fn end(self: *Named, reader: *const json.Reader, kind: json.Kind) void {
        self.shape = shapeOf(reader, kind);
        switch (kind) {
            .string => {
                self.range = reader.string();
                self.decoded = reader.decoded;
                self.word = Word.of(reader);
            },
            .number => {
                self.digits = reader.digits;
                self.integer = reader.integer;
                self.range.length = reader.offset - self.range.start;
            },
            else => self.range.length = valueEnd(reader, kind) - self.range.start,
        }
    }

    fn get(self: *const Named) Failure!?*const Named {
        return switch (self.count) {
            0 => null,
            1 => self,
            else => error.DuplicateJsonField,
        };
    }

    fn required(self: *const Named) Failure!*const Named {
        return try self.get() orelse error.MissingProviderField;
    }

    fn compared(self: *const Named) Failure!?Word {
        if (self.shape != .string) return error.ExpectedJsonString;
        if (self.decoded > max_word_bytes) return error.ProviderValueTooLong;
        return self.word;
    }

    fn tokens(self: ?*const Named) ?u64 {
        const member = self orelse return null;
        if (member.shape != .number) return null;
        return json.plainCount(member.digits, member.integer);
    }
};

pub const Stream = struct {
    version: Version,
    operation: codec_abi.Operation,
    completed: bool,
    done_marker: bool,
    cut_item: bool,
};

pub fn begin(version: Version, operation: codec_abi.Operation) Stream {
    return .{
        .operation = operation,
        .version = version,
        .completed = false,
        .done_marker = false,
        .cut_item = false,
    };
}

pub fn finish(stream: *const Stream) ?Reason {
    return if (stream.completed) null else .provider_connection_closed;
}

pub const InterpretScratch = struct {
    reader: json.Reader,
    type: ?EventType,
    path: [6]Key,
    in_item: bool,
    outer: std.enums.EnumArray(EventKey, Named),
    nested: std.enums.EnumArray(ReportKey, Named),
    response: std.enums.EnumArray(ResponseKey, Named),
    response_error: std.enums.EnumArray(ReportKey, Named),
    details_reason: Named,
    usage: std.enums.EnumArray(UsageKey, Named),
    details: std.enums.EnumArray(DetailKey, Named),
    judge: Judge,

    fn init(self: *InterpretScratch, version: Version, operation: codec_abi.Operation) void {
        self.type = null;
        self.path = @splat(.other);
        self.in_item = false;
        inline for (.{ &self.outer.values, &self.nested.values, &self.response.values, &self.response_error.values, &self.usage.values, &self.details.values }) |values| {
            for (values) |*member| member.count = 0;
        }
        self.details_reason.count = 0;
        self.judge.reset(version, operation);
    }

    pub fn key(self: *InterpretScratch, reader: *const json.Reader, depth: u8) void {
        if (depth < self.path.len) self.path[depth] = std.meta.stringToEnum(Key, reader.text() orelse "") orelse .other;
        if (depth >= 2 and self.in_item) self.judge.key(reader, depth - 1);
    }

    pub fn begin(self: *InterpretScratch, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (depth == 0) return;
        if (depth < self.path.len and reader.inArray(depth)) self.path[depth] = .element;
        const path = self.path;
        if (path[1] == .item and depth >= 2) {
            if (!self.in_item) return;
            self.judge.begin(reader, kind, depth - 1);
            return;
        }
        switch (depth) {
            1 => {
                const outer = subset(EventKey, path[1]) orelse return;
                const member = self.outer.getPtr(outer);
                member.begin(reader);
                if (outer == .item and member.count == 1) {
                    self.in_item = true;
                    self.judge.begin(reader, kind, 0);
                }
            },
            2 => if (path[1] == .@"error") {
                if (subset(ReportKey, path[2])) |name| self.nested.getPtr(name).begin(reader);
            } else if (path[1] == .response and self.outer.get(.response).count == 1) {
                if (subset(ResponseKey, path[2])) |name| self.response.getPtr(name).begin(reader);
            },
            3 => if (path[1] == .response and self.outer.get(.response).count == 1) switch (path[2]) {
                .@"error" => if (subset(ReportKey, path[3])) |name| self.response_error.getPtr(name).begin(reader),
                .incomplete_details => if (path[3] == .reason) self.details_reason.begin(reader),
                .usage => if (subset(UsageKey, path[3])) |name| self.usage.getPtr(name).begin(reader),
                else => {},
            },
            4 => if (path[1] == .response and path[2] == .usage and path[3] == .input_tokens_details) {
                if (subset(DetailKey, path[4])) |name| self.details.getPtr(name).begin(reader);
            },
            else => {},
        }
    }

    pub fn end(self: *InterpretScratch, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (depth == 0) return;
        const path = self.path;
        if (path[1] == .item and depth >= 2) {
            if (!self.in_item) return;
            self.judge.end(reader, kind, depth - 1);
            return;
        }
        switch (depth) {
            1 => {
                const outer = subset(EventKey, path[1]) orelse return;
                const member = self.outer.getPtr(outer);
                member.end(reader, kind);
                if (member.count != 1) return;
                switch (outer) {
                    .type => if (kind == .string) {
                        self.type = eventType(reader);
                    },
                    .item => {
                        self.judge.end(reader, kind, 0);
                        self.in_item = false;
                    },
                    else => {},
                }
            },
            2 => if (path[1] == .@"error") {
                if (subset(ReportKey, path[2])) |name| self.nested.getPtr(name).end(reader, kind);
            } else if (path[1] == .response and self.outer.get(.response).count == 1) {
                if (subset(ResponseKey, path[2])) |name| self.response.getPtr(name).end(reader, kind);
            },
            3 => if (path[1] == .response and self.outer.get(.response).count == 1) switch (path[2]) {
                .@"error" => if (subset(ReportKey, path[3])) |name| self.response_error.getPtr(name).end(reader, kind),
                .incomplete_details => if (path[3] == .reason) self.details_reason.end(reader, kind),
                .usage => if (subset(UsageKey, path[3])) |name| self.usage.getPtr(name).end(reader, kind),
                else => {},
            },
            4 => if (path[1] == .response and path[2] == .usage and path[3] == .input_tokens_details) {
                if (subset(DetailKey, path[4])) |name| self.details.getPtr(name).end(reader, kind);
            },
            else => {},
        }
    }

    fn eventType(reader: *const json.Reader) EventType {
        if (Word.of(reader)) |word| switch (word) {
            .@"response.output_item.added" => return .added,
            .@"response.output_item.done" => return .done,
            .@"response.completed" => return .completed,
            .@"error" => return .error_event,
            .@"response.failed" => return .failed,
            .@"response.incomplete" => return .incomplete,
            else => {},
        };
        return if (std.mem.startsWith(u8, reader.decodedPrefix(), "response.output_item.")) .unsupported else .other;
    }
};

pub fn normalize(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized) void {
    _ = stream;
    _ = scratch;
    out.* = .{ .whole = true };
    out.copy(.{ .start = 0, .length = data.len });
}

pub fn interpretEvent(stream: *Stream, scratch: *InterpretScratch, data: []const u8) codec_abi.Event {
    var at: codec_abi.At = .{ .stage = .stream, .output_index = null };
    const what = verdict(stream, scratch, data, &at) catch |err| return .{ .at = at, .what = event_scan.failure(reasonOf(err)) };
    return .{ .at = at, .what = what };
}

const Verdict = @FieldType(codec_abi.Event, "what");

fn verdict(stream: *Stream, scratch: *InterpretScratch, data: []const u8, at: *codec_abi.At) Failure!Verdict {
    scratch.init(stream.version, stream.operation);
    if (std.mem.eql(u8, data, "[DONE]")) {
        if (!stream.completed or stream.done_marker) return error.ContradictoryProviderOutput;
        stream.done_marker = true;
        return .done_marker;
    }
    if (stream.done_marker) return error.LateProviderOutput;
    at.* = .{ .stage = .event, .output_index = null };
    if (stream.completed) return error.LateProviderOutput;
    try scratch.reader.read(data, scratch);
    _ = try (try scratch.outer.getPtrConst(.type).required()).compared();
    switch (scratch.type.?) {
        .added => return addedItem(scratch, at),
        .done => return doneItem(stream, scratch, at),
        .completed => return completedResponse(stream, scratch, at, .whole),
        .error_event => {
            if (try scratch.outer.getPtrConst(.code).get() == null) {
                if (try scratch.outer.getPtrConst(.@"error").get()) |nested| return streamError(scratch, data, nested, &scratch.nested, .typed);
            }
            return streamError(scratch, data, null, null, .untyped);
        },
        .failed => {
            const response = try scratch.outer.getPtrConst(.response).required();
            if (response.shape != .object) return error.UnexpectedJsonDelimiter;
            if (try (try scratch.response.getPtrConst(.status).required()).compared() != .failed) return error.IncompleteProviderOutput;
            const reported = try scratch.response.getPtrConst(.@"error").get() orelse return error.TemporaryProviderFailure;
            return streamError(scratch, data, reported, &scratch.response_error, .typed);
        },
        .incomplete => return switch (incompleteReason(scratch) orelse .incomplete) {
            .context_length_exceeded => error.ContextOverflow,
            .reasoning_deadline_exceeded => error.ReasoningDeadlineExceeded,
            .max_output_tokens => completedResponse(stream, scratch, at, .length_limit),
            else => error.IncompleteProviderOutput,
        },
        .unsupported => return error.UnsupportedEventType,
        .other => return .other,
    }
}

fn outputIndex(scratch: *const InterpretScratch) Failure!u64 {
    const member = try scratch.outer.getPtrConst(.output_index).required();
    if (member.shape != .number) return error.InvalidProviderIndex;
    return switch (member.digits) {
        .plain => member.integer.?,
        .negative => error.InvalidProviderIndex,
        .overflow => error.Overflow,
        .fractional => error.TrailingJson,
    };
}

fn addedItem(scratch: *const InterpretScratch, at: *codec_abi.At) Failure!Verdict {
    const output_index = try outputIndex(scratch);
    at.* = .{ .stage = .event, .output_index = output_index };
    const item = try scratch.outer.getPtrConst(.item).required();
    if (item.shape != .object) return error.UnexpectedJsonDelimiter;
    return .{ .added = .{ .kind = try scratch.judge.identity(), .id = scratch.judge.id } };
}

fn doneItem(stream: *Stream, scratch: *const InterpretScratch, at: *codec_abi.At) Failure!Verdict {
    const output_index = try outputIndex(scratch);
    at.* = .{ .stage = .item, .output_index = output_index };
    const item = try scratch.outer.getPtrConst(.item).required();
    const decoded = try decodedItem(&scratch.judge, item.range);
    stream.cut_item = stream.cut_item or decoded.cut;
    return .{ .item = decoded };
}

fn decodedItem(judge: *const Judge, whole: Range) Failure!codec_abi.OutputItem {
    const omit_reasoning_text = try judge.verdict();
    const kind = judge.item_kind.?;
    const phase = judge.frames[0].lookup(.phase);
    const answer_phase = judge.answerPhase();
    const replay_phase: codec_abi.Phase = if (phase.is(.partial_answer)) .unphased else answer_phase;
    return .{
        .kind = kind,
        .phase = replay_phase,
        .answer_phase = answer_phase,
        .cut = judge.cut,
        .returned_effort = judge.result.effort,
        .omit_reasoning_text = omit_reasoning_text,
        .whole = whole,
        .id = judge.id,
        .call = judge.call,
        .members = .{ .offset = whole.start, .omit_bag = kind == .reasoning and judge.frames[0].lookup(.encrypted_content).length == 0, .scope = .item, .kind = kind, .phase = replay_phase, .array = .none, .text = .{ .start = 0, .length = 0 } },
    };
}

fn completedResponse(stream: *Stream, scratch: *const InterpretScratch, at: *codec_abi.At, ending: codec_abi.Ending) Failure!Verdict {
    at.* = .{ .stage = .response, .output_index = null };
    if (ending == .whole and stream.cut_item) return error.ContradictoryProviderOutput;
    stream.completed = true;
    var completed: codec_abi.Completed = .{
        .ending = ending,
        .check = null,
        .response_id = .{ .start = 0, .length = 0 },
        .served_model = null,
        .output = .{ .offset = 0, .scope = .output, .kind = .message, .phase = .unphased, .array = .none, .text = .{ .start = 0, .length = 0 } },
        .usage = .absent,
    };
    responseCheck(scratch, &completed) catch |err| {
        completed.check = reasonOf(err);
        return .{ .completed = completed };
    };
    completed.usage = usage(scratch) catch |err| .{ .failed = reasonOf(err) };
    return .{ .completed = completed };
}

fn responseCheck(scratch: *const InterpretScratch, completed: *codec_abi.Completed) Failure!void {
    const response = try scratch.outer.getPtrConst(.response).required();
    if (response.shape != .object) return error.UnexpectedJsonDelimiter;
    const members = &scratch.response;
    const expected: Word = switch (completed.ending) {
        .whole => .completed,
        .length_limit => .incomplete,
    };
    if (try (try members.getPtrConst(.status).required()).compared() != expected) return error.UnsupportedResponseStatus;
    const id = try members.getPtrConst(.id).required();
    _ = try id.compared();
    if (id.decoded == 0) return error.EmptyProviderIdentity;
    completed.response_id = id.range;
    if (try members.getPtrConst(.model).get()) |model| if (model.shape != .null_value) {
        _ = try model.compared();
        if (model.decoded == 0) return error.EmptyProviderIdentity;
        completed.served_model = model.range;
    };
    const output = try members.getPtrConst(.output).required();
    if (output.shape != .array) return error.UnexpectedJsonDelimiter;
    completed.output.offset = output.range.start;
}

fn usage(scratch: *const InterpretScratch) Failure!@FieldType(codec_abi.Completed, "usage") {
    const report = try scratch.response.getPtrConst(.usage).get() orelse return .absent;
    if (report.shape == .null_value) return .absent;
    if (report.shape != .object) return error.UnexpectedJsonDelimiter;
    return .{ .report = .{ .whole = report.range, .counts = usageCounts(scratch) } };
}

fn usageCounts(scratch: *const InterpretScratch) ?codec_abi.Usage {
    const members = &scratch.usage;
    const input = Named.tokens(members.getPtrConst(.input_tokens).get() catch return null) orelse return null;
    const output = Named.tokens(members.getPtrConst(.output_tokens).get() catch return null) orelse return null;
    var counts: std.enums.EnumArray(DetailKey, u64) = .initFill(0);
    if (members.getPtrConst(.input_tokens_details).get() catch return null) |details| if (details.shape != .null_value) {
        if (details.shape != .object) return null;
        for (std.enums.values(DetailKey)) |name| {
            if (scratch.details.getPtrConst(name).get() catch return null) |count| counts.set(name, Named.tokens(count) orelse return null);
        }
    };
    const cached = counts.get(.cached_tokens);
    const written = counts.get(.cache_write_tokens);
    if (cached > input or written > input - cached) return null;
    return .{ .uncached = input - cached - written, .cache_read = cached, .cache_write = written, .output = output };
}

fn streamError(scratch: *const InterpretScratch, data: []const u8, reported: ?*const Named, nested: ?*const std.enums.EnumArray(ReportKey, Named), typed: enum { typed, untyped }) Failure!Verdict {
    if (reported) |value| {
        if (value.shape == .null_value) return error.TemporaryProviderFailure;
        if (value.shape != .object) return error.UnexpectedJsonDelimiter;
    }
    const fields: Report = if (nested) |members| .{
        .code = members.getPtrConst(.code),
        .type = members.getPtrConst(.type),
        .message = members.getPtrConst(.message),
        .detail = members.getPtrConst(.detail),
    } else .{
        .code = scratch.outer.getPtrConst(.code),
        .type = null,
        .message = scratch.outer.getPtrConst(.message),
        .detail = scratch.outer.getPtrConst(.detail),
    };
    var body = empty_error;
    var code: ?*const Named = null;
    if (try fields.code.get()) |value| if (value.shape != .null_value) {
        _ = try value.compared();
        if (value.decoded != 0) code = value;
    };
    if (code) |value| {
        body.report.code = reportRange(value);
    } else if (typed == .typed) {
        if (fields.type.?.get() catch null) |kind| if (kind.shape == .string) {
            body.report.code = reportRange(kind);
        };
    }
    if ((fields.message.get() catch null) orelse (fields.detail.get() catch null)) |message| {
        if (message.shape == .string) body.report.message = reportRange(message);
    }
    var code_text: json.Text = .{ .length = 0 };
    var kind_text: json.Text = .{ .length = 0 };
    const code_authority: Authority = if (try fields.code.get()) |value| textAuthority(data, value, &code_text) else .absent;
    const kind_authority: Authority = if (fields.type) |kind| if (kind.get() catch null) |value| textAuthority(data, value, &kind_text) else .absent else .absent;
    if (refusalWord(code_authority, kind_authority)) |word| {
        classifyWord(&body, word);
        const reset = if (nested) |members| members.getPtrConst(.resets_at) else scratch.outer.getPtrConst(.resets_at);
        if (!body.context_overflow and reset.count == 1 and reset.shape == .number) body.resets_at = reset.integer;
    }
    return streamFailure(body);
}

fn textAuthority(data: []const u8, member: *const Named, text: *json.Text) Authority {
    if (member.shape != .string) return .absent;
    if (member.decoded > json.max_text_bytes) return .unreadable;
    json.decode(slice(data, member.range), text);
    return .{ .text = text.slice() orelse return .unreadable };
}

const Report = struct { code: *const Named, type: ?*const Named, message: *const Named, detail: *const Named };

fn reportRange(member: *const Named) codec_abi.ReportRange {
    return .{ .escape = .json_string_v1, .start = member.range.start, .length = member.range.length };
}

fn incompleteReason(scratch: *const InterpretScratch) ?Word {
    const response = (scratch.outer.getPtrConst(.response).required() catch return null);
    if (response.shape != .object) return null;
    const status = scratch.response.getPtrConst(.status).required() catch return null;
    if ((status.compared() catch return null) != .incomplete) return null;
    if (scratch.response.getPtrConst(.@"error").get() catch return null) |reported| if (reported.shape != .null_value) {
        if (reported.shape != .object) return null;
        if (scratch.response_error.getPtrConst(.code).get() catch return null) |code| {
            if ((code.compared() catch return null) == .context_length_exceeded) return .context_length_exceeded;
        }
    };
    const details = (scratch.response.getPtrConst(.incomplete_details).get() catch return null) orelse return null;
    if (details.shape != .object) return null;
    const reason = scratch.details_reason.required() catch return null;
    return reason.compared() catch null;
}

pub fn nextMember(version: Version, data: []const u8, cursor: *codec_abi.Cursor) ?codec_abi.Member {
    while (true) switch (cursor.scope) {
        .item => {
            const member = nextKey(data, &cursor.offset) orelse return null;
            switch (itemMember(version, data, cursor, &member)) {
                .parts => |array| {
                    cursor.scope = .array;
                    cursor.array = array;
                },
                .neutral => cursor.offset = json.valueEnd(data, @intCast(member.value)),
                .bag => {
                    const range = bagMember(data, &member, cursor);
                    if (!cursor.omit_bag) return .{ .bag = range };
                },
            }
        },
        .array => {
            const start = nextElement(data, &cursor.offset) orelse {
                cursor.scope = .item;
                continue;
            };
            const part = partOf(data, start, cursor.kind, cursor.array).?;
            cursor.scope = .part;
            cursor.offset = start;
            cursor.text = part.member;
            return .{ .part = .{ .array = cursor.array, .kind = part.kind, .text = part.text } };
        },
        .part => {
            const member = nextKey(data, &cursor.offset) orelse {
                cursor.scope = .array;
                return .part_end;
            };
            if (member.start == cursor.text.start) {
                cursor.offset = cursor.text.start + cursor.text.length;
                continue;
            }
            const bag = bagMember(data, &member, cursor);
            if (json.decodedTag(enum { type }, slice(data, member.key)) == null) return .{ .bag = bag };
        },
        .output => {
            const start = nextElement(data, &cursor.offset) orelse return null;
            cursor.offset = json.valueEnd(data, @intCast(start));
            return terminalOf(version, data, .{ .start = start, .length = cursor.offset - start }) catch |err| .{ .terminal_failed = reasonOf(err) };
        },
    };
}

const ObjectMember = struct { key: Range, start: u64, value: u64 };

fn nextKey(data: []const u8, offset: *u64) ?ObjectMember {
    var at = json.skipSpace(data, @intCast(offset.*));
    if (data[at] != '}') at = json.skipSpace(data, at + 1);
    if (data[at] == '}') {
        offset.* = at + 1;
        return null;
    }
    const name = json.stringAt(data, at);
    const value = json.skipSpace(data, json.skipSpace(data, name.end) + 1);
    offset.* = value;
    return .{ .key = name.contents, .start = at, .value = value };
}

fn bagMember(data: []const u8, member: *const ObjectMember, cursor: *codec_abi.Cursor) Range {
    cursor.offset = json.valueEnd(data, @intCast(member.value));
    return .{ .start = member.start, .length = cursor.offset - member.start };
}

fn nextElement(data: []const u8, offset: *u64) ?u64 {
    var at = json.skipSpace(data, @intCast(offset.*));
    if (data[at] != ']') at = json.skipSpace(data, at + 1);
    if (data[at] == ']') {
        offset.* = at + 1;
        return null;
    }
    return at;
}

fn slice(data: []const u8, range: Range) []const u8 {
    return data[@intCast(range.start)..][0..@intCast(range.length)];
}

fn itemMember(version: Version, data: []const u8, cursor: *const codec_abi.Cursor, member: *const ObjectMember) union(enum) { neutral, bag, parts: codec_abi.PartArray } {
    const Name = enum { type, created_by, role, phase, content, summary, name, call_id, arguments, namespace };
    const name = json.decodedTag(Name, slice(data, member.key)) orelse return .bag;
    if (name == .type or name == .created_by) return .neutral;
    const array: codec_abi.PartArray = switch (cursor.kind) {
        .message => switch (name) {
            .role => return .neutral,
            .phase => return if (cursor.phase == .unphased) .bag else .neutral,
            .content => .content,
            else => return .bag,
        },
        .reasoning => switch (name) {
            .summary => .summary,
            .content => .content,
            else => return .bag,
        },
        .function_call => return switch (name) {
            .name, .call_id, .arguments => .neutral,
            .namespace => if (version.declaresTools()) .neutral else .bag,
            else => .bag,
        },
        .compaction, .web_search_call, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output, .configuration_update => return .bag,
    };
    const value: usize = @intCast(member.value);
    if (data[value] != '[' or data[json.skipSpace(data, value + 1)] == ']') return .bag;
    return .{ .parts = array };
}

pub fn hostedCall(data: []const u8, item: *const codec_abi.OutputItem) codec_abi.HostedCall {
    std.debug.assert(item.kind == .web_search_call);
    var call: codec_abi.HostedCall = .{};
    var action: ?u64 = null;
    var status = false;
    var offset = item.whole.start;
    while (nextKey(data, &offset)) |member| {
        const value = json.valueAt(data, @intCast(member.value));
        offset = value.end;
        switch (json.decodedTag(enum { status, action }, slice(data, member.key)) orelse continue) {
            .status => if (!status) {
                status = true;
                call.failed = if (value.string) |text| json.decodedTag(enum { failed }, slice(data, text)) != null else false;
            },
            .action => if (action == null) {
                action = member.value;
            },
        }
    }
    const start = action orelse return call;
    if (data[@intCast(start)] != '{') return call;
    const Strings = struct { type: ?Range = null, query: ?Range = null, url: ?Range = null, pattern: ?Range = null };
    var strings: Strings = .{};
    var queries: ?u64 = null;
    offset = start;
    while (nextKey(data, &offset)) |member| {
        const value = json.valueAt(data, @intCast(member.value));
        offset = value.end;
        if (data[@intCast(member.value)] == '[' and json.decodedTag(enum { queries }, slice(data, member.key)) != null) {
            if (queries == null) queries = member.value;
            continue;
        }
        const string = value.string orelse continue;
        const field = switch (json.decodedTag(std.meta.FieldEnum(Strings), slice(data, member.key)) orelse continue) {
            .type => &strings.type,
            .query => &strings.query,
            .url => &strings.url,
            .pattern => &strings.pattern,
        };
        if (field.* == null) field.* = string;
    }
    const kind = strings.type orelse return call;
    switch (json.decodedTag(enum { search, open_page, find_in_page }, slice(data, kind)) orelse return call) {
        .search => {
            call.action = .search;
            call.target = strings.query;
            call.queries = queries;
        },
        .open_page => {
            call.action = .open_page;
            call.target = strings.url;
        },
        .find_in_page => {
            call.action = .find_in_page;
            call.target = strings.url;
            call.pattern = strings.pattern;
        },
    }
    return call;
}

pub fn nextHostedTarget(data: []const u8, call: *const codec_abi.HostedCall, cursor: *codec_abi.HostedCursor) ?Range {
    while (true) switch (cursor.state) {
        .single => {
            cursor.state = if (call.queries) |at| queries: {
                cursor.at = at;
                break :queries .queries;
            } else .done;
            if (call.target) |target| return target;
        },
        .queries => {
            const at = nextElement(data, &cursor.at) orelse {
                cursor.state = .done;
                continue;
            };
            const value = json.valueAt(data, @intCast(at));
            cursor.at = value.end;
            const string = value.string orelse continue;
            const repeats = cursor.first and if (call.target) |target| std.mem.eql(u8, slice(data, target), slice(data, string)) else false;
            cursor.first = false;
            if (!repeats) return string;
        },
        .done => return null,
    };
}

fn partOf(data: []const u8, start: u64, kind: codec_abi.OutputKind, array: codec_abi.PartArray) ?struct { kind: codec_abi.PartKind, text: Range, member: Range } {
    if (data[@intCast(start)] != '{') return null;
    const Text = struct { contents: ?Range = null, member: Range = .{ .start = 0, .length = 0 } };
    var word: ?Word = null;
    var text: Text = .{};
    var refusal: Text = .{};
    var offset = start;
    while (nextKey(data, &offset)) |member| {
        const value = json.valueAt(data, @intCast(member.value));
        offset = value.end;
        const name = json.decodedTag(enum { type, text, refusal }, slice(data, member.key)) orelse continue;
        if (name == .type) {
            if (word != null) return null;
            word = json.decodedTag(Word, slice(data, value.string orelse return null)) orelse return null;
            continue;
        }
        const field = if (name == .text) &text else &refusal;
        field.contents = if (field.member.length == 0) value.string else null;
        field.member = .{ .start = member.start, .length = value.end - member.start };
    }
    const part = partKind(kind, array, word) orelse return null;
    const chosen = if (part == .refusal) refusal else text;
    return .{ .kind = part, .text = chosen.contents orelse return null, .member = chosen.member };
}

fn partKind(kind: codec_abi.OutputKind, array: codec_abi.PartArray, word: ?Word) ?codec_abi.PartKind {
    const known = word orelse return null;
    return switch (array) {
        .summary => if (known == .summary_text) .summary_text else null,
        .content => if (kind == .message) switch (known) {
            .output_text => .output_text,
            .refusal => .refusal,
            else => null,
        } else if (known == .reasoning_text) .reasoning_text else null,
        .none => unreachable,
    };
}

noinline fn terminalOf(version: Version, data: []const u8, whole: Range) Failure!codec_abi.Member {
    var judge: Judge = undefined;
    judge.reset(version, null);
    judge.base = whole.start;
    var reader: json.Reader = undefined;
    try reader.read(slice(data, whole), &judge);
    const kind = try judge.identity();
    return .{ .terminal = .{
        .kind = kind,
        .id = judge.id,
        .decoded = switch (kind) {
            .message, .function_call, .configuration_update => decodedItem(&judge, whole) catch error.ContradictoryProviderOutput,
            else => null,
        },
    } };
}

test "an encoder resumed from a carry separates its next input item only after an earlier one" {
    const header: ItemHeader = .{ .item = .tool_result, .handles = 0b11 };
    var pieces: Pieces = .{ .len = 0 };
    var first: Encoder = .{ .carry = initial(.one, null) };
    try first.encodeItem(&header, &pieces);
    try std.testing.expect(!std.mem.eql(u8, pieces.items[0].literal, ","));
    var next: Encoder = .{ .carry = first.carry };
    try next.encodeItem(&header, &pieces);
    try std.testing.expectEqualStrings(",", pieces.items[0].literal);
}

test "every item at its longest fits max_pieces and names only handles it has" {
    const Case = struct { item: codec_abi.Item, handles: []const u8 };
    const efforts = std.enums.values(codec_abi.Effort).len;
    const outputs = std.enums.values(codec_abi.OutputKind).len * std.enums.values(codec_abi.Phase).len * 2;
    const parts = 2 * std.enums.values(codec_abi.PartKind).len;
    var cases: [(efforts + 1) * 2 + efforts + std.enums.values(codec_abi.Author).len + outputs + parts + 14]Case = undefined;
    var count: usize = 0;
    for ([_]?codec_abi.Effort{null} ++ std.enums.values(codec_abi.Effort)) |effort| {
        cases[count] = .{ .item = .{ .settings = .{ .effort = effort, .session_affinity = @splat(0xff), .model_length = 0 } }, .handles = &.{0b1} };
        count += 1;
    }
    for ([_]?codec_abi.Effort{null} ++ std.enums.values(codec_abi.Effort)) |effort| {
        cases[count] = .{ .item = .{ .operation = effort }, .handles = &.{0} };
        count += 1;
        if (effort) |value| {
            cases[count] = .{ .item = .{ .effort_update = value }, .handles = &.{0} };
            count += 1;
        }
    }
    for (std.enums.values(codec_abi.Author)) |author| {
        cases[count] = .{ .item = .{ .message = author }, .handles = &.{ 0b01, 0b11 } };
        count += 1;
    }
    for (std.enums.values(codec_abi.OutputKind)) |kind| for (std.enums.values(codec_abi.Phase)) |phase| for ([_]bool{ false, true }) |omit| {
        cases[count] = .{ .item = .{ .output_open = .{ .kind = kind, .phase = phase, .omit_reasoning_text = omit } }, .handles = if (kind == .function_call) &.{0b111} else &.{0} };
        count += 1;
    };
    for ([_]codec_abi.PartArray{ .content, .summary }) |array| for (std.enums.values(codec_abi.PartKind)) |kind| {
        cases[count] = .{ .item = .{ .output_part = .{ .array = array, .kind = kind } }, .handles = if (kind == .opaque_block) &.{0b10} else &.{ 0b01, 0b11 } };
        count += 1;
    };
    for ([_]Case{
        .{ .item = .{ .message = .instruction }, .handles = &.{0b1} },
        .{ .item = .output_close, .handles = &.{ 0, 0b1 } },
        .{ .item = .tool_result, .handles = &.{0b11} },
        .{ .item = .history_start, .handles = &.{0} },
        .{ .item = .history_end, .handles = &.{0} },
        .{ .item = .compaction_trigger, .handles = &.{0} },
        .{ .item = .tools_start, .handles = &.{0} },
        .{ .item = .tool, .handles = &.{0b111} },
        .{ .item = .required_read, .handles = &.{0b111} },
        .{ .item = .declare_open, .handles = &.{0} },
        .{ .item = .declared_tool, .handles = &.{0b111} },
        .{ .item = .declare_close, .handles = &.{0} },
        .{ .item = .text_format, .handles = &.{ 0, 0b1 } },
        .{ .item = .request_end, .handles = &.{0} },
    }) |case| {
        cases[count] = case;
        count += 1;
    }
    try std.testing.expectEqual(cases.len, count);
    var longest: u8 = 0;
    for (cases[0..count]) |case| for (case.handles) |handles| {
        for (std.enums.values(ToolList)) |tools| for (std.enums.values(Input)) |input| for ([_]bool{ false, true }) |omit| for (std.enums.values(codec_abi.PartArray)) |array| for (std.enums.values(Version)) |version| {
            var encoder: Encoder = .{ .carry = .{ .input = .{ .state = input }, .version = version, .effort = .low }, .tools = tools, .omit_reasoning_text = omit, .array = array };
            const header: ItemHeader = .{ .item = case.item, .handles = handles };
            var pieces: Pieces = .{ .len = 0 };
            const declined = switch (case.item) {
                .settings => |settings| if (version.codec().clientClock()) settings.effort != .persistent else settings.effort == .persistent and !version.reasonsPersistently(),
                .operation => |value| if (version.codec().clientClock()) value != .persistent else value == .persistent and !version.reasonsPersistently(),
                .effort_update => |value| if (version.codec().clientClock()) value != .persistent else value == .persistent and !version.reasonsPersistently(),
                .tool => version.declaresTools(),
                .required_read => !version.codec().clientClock(),
                .request_end => version.codec().clientClock(),
                .declare_open, .declared_tool, .declare_close => !version.declaresTools(),
                .compaction_trigger => !version.compacts(),
                .tools_start => input == .owed,
                else => false,
            };
            if (declined) {
                try std.testing.expectError(error.Declined, encoder.encodeItem(&header, &pieces));
                continue;
            }
            try encoder.encodeItem(&header, &pieces);
            longest = @max(longest, pieces.len);
            for (pieces.slice()) |piece| switch (piece) {
                .literal => |bytes| try std.testing.expect(bytes.len != 0),
                .content => |content| try std.testing.expect(header.has(content.handle)),
                .object, .base64 => |handle| try std.testing.expect(header.has(handle)),
            };
        };
    };
    try std.testing.expectEqual(codec_abi.max_pieces, longest);
}

test "CM-43 provider effort encoding" {
    for (std.enums.values(Version)) |version| {
        for ([_]?codec_abi.Effort{null} ++ std.enums.values(codec_abi.Effort)) |effort| {
            var encoder: Encoder = .{ .carry = initial(version, effort) };
            const settings: codec_abi.Settings = .{ .effort = effort, .starting_effort = effort, .session_affinity = @splat(0), .model_length = 0 };
            const header: ItemHeader = .{ .item = .{ .settings = settings }, .handles = 0b1 };
            var encoded: Pieces = .{ .len = 0 };
            if ((effort == .persistent and !version.reasonsPersistently()) or (version.codec().clientClock() and effort != .persistent)) {
                try std.testing.expectError(error.Declined, encoder.encodeItem(&header, &encoded));
                continue;
            }
            try encoder.encodeItem(&header, &encoded);
            var found: ?[]const u8 = null;
            for (encoded.slice()) |piece| switch (piece) {
                .literal => |bytes| if (std.mem.indexOf(u8, bytes, "\"reasoning\"") != null) {
                    try std.testing.expect(found == null);
                    found = bytes;
                },
                else => {},
            };
            if (version.codec().clientClock()) {
                try std.testing.expectEqualStrings(",\"reasoning\":{\"effort\":\"disabled\"}", found orelse return error.MissingReasoning);
            } else if (effort != null and effort != .persistent) {
                var buffer: [64]u8 = undefined;
                const expected = try std.fmt.bufPrint(&buffer, ",\"reasoning\":{{\"effort\":\"{s}\"}}", .{@tagName(effort.?)});
                try std.testing.expectEqualStrings(expected, found orelse return error.MissingReasoning);
            } else try std.testing.expect(found == null);
        }
    }

    var pieces: Pieces = .{ .len = 0 };
    const settings: codec_abi.Settings = .{ .effort = .high, .starting_effort = .low, .session_affinity = @splat(0), .model_length = 0 };
    const header: ItemHeader = .{ .item = .{ .settings = settings }, .handles = 0b1 };
    var two: Encoder = .{ .carry = initial(.two, .low) };
    try two.encodeItem(&header, &pieces);
    try std.testing.expectEqualStrings(",\"reasoning\":{\"effort\":\"low\"}", pieces.items[pieces.len - 1].literal);
    var one: Encoder = .{ .carry = initial(.one, .low) };
    try one.encodeItem(&header, &pieces);
    try std.testing.expectEqualStrings(",\"reasoning\":{\"effort\":\"high\"}", pieces.items[pieces.len - 1].literal);

    for ([_]codec_abi.Effort{ .low, .high }) |carry| {
        var encoder: Encoder = .{ .carry = .{ .version = .two, .input = .{ .state = .first }, .effort = replayed(carry) } };
        try encoder.encodeItem(&.{ .item = .{ .effort_update = .low }, .handles = 0 }, &pieces);
        try std.testing.expectEqual(@as(u8, 1), pieces.len);
        try std.testing.expectEqualStrings("{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"low\"}}", pieces.items[0].literal);
        try std.testing.expectEqual(@as(?codec_abi.ReplayEffort, .low), encoder.carry.effort);
    }

    two.carry.input.state = .first;
    try two.encodeItem(&.{ .item = .{ .operation = .low }, .handles = 0 }, &pieces);
    try std.testing.expectEqual(@as(u8, 0), pieces.len);
    try two.encodeItem(&.{ .item = .{ .operation = .high }, .handles = 0 }, &pieces);
    try std.testing.expectEqual(@as(u8, 1), pieces.len);
    try std.testing.expectEqualStrings("{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"high\"}}", pieces.items[0].literal);
    try std.testing.expectEqual(@as(?codec_abi.ReplayEffort, .high), two.carry.effort);
    try two.encodeItem(&.{ .item = .{ .operation = .high }, .handles = 0 }, &pieces);
    try std.testing.expectEqual(@as(u8, 0), pieces.len);
    try one.encodeItem(&.{ .item = .{ .operation = .high }, .handles = 0 }, &pieces);
    try std.testing.expectEqual(@as(u8, 0), pieces.len);
}

test "persistent reasoning is one configuration item where an Operation starts it, and leaving it names the next effort" {
    const Effort = codec_abi.Effort;
    const on = "{\"type\":\"configuration_update\",\"reasoning\":{\"experimental\":{\"persistent\":{\"deadline\":\"24h\"}}},\"tools\":{\"add\":[{\"definition\":{\"type\":\"clock\"}}]}}";
    const off_high = "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"high\"},\"tools\":{\"remove\":[{\"type\":\"clock\"}]}}";
    const low = "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"low\"}}";
    const head = "{\"model\":\"m" ++ envelope;
    const input = ",\"input\":[";
    const tail = "],\"tools\":[],\"text\":{\"verbosity\":\"low\"}}";
    const top_low = ",\"reasoning\":{\"effort\":\"low\"}";
    const top_high = ",\"reasoning\":{\"effort\":\"high\"}";
    const Case = struct { versions: []const Version, starting: ?Effort, earlier: []const ?Effort, current: Effort, request: ?[]const u8 };
    const top_set: []const Version = &.{.one};
    const cases = [_]Case{
        .{ .versions = &.{ .one, .two }, .starting = .persistent, .earlier = &.{}, .current = .persistent, .request = head ++ input ++ on ++ tail },
        .{ .versions = &.{.two}, .starting = .low, .earlier = &.{.low}, .current = .persistent, .request = head ++ top_low ++ input ++ on ++ tail },
        .{ .versions = top_set, .starting = .low, .earlier = &.{.low}, .current = .persistent, .request = head ++ input ++ on ++ tail },
        .{ .versions = &.{.two}, .starting = .persistent, .earlier = &.{.persistent}, .current = .high, .request = head ++ input ++ on ++ "," ++ off_high ++ tail },
        .{ .versions = top_set, .starting = .persistent, .earlier = &.{.persistent}, .current = .high, .request = head ++ top_high ++ input ++ on ++ "," ++ off_high ++ tail },
        .{ .versions = &.{ .one, .two }, .starting = .persistent, .earlier = &.{.persistent}, .current = .persistent, .request = head ++ input ++ on ++ tail },
        .{ .versions = &.{.two}, .starting = .low, .earlier = &.{ .persistent, .high }, .current = .low, .request = head ++ top_low ++ input ++ on ++ "," ++ off_high ++ "," ++ low ++ tail },
        .{ .versions = top_set, .starting = .low, .earlier = &.{ .persistent, .high }, .current = .low, .request = head ++ top_low ++ input ++ on ++ "," ++ off_high ++ "," ++ low ++ tail },
        .{ .versions = top_set, .starting = .low, .earlier = &.{.high}, .current = .low, .request = head ++ top_low ++ input ++ tail },
        .{ .versions = &.{ .three, .open }, .starting = .persistent, .earlier = &.{}, .current = .persistent, .request = null },
        .{ .versions = &.{ .three, .open }, .starting = .low, .earlier = &.{.persistent}, .current = .low, .request = null },
    };
    for (cases) |case| for (case.versions) |version| {
        var items: [9]codec_abi.Item = undefined;
        var count: usize = 0;
        items[count] = .{ .settings = .{ .effort = case.current, .starting_effort = case.starting, .session_affinity = @splat(0), .model_length = 1 } };
        count += 1;
        items[count] = .history_start;
        count += 1;
        for (case.earlier) |effort| {
            items[count] = .{ .operation = effort };
            count += 1;
        }
        for ([_]codec_abi.Item{ .history_end, .{ .operation = case.current }, .tools_start, .text_format, .request_end }) |item| {
            items[count] = item;
            count += 1;
        }
        var buffer: [1024]u8 = undefined;
        var request: std.Io.Writer = .fixed(&buffer);
        var carry = initial(version, case.starting);
        var encoder: Encoder = .{ .carry = carry };
        const declined = for (items[0..count]) |item| {
            const kind: codec_abi.ItemKind = item;
            if (kind.resumes()) encoder = .{ .carry = carry };
            var pieces: Pieces = .{ .len = 0 };
            encoder.encodeItem(&.{ .item = item, .handles = if (kind == .settings) 0b1 else 0 }, &pieces) catch break true;
            if (kind.endsElement()) carry = encoder.carry;
            for (pieces.slice()) |piece| try request.writeAll(switch (piece) {
                .literal => |bytes| bytes,
                .content => "m",
                .object, .base64 => unreachable,
            });
        } else false;
        if (case.request) |expected| {
            try std.testing.expect(!declined);
            try std.testing.expectEqualStrings(expected, request.buffered());
        } else try std.testing.expect(declined);
    };
}

test "the item that starts persistent reasoning is the configuration item OpenAI accepted live" {
    const probe = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("fixtures/persistent-reasoning/switch-request.json"), .{});
    defer probe.deinit();
    const accepted = for (probe.value.object.get("input").?.array.items) |item| {
        const kind = item.object.get("type") orelse continue;
        if (std.mem.eql(u8, kind.string, "configuration_update")) break item;
    } else return error.MissingSwitch;
    const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, accepted, .{});
    defer std.testing.allocator.free(expected);
    for ([_]Version{ .one, .two }) |version| {
        var encoder: Encoder = .{ .carry = .{ .version = version, .input = .{ .state = .first }, .effort = .low } };
        var pieces: Pieces = .{ .len = 0 };
        try encoder.encodeItem(&.{ .item = .{ .operation = .persistent }, .handles = 0 }, &pieces);
        try std.testing.expectEqual(@as(u8, 1), pieces.len);
        try std.testing.expectEqualStrings(expected, pieces.items[0].literal);
    }
}

test "the request headers ask for the stream, the Session's id and Rui as originator" {
    const settings: codec_abi.Settings = .{ .effort = null, .session_affinity = .{ 0x00, 0x01, 0x7f, 0x80, 0xab, 0xff } ++ @as([10]u8, @splat(0x10)), .model_length = 0 };
    var headers: codec_abi.Headers = .{ .count = 0 };
    requestHeaders(&settings, &headers);
    const expected = [_]struct { RequestHeader, []const u8 }{
        .{ .accept, "text/event-stream" },
        .{ .@"session-id", "00017f80abff10101010101010101010" },
        .{ .originator, "rui" },
    };
    try std.testing.expectEqual(@as(u8, expected.len), headers.count);
    for (expected, 0..) |want, index| {
        try std.testing.expectEqual(want[0], @as(RequestHeader, @fromBackingInt(@intCast(headers.names[index]))));
        try std.testing.expectEqualStrings(want[1], headers.value(index));
    }
}

test "quota codes take precedence over the error type by exact match" {
    const cases = [_]struct { body: []const u8, want: ?codec_abi.Refusal }{
        .{ .body = "{\"error\":{\"code\":\"api_key_spend_limit_exceeded\",\"type\":\"insufficient_quota\"}}", .want = .quota },
        .{ .body = "{\"error\":{\"code\":\"organization_usage_limit_exceeded\"}}", .want = .quota },
        .{ .body = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"type\":\"insufficient_quota\"}}", .want = null },
        .{ .body = "{\"error\":{\"code\":\"organization_usage_limit_exceeded_extra\"}}", .want = null },
        .{ .body = "{\"error\":{\"type\":\"insufficient_quota\"}}", .want = .quota },
    };
    var scratch: ClassifyScratch = undefined;
    var found: codec_abi.ErrorBody = undefined;
    for (cases) |case| {
        classify(&scratch, case.body, &found);
        try std.testing.expectEqual(case.want, found.refusal);
    }
}

test "classify answers the same with 0xAA or leftover scratch" {
    const bodies = [_][]const u8{
        "{\"error\":{\"code\":\"usage_limit_reached\",\"resets_at\":1800000123,\"message\":\"Out.\"}}",
        "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Too long.\"}}",
        "{\"error\":{\"type\":\"invalid_request_error\",\"code\":null,\"detail\":\"d\"}}",
        "{\"detail\":\"Unsupported model\"}",
        "{\"error\":{\"code\":\"cyber_policy\",\"x\":1.2.3}}",
        "{\"error\":{\"code\":\"" ++ @as([80]u8, @splat('c')) ++ "\"}}",
        "{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"The usage limit has been reached\",\"plan_type\":\"pro\",\"resets_at\":1795336193,\"eligible_promo\":null,\"resets_in_seconds\":444255}}",
        "",
    };
    const same = struct {
        fn body(expected: *const codec_abi.ErrorBody, actual: *const codec_abi.ErrorBody) !void {
            try std.testing.expectEqual(expected.context_overflow, actual.context_overflow);
            try std.testing.expectEqual(expected.refusal, actual.refusal);
            try std.testing.expectEqual(expected.resets_at, actual.resets_at);
            try std.testing.expectEqual(expected.report.code, actual.report.code);
            try std.testing.expectEqual(expected.report.message, actual.report.message);
        }
    };
    var scratch: ClassifyScratch = undefined;
    var fresh: codec_abi.ErrorBody = undefined;
    var again: codec_abi.ErrorBody = undefined;
    for (bodies) |body| {
        @memset(std.mem.asBytes(&scratch), 0xAA);
        @memset(std.mem.asBytes(&fresh), 0xAA);
        classify(&scratch, body, &fresh);
        for (bodies) |other| {
            classify(&scratch, other, &again);
            classify(&scratch, body, &again);
            try same.body(&fresh, &again);
        }
    }
    @memset(std.mem.asBytes(&scratch), 0xAA);
    classify(&scratch, bodies[0], &fresh);
    try std.testing.expectEqual(codec_abi.Refusal.quota, fresh.refusal.?);
    try std.testing.expectEqual(@as(?u64, 1_800_000_123), fresh.resets_at);
    try std.testing.expectEqualStrings("Out.", bodies[0][fresh.report.message.?.start..][0..fresh.report.message.?.length]);
}

fn describeForTesting(events: []const []const u8, scratch: *InterpretScratch, out: *std.Io.Writer) !void {
    var stream = begin(.two, .assistant_response);
    for (events) |data| {
        const event = interpretEvent(&stream, scratch, data);
        try out.print("at {t} {?d}\n", .{ event.at.stage, event.at.output_index });
        var walk: ?codec_abi.Cursor = null;
        switch (event.what) {
            .other, .done_marker => try out.print("{t}\n", .{event.what}),
            .added => |added| try out.print("added {t} {d}+{d}\n", .{ added.kind, added.id.?.start, added.id.?.length }),
            .item => |item| {
                try out.print("item {t} {t} {t}{s} {d}+{d} id {d}+{d}", .{ item.kind, item.phase, item.answer_phase, if (item.omit_reasoning_text) " omit" else "", item.whole.start, item.whole.length, item.id.?.start, item.id.?.length });
                if (item.kind == .function_call) for (item.call) |range| try out.print(" {d}+{d}", .{ range.start, range.length });
                try out.writeByte('\n');
                walk = item.members;
            },
            .completed => |completed| {
                try out.print("completed {?t} id {d}+{d}", .{ completed.check, completed.response_id.start, completed.response_id.length });
                if (completed.served_model) |model| try out.print(" model {d}+{d}", .{ model.start, model.length });
                switch (completed.usage) {
                    .absent => {},
                    .failed => |reason| try out.print(" usage {t}", .{reason}),
                    .report => |report| if (report.counts) |counts| {
                        try out.print(" usage {d}+{d} {d} {d} {d} {d}", .{ report.whole.start, report.whole.length, counts.uncached, counts.cache_read, counts.cache_write, counts.output });
                    } else try out.print(" usage {d}+{d} unusable", .{ report.whole.start, report.whole.length }),
                }
                try out.writeByte('\n');
                if (completed.check == null) walk = completed.output;
            },
            .failed => |failed| {
                try out.print("failed {t}", .{failed.reason});
                if (failed.refusal) |refusal| try out.print(" refusal {t}", .{refusal});
                inline for (.{ "code", "message" }) |name| if (@field(failed.report, name)) |range| try out.print(" " ++ name ++ " {d}+{d}", .{ range.start, range.length });
                try out.writeByte('\n');
            },
        }
        if (walk) |start| {
            var cursor = start;
            while (nextMember(.two, data, &cursor)) |member| switch (member) {
                .bag => |range| try out.print("  bag {s}\n", .{data[@intCast(range.start)..][0..@intCast(range.length)]}),
                .part => |part| try out.print("  part {t} {t} {s}\n", .{ part.array, part.kind, data[@intCast(part.text.start)..][0..@intCast(part.text.length)] }),
                .part_end => try out.print("  part_end\n", .{}),
                .terminal => |terminal| try out.print("  terminal {t} id {s}\n", .{ terminal.kind, slice(data, terminal.id.?) }),
                .terminal_failed => |reason| try out.print("  terminal_failed {t}\n", .{reason}),
            };
        }
    }
    try out.print("finish {?t}\n", .{finish(&stream)});
}

var testing_scratch: InterpretScratch = undefined;

fn expectDescribed(events: []const []const u8, expected: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try describeForTesting(events, &testing_scratch, &out);
    try std.testing.expectEqualStrings(expected, out.buffered());
}

const completed_for_testing = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}";

test "an accepted item walks as its bag members and parts in document order" {
    const done = "{\"output_index\":0,\"item\":{\"id\":\"m\",\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"annotations\":[],\"type\":\"output_text\",\"te\\u0078t\":\"o\\nk\"},{\"type\":\"refusal\",\"refusal\":\"no\",\"text\":1}],\"x\":{\"y\":[1]},\"created_by\":\"z\"},\"type\":\"response.output_item.done\"}";
    try expectDescribed(&.{ done, completed_for_testing, "[DONE]" },
        \\at item 0
        \\item message final_answer final_answer 25+214 id 32+1
        \\  bag "id":"m"
        \\  part content output_text o\nk
        \\  bag "annotations":[]
        \\  part_end
        \\  part content refusal no
        \\  bag "text":1
        \\  part_end
        \\  bag "x":{"y":[1]}
        \\at response null
        \\completed null id 47+1
        \\at stream null
        \\done_marker
        \\finish null
        \\
    );
}

test "a function call, a reasoning item and the output list walk as acceptance splits them" {
    const call = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"c\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"k\",\"arguments\":\"{}\",\"phase\":\"commentary\"}}";
    const reasoning = "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"id\":\"r\",\"summary\":[],\"encrypted_content\":\"e\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"t\"}]}}";
    const completed = "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp\",\"model\":\"gpt\",\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"id\":\"c\"},[],{\"id\":\"r\"}],\"usage\":{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":4}}}}";
    try expectDescribed(&.{ call, reasoning, completed },
        \\at item 0
        \\item function_call unphased unphased 60+120 id 90+1 122+4 139+1 155+2
        \\  bag "id":"c"
        \\  bag "status":"completed"
        \\  bag "phase":"commentary"
        \\at item 1
        \\item reasoning unphased unphased omit 60+115 id 86+1
        \\  bag "id":"r"
        \\  bag "summary":[]
        \\  bag "encrypted_content":"e"
        \\  part content reasoning_text t
        \\  part_end
        \\at response null
        \\completed null id 47+4 model 62+3 usage 155+80 6 4 0 2
        \\  terminal function_call id c
        \\  terminal_failed unexpected_json_delimiter
        \\  terminal_failed missing_provider_field
        \\finish null
        \\
    );
}

test "usage splits input tokens into uncached, cache reads and cache writes" {
    const Row = struct { usage: []const u8, want: ?codec_abi.Usage };
    const rows = [_]Row{
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2}", .want = .{ .uncached = 10, .cache_read = 0, .cache_write = 0, .output = 2 } },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":null}", .want = .{ .uncached = 10, .cache_read = 0, .cache_write = 0, .output = 2 } },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":4}}", .want = .{ .uncached = 6, .cache_read = 4, .cache_write = 0, .output = 2 } },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cache_write_tokens\":3}}", .want = .{ .uncached = 7, .cache_read = 0, .cache_write = 3, .output = 2 } },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":4,\"cache_write_tokens\":6}}", .want = .{ .uncached = 0, .cache_read = 4, .cache_write = 6, .output = 2 } },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":4,\"cache_write_tokens\":7}}", .want = null },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":11}}", .want = null },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cache_write_tokens\":\"3\"}}", .want = null },
        .{ .usage = "{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":[]}", .want = null },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("usage row {d}\n", .{at});
        var buffer: [256]u8 = undefined;
        const document = try std.fmt.bufPrint(&buffer, "{{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[],\"usage\":{s}}}}}", .{row.usage});
        var stream = begin(.two, .assistant_response);
        const event = interpretEvent(&stream, &testing_scratch, document);
        try std.testing.expectEqual(row.want, event.what.completed.usage.report.counts);
    }
}

test "a client clock request needs exactly one verified read" {
    for ([_]Version{ .client_clock, .plan_clock }) |version| {
        var encoder: Encoder = .{ .carry = initial(version, .persistent) };
        var pieces: Pieces = .{ .len = 0 };
        const read: ItemHeader = .{ .item = .required_read, .handles = 0b111 };
        const end: ItemHeader = .{ .item = .request_end, .handles = 0 };
        try encoder.encodeItem(&.{ .item = .tools_start, .handles = 0 }, &pieces);
        try encoder.encodeItem(&.{ .item = .tool, .handles = 0b111 }, &pieces);
        try std.testing.expectError(error.Declined, encoder.encodeItem(&end, &pieces));
        try encoder.encodeItem(&read, &pieces);
        try std.testing.expectError(error.Declined, encoder.encodeItem(&read, &pieces));
        try encoder.encodeItem(&end, &pieces);
    }
}

test "only a client clock response accepts a clock call and it requires the exact namespace" {
    const head = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"c\",\"status\":\"completed\",\"call_id\":\"k\",\"arguments\":\"{}\",\"name\":";
    const clock = head ++ "\"curr_time\",\"namespace\":\"clock\"}}";
    const flat = head ++ "\"curr_time\"}}";
    const invalid = codec_abi.Reason.unsupported_call_control;
    const Case = struct { version: Version = .client_clock, operation: codec_abi.Operation = .assistant_response, event: []const u8, failure: ?codec_abi.Reason = null };
    for ([_]Case{
        .{ .event = clock },
        .{ .event = clock, .version = .one, .failure = invalid },
        .{ .event = flat, .version = .two },
        .{ .event = flat, .failure = invalid },
        .{ .event = head ++ "\"curr_time\",\"namespace\":\"other\"}}", .failure = invalid },
        .{ .event = head ++ "\"bash\",\"namespace\":\"clock\"}}", .failure = invalid },
        .{ .event = head ++ "\"bash\"}}" },
        .{ .event = clock, .operation = .compaction, .failure = .unsupported_provider_output },
    }) |case| {
        var stream = begin(case.version, case.operation);
        const result = interpretEvent(&stream, &testing_scratch, case.event);
        if (case.failure) |reason| {
            try std.testing.expect(result.what == .failed);
            try std.testing.expectEqual(reason, result.what.failed.reason);
        } else {
            try std.testing.expect(result.what == .item);
            try std.testing.expectEqual(codec_abi.OutputKind.function_call, result.what.item.kind);
        }
    }
}

test "a function call may name a namespace only where the request declares the tools" {
    const head = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"c\",\"status\":\"completed\",\"call_id\":\"k\",\"arguments\":\"{}\",\"name\":";
    const Case = struct { event: []const u8, plain: bool = false, declared: bool = false };
    for ([_]Case{
        .{ .event = head ++ "\"bash\"}}", .plain = true, .declared = true },
        .{ .event = head ++ "\"bash\",\"namespace\":null}}", .plain = true, .declared = true },
        .{ .event = head ++ "\"bash\",\"namespace\":\"\"}}", .plain = true, .declared = true },
        .{ .event = head ++ "\"bash\",\"namespace\":\"bash\"}}", .declared = true },
        .{ .event = head ++ "\"bash\",\"namespace\":\"other\"}}", .declared = true },
    }) |case| for (std.enums.values(Version)) |version| {
        var stream = begin(version, .assistant_response);
        const result = interpretEvent(&stream, &testing_scratch, case.event);
        if (if (version.declaresTools()) case.declared else case.plain) {
            try std.testing.expect(result.what == .item);
        } else {
            try std.testing.expect(result.what == .failed);
            try std.testing.expectEqual(codec_abi.Reason.unsupported_call_control, result.what.failed.reason);
        }
    };
}

const encoding_steps = @import("encoding_steps.zig");

test "a replayed function call names its own namespace only where the request declares the tools" {
    const call = encoding_steps.step(.{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, 0b111, .{ "bash", "k", "{}" });
    const plain = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"k\",\"arguments\":\"{}\"";
    for (std.enums.values(Version)) |version| {
        var bytes: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        var encoder: Encoder = .{ .carry = initial(version, null) };
        try encoding_steps.encodeSteps(&encoder, &.{call}, &writer);
        const written = writer.buffered();
        const item = written[std.mem.indexOfScalar(u8, written, '{').?..];
        try std.testing.expectEqualStrings(if (version.declaresTools()) plain ++ ",\"namespace\":\"bash\"" else plain, item);
    }
}

test "an event that is not JSON fails for the reason validation names" {
    const deep = "{\"a\":" ++ @as([json.max_depth]u8, @splat('[')) ++ "1" ++ @as([json.max_depth]u8, @splat(']')) ++ "}";
    const cases = [_][2][]const u8{
        .{ "{\"type\":", "unexpected_json_end" },
        .{ "{\"a\":1,}", "expected_json_string" },
        .{ "{\"a\" 1}", "unexpected_json_delimiter" },
        .{ "[1]", "unexpected_json_delimiter" },
        .{ "{}x", "trailing_json" },
        .{ "{\"a\":}", "invalid_json_value" },
        .{ "{\"a\":01}", "invalid_json_number" },
        .{ "{\"a\":nul}", "invalid_json_literal" },
        .{ "{\"a\":\"\x01\"}", "invalid_json_string" },
        .{ "{\"a\":\"\\q\"}", "invalid_json_escape" },
        .{ "{\"a\":\"\\udc00\"}", "invalid_json_surrogate" },
        .{ "{\"a\":\"\xff\"}", "invalid_json_utf8" },
        .{ deep, "json_too_deep" },
    };
    var line: [128]u8 = undefined;
    for (cases) |case| try expectDescribed(&.{case[0]}, try std.fmt.bufPrint(&line, "at event null\nfailed {s}\nfinish provider_connection_closed\n", .{case[1]}));
}

test "the judge's verdict on an item reaches the shell as its reason or replay rule" {
    const head = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":";
    const cases = [_][2][]const u8{
        .{ "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"private\"}]}", "item reasoning unphased unphased omit" },
        .{ "{\"type\":\"reasoning\",\"id\":\"r\",\"id\":\"s\",\"encrypted_content\":\"opaque\"}", "failed duplicate_json_field" },
        .{ "{\"type\":\"compaction_v2\",\"id\":\"c\",\"encrypted_content\":\"opaque\"}", "failed unsupported_item_type" },
        .{ "{\"type\":\"message\",\"id\":\"m\",\"role\":\"user\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", "failed unsupported_message_role" },
        .{ "{\"id\":\"m\",\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"partial_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", "item message unphased commentary" },
        .{ "{\"type\":\"reasoning_deadline\",\"id\":\"rd\",\"deadline\":\"2026-12-13T01:41:46Z\",\"reason\":\"turn_start\"}", "item reasoning_deadline unphased unphased" },
        .{ "{\"type\":\"current_time_reminder\",\"id\":\"ctr\",\"current_time\":\"2026-12-12T01:41:46Z\"}", "item current_time_reminder unphased unphased" },
        .{ "{\"type\":\"clock_call\",\"id\":\"cc\",\"call_id\":\"k\",\"status\":\"completed\"}", "item clock_call unphased unphased" },
        .{ "{\"type\":\"clock_call_output\",\"id\":\"cco\",\"call_id\":\"k\",\"output\":\"t\"}", "item clock_call_output unphased unphased" },
        .{ "{\"type\":\"clock_call\",\"id\":\"cc\",\"status\":\"in_progress\",\"call_id\":\"k\"}", "failed unsupported_item_status" },
        .{ "{\"type\":\"clock_call_output\",\"type\":\"clock_call_output\",\"id\":\"cco\"}", "failed duplicate_json_field" },
    };
    var event: [512]u8 = undefined;
    var buffer: [4096]u8 = undefined;
    for (cases) |case| {
        var out: std.Io.Writer = .fixed(&buffer);
        try describeForTesting(&.{try std.fmt.bufPrint(&event, "{s}{s}}}", .{ head, case[0] })}, &testing_scratch, &out);
        if (std.mem.indexOf(u8, out.buffered(), case[1]) == null) {
            std.debug.print("expected \"{s}\" in:\n{s}", .{ case[1], out.buffered() });
            return error.TestExpectedLine;
        }
    }
}

test "a persistent reasoning item walks as one bag of every member but its type" {
    const added = "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"clock_call_output\",\"id\":\"cco\",\"call_id\":\"k\",\"output\":\"t\"}}";
    const done = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"clock_call_output\",\"id\":\"cco\",\"call_id\":\"k\",\"output\":\"t\",\"created_by\":\"z\"}}";
    try expectDescribed(&.{ added, done },
        \\at event 0
        \\added clock_call_output 95+3
        \\at item 0
        \\item clock_call_output unphased unphased 60+83 id 94+3
        \\  bag "id":"cco"
        \\  bag "call_id":"k"
        \\  bag "output":"t"
        \\finish provider_connection_closed
        \\
    );
}

test "a provider's error names its report, its refusal and context overflow" {
    try expectDescribed(&.{
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"m\"}}",
    },
        \\at event null
        \\failed reported_provider_failure code 33+21 message 67+1
        \\finish provider_connection_closed
        \\
    );
    try expectDescribed(&.{"{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"cyber_policy\",\"message\":\"no\"}}}"},
        \\at event null
        \\failed reported_provider_failure refusal policy code 73+12 message 98+2
        \\finish provider_connection_closed
        \\
    );
    try expectDescribed(&.{"{\"type\":\"error\",\"code\":\"context_length_exceeded\",\"message\":\"long\"}"},
        \\at event null
        \\failed context_overflow code 24+23 message 60+4
        \\finish provider_connection_closed
        \\
    );
}

test "an incomplete response names a reasoning deadline apart from its other reasons" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded\"}}}", "reasoning_deadline_exceeded" },
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"context_length_exceeded\"}}}", "context_overflow" },
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens_later\"}}}", "incomplete_provider_output" },
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded_later\"}}}", "incomplete_provider_output" },
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"completed\",\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded\"}}}", "incomplete_provider_output" },
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":7}}}", "incomplete_provider_output" },
        .{ "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"error\":{\"code\":\"context_length_exceeded\"},\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded\"}}}", "context_overflow" },
    };
    var expected: [256]u8 = undefined;
    for (cases) |case| try expectDescribed(&.{case[0]}, try std.fmt.bufPrint(&expected, "at event null\nfailed {s}\nfinish provider_connection_closed\n", .{case[1]}));
}

test "every entry point answers the same with 0xAA or leftover scratch" {
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\"}}",
        "{\"output_index\":0,\"item\":{\"id\":\"m\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"text\":\"ok\",\"type\":\"output_text\",\"annotations\":[]}]},\"type\":\"response.output_item.done\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"c\",\"name\":\"f\",\"call_id\":\"k\",\"arguments\":\"{}\"}}",
        "{\"type\":\"response.output_item.done\",\"output_index\":2,\"item\":{\"type\":\"message\",\"id\":\"m\",\"id\":\"n\"}}",
        "{\"type\":\"error\",\"code\":\"cyber_policy\",\"message\":\"no\"}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"m\"}],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}",
        "{\"a\":[1,}",
        "[DONE]",
    };
    var expected_buffer: [8192]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buffer);
    @memset(std.mem.asBytes(&testing_scratch), 0xAA);
    try describeForTesting(&events, &testing_scratch, &expected);
    for (0..events.len) |first| for (0..events.len) |second| {
        var left_buffer: [2048]u8 = undefined;
        var left: std.Io.Writer = .fixed(&left_buffer);
        @memset(std.mem.asBytes(&testing_scratch), 0xAA);
        try describeForTesting(events[second..][0..1], &testing_scratch, &left);
        var right_buffer: [2048]u8 = undefined;
        var right: std.Io.Writer = .fixed(&right_buffer);
        var discard: std.Io.Writer.Discarding = .init(&.{});
        try describeForTesting(events[first..][0..1], &testing_scratch, &discard.writer);
        try describeForTesting(events[second..][0..1], &testing_scratch, &right);
        try std.testing.expectEqualStrings(left.buffered(), right.buffered());
    };
    var again_buffer: [8192]u8 = undefined;
    var again: std.Io.Writer = .fixed(&again_buffer);
    try describeForTesting(&events, &testing_scratch, &again);
    try std.testing.expectEqualStrings(expected.buffered(), again.buffered());
    try std.testing.expect(std.mem.indexOf(u8, expected.buffered(), "  part content output_text ok\n  bag \"annotations\":[]\n  part_end\n") != null);
}

test "a web search call reads as its action, its targets, its pattern and its outcome" {
    const Case = struct { item: []const u8, action: codec_abi.HostedAction, targets: []const []const u8 = &.{}, pattern: ?[]const u8 = null, failed: bool = false };
    for ([_]Case{
        .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"zig \\\"io\\\"\",\"queries\":[\"zig \\\"io\\\"\"]}}", .action = .search, .targets = &.{"zig \\\"io\\\""} },
        .{ .item = "{ \"action\" : { \"url\" : \"https://a.b\" , \"type\" : \"open_page\" } , \"status\" : \"failed\" }", .action = .open_page, .targets = &.{"https://a.b"}, .failed = true },
        .{ .item = "{\"action\":{\"type\":\"find_in_page\",\"url\":\"u\",\"pattern\":\"p\",\"pattern\":\"q\"},\"action\":{\"type\":\"search\"}}", .action = .find_in_page, .targets = &.{"u"}, .pattern = "p" },
        .{ .item = "{\"action\":{\"type\":\"search\",\"query\":7}}", .action = .search },
        .{ .item = "{\"action\":{\"type\":\"search\",\"queries\":[ \"first\" , \"second\", \"third\" ]}}", .action = .search, .targets = &.{ "first", "second", "third" } },
        .{ .item = "{\"action\":{\"type\":\"search\",\"queries\":[\"a\",\"b\"],\"query\":\"a\"}}", .action = .search, .targets = &.{ "a", "b" } },
        .{ .item = "{\"action\":{\"type\":\"search\",\"query\":\"a\",\"queries\":[\"b\",\"a\"]}}", .action = .search, .targets = &.{ "a", "b", "a" } },
        .{ .item = "{\"action\":{\"type\":\"search\",\"queries\":[]}}", .action = .search },
        .{ .item = "{\"action\":{\"type\":\"search\",\"queries\":[7,\"late\",null,\"last\"]}}", .action = .search, .targets = &.{ "late", "last" } },
        .{ .item = "{\"action\":{\"type\":\"open_page\",\"url\":\"u\",\"queries\":[\"ignored\"]}}", .action = .open_page, .targets = &.{"u"} },
        .{ .item = "{\"action\":{\"type\":\"future\",\"query\":\"q\"},\"status\":\"completed\"}", .action = .none },
        .{ .item = "{\"action\":null,\"status\":null}", .action = .none },
        .{ .item = "{\"id\":\"ws\",\"status\":\"fail\\u0065d\"}", .action = .none, .failed = true },
    }) |case| {
        const item: codec_abi.OutputItem = .{
            .kind = .web_search_call,
            .phase = .unphased,
            .answer_phase = .unphased,
            .omit_reasoning_text = false,
            .whole = .{ .start = 0, .length = case.item.len },
            .id = .{ .start = 0, .length = 0 },
            .call = @splat(.{ .start = 0, .length = 0 }),
            .members = undefined,
        };
        const call = hostedCall(case.item, &item);
        try std.testing.expectEqual(case.action, call.action);
        try std.testing.expectEqual(case.failed, call.failed);
        var cursor: codec_abi.HostedCursor = .{};
        var count: usize = 0;
        while (nextHostedTarget(case.item, &call, &cursor)) |range| : (count += 1) {
            try std.testing.expect(count < case.targets.len);
            try std.testing.expectEqualStrings(case.targets[count], slice(case.item, range));
        }
        try std.testing.expectEqual(case.targets.len, count);
        try std.testing.expect(nextHostedTarget(case.item, &call, &cursor) == null);
        if (case.pattern) |text| try std.testing.expectEqualStrings(text, slice(case.item, call.pattern.?)) else try std.testing.expect(call.pattern == null);
    }
}

test "only the open version names a prompt cache key, the same for every Session" {
    for (std.enums.values(Version)) |version| {
        var encoder: Encoder = .{ .carry = .{ .version = version } };
        var pieces: Pieces = .{ .len = 0 };
        try encoder.encodeItem(&.{ .item = .{ .settings = .{ .effort = if (version.codec().clientClock()) .persistent else null, .session_affinity = @splat(7), .model_length = 1 } }, .handles = 0b1 }, &pieces);
        var keyed = false;
        for (pieces.items[0..pieces.len]) |piece| switch (piece) {
            .literal => |text| keyed = keyed or std.mem.eql(u8, text, cache_key),
            else => {},
        };
        try std.testing.expectEqual(version == .open, keyed);
    }
}

test "a summary request keeps the tool list and forbids calls by tool_choice, or on the open version in words" {
    for (std.enums.values(Version)) |version| {
        if (version.declaresTools()) continue;
        var encoder: Encoder = .{ .carry = .{ .version = version, .input = .{ .state = .comma } } };
        var pieces: Pieces = .{ .len = 0 };
        try encoder.encodeItem(&.{ .item = .summary_request, .handles = 0b1 }, &pieces);
        try std.testing.expectEqualStrings(if (version.forbidsCallsByChoice()) "\"}]}" else "\"}" ++ no_calls_in_words ++ "]}", pieces.items[pieces.len - 1].literal);
        try encoder.encodeItem(&.{ .item = .tools_start, .handles = 0 }, &pieces);
        try encoder.encodeItem(&.{ .item = .tool, .handles = 0b111 }, &pieces);
        if (version.codec().clientClock()) try encoder.encodeItem(&.{ .item = .required_read, .handles = 0b111 }, &pieces);
        try std.testing.expect(pieces.len != 0);
        try encoder.encodeItem(&.{ .item = .web_search, .handles = 0 }, &pieces);
        try std.testing.expect(pieces.len != 0);
        try encoder.encodeItem(&.{ .item = .request_end, .handles = 0 }, &pieces);
        try std.testing.expectEqualStrings(if (version.forbidsCallsByChoice()) no_calls ++ "}" else "}", pieces.items[0].literal);
    }
}

test "version two declares function tools in the history and keeps only provider-run tools at the top" {
    var pieces: Pieces = .{ .len = 0 };
    var two: Encoder = .{ .carry = .{ .input = .{ .state = .comma }, .version = .two } };
    try two.encodeItem(&.{ .item = .declare_open, .handles = 0 }, &pieces);
    try std.testing.expectEqualStrings(",", pieces.items[0].literal);
    try std.testing.expectEqualStrings("{\"type\":\"additional_tools\",\"role\":\"developer\",\"tools\":[", pieces.items[1].literal);
    try two.encodeItem(&.{ .item = .declared_tool, .handles = 0b111 }, &pieces);
    try std.testing.expectEqualStrings("{\"type\":\"function\",\"name\":\"", pieces.items[0].literal);
    try two.encodeItem(&.{ .item = .declared_tool, .handles = 0b111 }, &pieces);
    try std.testing.expectEqualStrings(",", pieces.items[0].literal);
    try two.encodeItem(&.{ .item = .declare_close, .handles = 0 }, &pieces);
    try std.testing.expectEqualStrings("]}", pieces.items[0].literal);
    try two.encodeItem(&.{ .item = .tools_start, .handles = 0 }, &pieces);
    try two.encodeItem(&.{ .item = .web_search, .handles = 0 }, &pieces);
    try std.testing.expectEqualStrings("{\"type\":\"web_search\",\"external_web_access\":true}", pieces.items[0].literal);
    try std.testing.expectError(error.Declined, two.encodeItem(&.{ .item = .tool, .handles = 0b111 }, &pieces));
    var one: Encoder = .{ .carry = .{ .version = .one } };
    try std.testing.expectError(error.Declined, one.encodeItem(&.{ .item = .declare_open, .handles = 0 }, &pieces));
}

test "effort update refusal requires an unambiguous parameter and invalid request at a rejecting status" {
    const cases = [_]struct { status: u16 = 400, body: []const u8, effort_input: ?u32 = null, refused: bool = false }{
        .{ .body = "{\"error\":{\"code\":\"unsupported_value\",\"param\":\"reasoning.effort\",\"message\":\"high is not supported\"}}", .refused = true },
        .{ .status = 422, .effort_input = 12, .body = "{\"error\":{\"type\":\"invalid_request_error\",\"code\":null,\"param\":\"input[12].reasoning.effort\",\"message\":\"high is not supported\"}}", .refused = true },
        .{ .effort_input = 3, .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"input[3].type\",\"message\":\"configuration_update is not supported\"}}", .refused = true },
        .{ .effort_input = 4, .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"input[3].type\",\"message\":\"configuration_update is not supported\"}}" },
        .{ .body = "{\"error\":{\"code\":\"unsupported_value\",\"param\":\"temperature\",\"message\":\"high is not supported\"}}" },
        .{ .status = 500, .body = "{\"error\":{\"code\":\"unsupported_value\",\"param\":\"reasoning.effort\"}}" },
        .{ .status = 200, .body = "{\"error\":{\"code\":\"unsupported_value\",\"param\":\"reasoning.effort\"}}" },
        .{ .body = "{\"error\":{\"code\":\"other\",\"param\":\"reasoning.effort\"}}" },
        .{ .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":null,\"message\":\"reasoning.effort high configuration_update unsupported\"}}" },
        .{ .effort_input = 3, .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"input[3].type\",\"message\":\"additional_tools is not supported\"}}" },
        .{ .effort_input = 3, .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"input[3].type\",\"message\":\"Invalid value: 'configuration_update'. Supported values: message\"}}", .refused = true },
        .{ .effort_input = 3, .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"input[3].type\",\"message\":\"Unsupported additional_tools; supported: configuration_update\"}}" },
        .{ .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"input[x].reasoning.effort\"}}" },
        .{ .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"reasoning.effort\",\"param\":\"reasoning.effort\"}}" },
        .{ .body = "{\"error\":{\"code\":\"invalid_value\",\"param\":\"reasoning.effort\"},\"later\":[1,]}" },
    };
    var scratch: ClassifyScratch = undefined;
    var found: codec_abi.ErrorBody = undefined;
    for (cases) |case| {
        classify(&scratch, case.body, &found);
        try std.testing.expectEqual(case.refused, effortChangeRefused(&scratch, case.status, case.body, case.effort_input));
    }
}

test "CM-80 each item that moves the input array leaves the state its table names, per version" {
    const Want = struct { sep: ?[]const u8, next: ?Input };
    const items = [_]codec_abi.Item{ .{ .message = .user }, .{ .message = .instruction }, .tool_result, .history_start, .tools_start };
    for (std.enums.values(Version)) |version| for (std.enums.values(Input)) |state| for (items) |item| {
        var encoder: Encoder = .{ .carry = .{ .version = version, .input = .{ .state = state } } };
        var pieces: Pieces = .{ .len = 0 };
        const header: ItemHeader = .{ .item = item, .handles = 0b11 };
        const want: Want = switch (item) {
            .message => |author| if (version.instructsAtTop() and state == .unopened and author == .instruction)
                .{ .sep = ",\"instructions\":\"", .next = .first }
            else
                .{ .sep = switch (state) {
                    .unopened => ",\"input\":[",
                    .comma => ",",
                    .first, .owed => null,
                }, .next = .comma },
            .tool_result => .{ .sep = switch (state) {
                .unopened => ",\"input\":[",
                .comma => ",",
                .first, .owed => null,
            }, .next = .comma },
            .history_start => switch (state) {
                .unopened => .{ .sep = ",\"input\":[", .next = .first },
                .comma => .{ .sep = ",", .next = .owed },
                .first => .{ .sep = null, .next = .first },
                .owed => .{ .sep = null, .next = .owed },
            },
            .tools_start => switch (state) {
                .unopened => .{ .sep = ",\"input\":[", .next = .first },
                .comma => .{ .sep = null, .next = .comma },
                .first => .{ .sep = null, .next = .first },
                .owed => .{ .sep = null, .next = null },
            },
            else => unreachable,
        };
        if (want.next == null) {
            try std.testing.expectError(error.Declined, encoder.encodeItem(&header, &pieces));
            try std.testing.expectEqual(state, encoder.carry.input.state);
            continue;
        }
        try encoder.encodeItem(&header, &pieces);
        try std.testing.expectEqual(want.next.?, encoder.carry.input.state);
        if (want.sep) |sep| {
            try std.testing.expectEqualStrings(sep, pieces.items[0].literal);
        } else if (pieces.len != 0) {
            try std.testing.expect(!std.mem.startsWith(u8, pieces.items[0].literal, ","));
        }
        switch (item) {
            .message => |author| if (!(version.instructsAtTop() and state == .unopened and author == .instruction)) {
                const role_index: usize = if (want.sep != null) 1 else 0;
                try std.testing.expect(std.mem.indexOf(u8, pieces.items[role_index].literal, if (author == .instruction) "\"developer\"" else "\"user\"") != null);
            },
            .tools_start => try std.testing.expectEqualStrings("],\"tools\":[", pieces.items[pieces.len - 1].literal),
            else => {},
        }
    };
}

test "CM-81 a tool gets a leading comma only after a tool in the same tool list" {
    const Step = struct { item: codec_abi.Item, comma: ?bool };
    const lists = [_]struct { version: Version, steps: []const Step }{
        .{ .version = .one, .steps = &.{
            .{ .item = .tool, .comma = false },
            .{ .item = .web_search, .comma = true },
            .{ .item = .tools_start, .comma = null },
            .{ .item = .tool, .comma = false },
            .{ .item = .tool, .comma = true },
        } },
        .{ .version = .two, .steps = &.{
            .{ .item = .declare_open, .comma = null },
            .{ .item = .declared_tool, .comma = false },
            .{ .item = .web_search, .comma = true },
            .{ .item = .declared_tool, .comma = true },
            .{ .item = .declare_close, .comma = null },
            .{ .item = .declare_open, .comma = null },
            .{ .item = .declared_tool, .comma = false },
        } },
        .{ .version = .three, .steps = &.{
            .{ .item = .declare_open, .comma = null },
            .{ .item = .declared_tool, .comma = false },
            .{ .item = .web_search, .comma = true },
            .{ .item = .declared_tool, .comma = true },
            .{ .item = .declare_close, .comma = null },
            .{ .item = .declare_open, .comma = null },
            .{ .item = .declared_tool, .comma = false },
        } },
    };
    for (lists) |list| {
        var encoder: Encoder = .{ .carry = .{ .version = list.version, .input = .{ .state = .first } } };
        for (list.steps) |step| {
            var pieces: Pieces = .{ .len = 0 };
            const header: ItemHeader = .{ .item = step.item, .handles = 0b111 };
            try encoder.encodeItem(&header, &pieces);
            const want = step.comma orelse continue;
            try std.testing.expectEqual(want, std.mem.eql(u8, pieces.items[0].literal, ","));
        }
    }
}

pub fn frameImport(version: Version, arena: std.mem.Allocator, writer: *std.Io.Writer, model: []const u8, replies: []const import_transcript.Reply) codec_abi.FrameError!void {
    for (replies, 0..) |reply, index| {
        try writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":", .{index});
        switch (reply) {
            .text => |text| {
                try writer.print("{{\"type\":\"message\",\"id\":\"imported-{d}\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{{\"type\":\"output_text\",\"annotations\":[],\"text\":", .{index});
                try std.json.Stringify.value(text, .{}, writer);
                try writer.writeAll("}]}");
            },
            .reasoning => |bag| {
                // SSE: a line break would split the event.
                const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bag, .{}) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.ForeignReasoning;
                if (value != .object) return error.ForeignReasoning;
                const kind = value.object.get("type") orelse return error.ForeignReasoning;
                if (kind != .string or !std.mem.eql(u8, kind.string, "reasoning")) return error.ForeignReasoning;
                try std.json.Stringify.value(value, .{}, writer);
            },
            .call => |call| {
                try writer.print("{{\"type\":\"function_call\",\"id\":\"imported-{d}\",\"status\":\"completed\",\"call_id\":", .{index});
                try std.json.Stringify.value(call.call_id, .{}, writer);
                try writer.writeAll(",\"name\":");
                try std.json.Stringify.value(call.name, .{}, writer);
                if (version.codec().clientClock() and std.mem.eql(u8, call.name, clock_read.name)) {
                    try writer.writeAll(",\"namespace\":\"" ++ clock_read.namespace ++ "\"");
                }
                try writer.writeAll(",\"arguments\":");
                try std.json.Stringify.value(call.arguments, .{}, writer);
                try writer.writeAll("}");
            },
        }
        try writer.writeAll("}\n\n");
    }
    try writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"imported\",\"status\":\"completed\",\"output\":[],\"model\":");
    try std.json.Stringify.value(model, .{}, writer);
    try writer.writeAll("}}\n\n");
}
