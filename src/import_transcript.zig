//! `transcript/1`, the hub of history import: one foreign conversation as the linear items
//! its model saw, neutral to the harness it came from. Each source harness has a reader that
//! writes it, one per source format version; the Host's importer is its only consumer.
//! `parseItem` is the boundary: an item it returns holds every rule below, so the importer
//! never checks shape again.
//!
//! One item is one JSON line, tagged by `kind`:
//!
//!   {"kind":"user","parts":[Part...]}
//!   {"kind":"instructions","text":"..."}
//!   {"kind":"assistant","dialect":"openai_responses","model":"...","replies":[Reply...]}
//!   {"kind":"head","first_kept":N,"summary":"..."}
//!
//!   Part  = {"kind":"text","text":"..."} | {"kind":"image","media_type":"image/png","data":"<base64>"}
//!   Reply = {"kind":"text","text":"..."} | {"kind":"reasoning","bag":"..."}
//!         | {"kind":"call","call_id":"...","name":"...","arguments":"{...}","result":Result}
//!   Result = {"outcome":"succeeded"|"failed"|"lost","parts":[Part...]}
//!
//! A call carries its result, so a call without one cannot be written. A source that
//! crashed in the middle of a call says so with outcome `lost` and no parts.
//! A head says where the model's context starts: the model saw `summary` (if any) and then
//! the items from ordinal `first_kept` on. A reset heads itself; a compaction heads the
//! first item it kept. Ordinals count lines from 0, so the Host keeps no foreign id map.

const std = @import("std");
const input_media = @import("input_media.zig");
const codec_abi = @import("codec_abi.zig");
const limits = @import("history_import_limits.zig");

pub const version: u32 = 1;

pub const max_line_bytes = limits.max_item_bytes;
pub const max_dialect_bytes = 64;
pub const max_model_bytes = codec_abi.max_model_bytes;
pub const max_call_id_bytes = 256;
pub const max_tool_name_bytes = 256;

pub const Part = union(enum) {
    text: []const u8,
    image: Image,

    pub const Image = struct { format: input_media.Format, bytes: []const u8 };
};

pub const Outcome = enum { succeeded, failed, lost };

pub const Call = struct {
    call_id: []const u8,
    name: []const u8,
    /// JSON object text, as the model wrote it.
    arguments: []const u8,
    outcome: Outcome,
    /// Empty when `outcome` is `lost`.
    parts: []const Part,
};

pub const Reply = union(enum) {
    text: []const u8,
    /// Opaque to the hub; meaningful only to a codec of the assistant's dialect.
    reasoning: []const u8,
    call: Call,
};

pub const Assistant = struct {
    dialect: []const u8,
    model: []const u8,
    replies: []const Reply,
};

pub const Head = struct {
    first_kept: u64,
    summary: ?[]const u8,
};

pub const Item = union(enum) {
    user: []const Part,
    instructions: []const u8,
    assistant: Assistant,
    head: Head,
};

/// Why a line is not a `transcript/1` item. The importer names it with the line's ordinal.
pub const Refusal = enum {
    too_large,
    malformed,
    /// A member that belongs to another kind, or a member the kind requires is missing.
    wrong_members,
    empty_text,
    empty_list,
    too_long,
    unsupported_image,
    /// The bytes are another format than `media_type` names.
    image_type_mismatch,
    invalid_image_data,
    arguments_not_object,
    repeated_call_id,
    lost_result_has_parts,
    head_ahead,
};

pub const Parsed = union(enum) {
    item: Item,
    refused: Refusal,
};

/// Parses line `ordinal` into `arena`. Every value in the item lives in `arena` or `line`.
pub fn parseItem(arena: std.mem.Allocator, ordinal: u64, line: []const u8) error{OutOfMemory}!Parsed {
    if (line.len > max_line_bytes) return .{ .refused = .too_large };
    const wire = std.json.parseFromSliceLeaky(Wire.WireItem, arena, line, .{ .allocate = .alloc_if_needed }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = .malformed },
    };
    var check: Check = .{};
    const item = lower(arena, &check, ordinal, wire) catch |err| switch (err) {
        error.Refused => return .{ .refused = check.refusal },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .item = item };
}

const Wire = struct {
    const WirePart = struct {
        kind: enum { text, image },
        text: ?[]const u8 = null,
        media_type: ?[]const u8 = null,
        data: ?[]const u8 = null,
    };
    const WireResult = struct {
        outcome: Outcome,
        parts: []const WirePart,
    };
    const WireReply = struct {
        kind: enum { text, reasoning, call },
        text: ?[]const u8 = null,
        bag: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,
        result: ?WireResult = null,
    };
    const WireItem = struct {
        kind: enum { user, instructions, assistant, head },
        parts: ?[]const WirePart = null,
        text: ?[]const u8 = null,
        dialect: ?[]const u8 = null,
        model: ?[]const u8 = null,
        replies: ?[]const WireReply = null,
        first_kept: ?u64 = null,
        summary: ?[]const u8 = null,
    };
};

/// A refusal travels as the error `Refused` with its reason in `Check.refusal`, so each
/// rule below is one line that names its reason.
const Check = struct {
    refusal: Refusal = undefined,

    fn fail(self: *Check, refusal: Refusal) error{Refused} {
        self.refusal = refusal;
        return error.Refused;
    }

    /// The members of `wire` that are set are exactly `required` plus any of `optional`.
    fn members(self: *Check, wire: anytype, comptime required: []const []const u8, comptime optional: []const []const u8) error{Refused}!void {
        inline for (comptime std.meta.fieldNames(@TypeOf(wire))) |name| {
            if (@typeInfo(@TypeOf(@field(wire, name))) != .optional) continue;
            const set = @field(wire, name) != null;
            const is_required = comptime named(required, name);
            const allowed = is_required or comptime named(optional, name);
            if (set and !allowed) return self.fail(.wrong_members);
            if (!set and is_required) return self.fail(.wrong_members);
        }
    }

    fn text(self: *Check, value: []const u8, limit: usize) error{Refused}![]const u8 {
        if (value.len == 0) return self.fail(.empty_text);
        if (value.len > limit) return self.fail(.too_long);
        return value;
    }
};

fn named(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn lower(arena: std.mem.Allocator, check: *Check, ordinal: u64, wire: Wire.WireItem) error{ OutOfMemory, Refused }!Item {
    switch (wire.kind) {
        .user => {
            try check.members(wire, &.{"parts"}, &.{});
            const parts = try lowerParts(arena, check, wire.parts.?);
            if (parts.len == 0) return check.fail(.empty_list);
            return .{ .user = parts };
        },
        .instructions => {
            try check.members(wire, &.{"text"}, &.{});
            return .{ .instructions = try check.text(wire.text.?, max_line_bytes) };
        },
        .assistant => {
            try check.members(wire, &.{ "dialect", "model", "replies" }, &.{});
            const wire_replies = wire.replies.?;
            if (wire_replies.len == 0) return check.fail(.empty_list);
            const replies = try arena.alloc(Reply, wire_replies.len);
            for (wire_replies, replies, 0..) |wire_reply, *reply, index| {
                reply.* = try lowerReply(arena, check, wire_reply);
                if (reply.* == .call) for (replies[0..index]) |earlier| {
                    if (earlier == .call and std.mem.eql(u8, earlier.call.call_id, reply.call.call_id)) return check.fail(.repeated_call_id);
                };
            }
            return .{ .assistant = .{
                .dialect = try check.text(wire.dialect.?, max_dialect_bytes),
                .model = try check.text(wire.model.?, max_model_bytes),
                .replies = replies,
            } };
        },
        .head => {
            try check.members(wire, &.{"first_kept"}, &.{"summary"});
            const first_kept = wire.first_kept.?;
            if (first_kept > ordinal) return check.fail(.head_ahead);
            const summary = if (wire.summary) |summary| try check.text(summary, max_line_bytes) else null;
            return .{ .head = .{ .first_kept = first_kept, .summary = summary } };
        },
    }
}

fn lowerReply(arena: std.mem.Allocator, check: *Check, wire: Wire.WireReply) error{ OutOfMemory, Refused }!Reply {
    switch (wire.kind) {
        .text => {
            try check.members(wire, &.{"text"}, &.{});
            return .{ .text = try check.text(wire.text.?, max_line_bytes) };
        },
        .reasoning => {
            try check.members(wire, &.{"bag"}, &.{});
            return .{ .reasoning = try check.text(wire.bag.?, max_line_bytes) };
        },
        .call => {
            try check.members(wire, &.{ "call_id", "name", "arguments", "result" }, &.{});
            const arguments = wire.arguments.?;
            if (!try isObject(arena, arguments)) return check.fail(.arguments_not_object);
            const result = wire.result.?;
            const parts = try lowerParts(arena, check, result.parts);
            if (result.outcome == .lost and parts.len != 0) return check.fail(.lost_result_has_parts);
            return .{ .call = .{
                .call_id = try check.text(wire.call_id.?, max_call_id_bytes),
                .name = try check.text(wire.name.?, max_tool_name_bytes),
                .arguments = arguments,
                .outcome = result.outcome,
                .parts = parts,
            } };
        },
    }
}

fn lowerParts(arena: std.mem.Allocator, check: *Check, wire: []const Wire.WirePart) error{ OutOfMemory, Refused }![]const Part {
    const parts = try arena.alloc(Part, wire.len);
    for (wire, parts) |wire_part, *part| part.* = switch (wire_part.kind) {
        .text => text: {
            try check.members(wire_part, &.{"text"}, &.{});
            break :text .{ .text = try check.text(wire_part.text.?, max_line_bytes) };
        },
        .image => .{ .image = try lowerImage(arena, check, wire_part) },
    };
    return parts;
}

fn lowerImage(arena: std.mem.Allocator, check: *Check, wire: Wire.WirePart) error{ OutOfMemory, Refused }!Part.Image {
    try check.members(wire, &.{ "media_type", "data" }, &.{});
    const format = formatOf(wire.media_type.?) orelse return check.fail(.unsupported_image);
    const decoder = std.base64.standard.Decoder;
    const encoded = wire.data.?;
    const size = decoder.calcSizeForSlice(encoded) catch return check.fail(.invalid_image_data);
    if (size == 0) return check.fail(.invalid_image_data);
    const bytes = try arena.alloc(u8, size);
    decoder.decode(bytes, encoded) catch return check.fail(.invalid_image_data);
    scanImage(bytes, format) catch |err| return check.fail(switch (err) {
        error.UnsupportedImage => .unsupported_image,
        error.ImageMimeMismatch => .image_type_mismatch,
        error.MalformedImage, error.TruncatedImage, error.ImageResourceLimit => .invalid_image_data,
    });
    return .{ .format = format, .bytes = bytes };
}

/// The same check a Message's image gets, so an imported image is one Rui could have taken.
fn scanImage(bytes: []const u8, format: input_media.Format) input_media.Error!void {
    var scanner: input_media.Scanner = try .init(bytes.len, format, .{});
    var allowance = bytes.len;
    _ = try scanner.advance(bytes, &allowance);
    _ = try scanner.finish();
}

fn formatOf(media_type: []const u8) ?input_media.Format {
    for (std.enums.values(input_media.Format)) |format| {
        if (std.mem.eql(u8, media_type, format.mime())) return format;
    }
    return null;
}

fn isObject(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

fn expectRefused(refusal: Refusal, ordinal: u64, line: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseItem(arena.allocator(), ordinal, line);
    try std.testing.expectEqual(Parsed{ .refused = refusal }, switch (parsed) {
        .refused => parsed,
        .item => return error.TestExpectedRefusal,
    });
}

fn expectItem(arena: *std.heap.ArenaAllocator, ordinal: u64, line: []const u8) !Item {
    return switch (try parseItem(arena.allocator(), ordinal, line)) {
        .item => |item| item,
        .refused => error.TestUnexpectedRefusal,
    };
}

const png_base64 = base64(input_media.png_fixture);

fn base64(comptime bytes: []const u8) *const [std.base64.standard.Encoder.calcSize(bytes.len)]u8 {
    comptime {
        var text: [std.base64.standard.Encoder.calcSize(bytes.len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&text, bytes);
        const final = text;
        return &final;
    }
}

fn userImage(comptime media_type: []const u8, comptime data: []const u8) []const u8 {
    return "{\"kind\":\"user\",\"parts\":[{\"kind\":\"image\",\"media_type\":\"" ++ media_type ++ "\",\"data\":\"" ++ data ++ "\"}]}";
}

test "each item kind parses into its domain value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const user = try expectItem(&arena, 0, "{\"kind\":\"user\",\"parts\":[{\"kind\":\"text\",\"text\":\"look\"},{\"kind\":\"image\",\"media_type\":\"image/png\",\"data\":\"" ++ png_base64 ++ "\"}]}");
    try std.testing.expectEqualStrings("look", user.user[0].text);
    try std.testing.expectEqual(input_media.Format.png, user.user[1].image.format);
    try std.testing.expectEqualSlices(u8, input_media.png_fixture, user.user[1].image.bytes);

    const instructions = try expectItem(&arena, 1,
        \\{"kind":"instructions","text":"be brief"}
    );
    try std.testing.expectEqualStrings("be brief", instructions.instructions);

    const assistant = try expectItem(&arena, 2,
        \\{"kind":"assistant","dialect":"openai_responses","model":"gpt-5.1","replies":[
        \\ {"kind":"reasoning","bag":"{\"id\":\"rs_1\"}"},
        \\ {"kind":"text","text":"running it"},
        \\ {"kind":"call","call_id":"c1","name":"bash","arguments":"{\"command\":\"ls\"}","result":{"outcome":"succeeded","parts":[{"kind":"text","text":"a.txt"}]}},
        \\ {"kind":"call","call_id":"c2","name":"bash","arguments":"{}","result":{"outcome":"lost","parts":[]}}
        \\]}
    );
    const replies = assistant.assistant.replies;
    try std.testing.expectEqualStrings("openai_responses", assistant.assistant.dialect);
    try std.testing.expectEqualStrings("{\"id\":\"rs_1\"}", replies[0].reasoning);
    try std.testing.expectEqualStrings("running it", replies[1].text);
    try std.testing.expectEqual(Outcome.succeeded, replies[2].call.outcome);
    try std.testing.expectEqualStrings("a.txt", replies[2].call.parts[0].text);
    try std.testing.expectEqual(Outcome.lost, replies[3].call.outcome);

    const compaction = try expectItem(&arena, 7,
        \\{"kind":"head","first_kept":5,"summary":"earlier work"}
    );
    try std.testing.expectEqual(Head{ .first_kept = 5, .summary = compaction.head.summary }, compaction.head);
    try std.testing.expectEqualStrings("earlier work", compaction.head.summary.?);

    const reset = try expectItem(&arena, 8,
        \\{"kind":"head","first_kept":8}
    );
    try std.testing.expectEqual(Head{ .first_kept = 8, .summary = null }, reset.head);
}

test "a line that breaks a hub rule is refused with that rule" {
    try expectRefused(.malformed, 0, "{\"kind\":\"user\"");
    try expectRefused(.malformed, 0, "{\"kind\":\"tool_result\"}");
    try expectRefused(.malformed, 0,
        \\{"kind":"user","parts":[{"kind":"text","text":"hi"}],"extra":1}
    );
    try expectRefused(.wrong_members, 0,
        \\{"kind":"user","parts":[{"kind":"text","text":"hi"}],"text":"also"}
    );
    try expectRefused(.wrong_members, 0,
        \\{"kind":"assistant","dialect":"openai_responses","replies":[{"kind":"text","text":"x"}]}
    );
    try expectRefused(.wrong_members, 0,
        \\{"kind":"assistant","dialect":"d","model":"m","replies":[{"kind":"call","call_id":"c","name":"n","arguments":"{}"}]}
    );
    try expectRefused(.empty_list, 0,
        \\{"kind":"user","parts":[]}
    );
    try expectRefused(.empty_list, 0,
        \\{"kind":"assistant","dialect":"d","model":"m","replies":[]}
    );
    try expectRefused(.empty_text, 0,
        \\{"kind":"user","parts":[{"kind":"text","text":""}]}
    );
    try expectRefused(.too_long, 0,
        \\{"kind":"assistant","dialect":"a-dialect-name-that-runs-well-past-the-sixty-four-byte-limit-for-it","model":"m","replies":[{"kind":"text","text":"x"}]}
    );
    try expectRefused(.unsupported_image, 0, userImage("image/gif", "R0lG"));
    try expectRefused(.image_type_mismatch, 0, userImage("image/jpeg", png_base64));
    try expectRefused(.invalid_image_data, 0, userImage("image/png", "not base64!"));
    try expectRefused(.invalid_image_data, 0, userImage("image/png", base64(input_media.png_fixture[0 .. input_media.png_fixture.len - 1])));
    try expectRefused(.arguments_not_object, 0,
        \\{"kind":"assistant","dialect":"d","model":"m","replies":[{"kind":"call","call_id":"c","name":"n","arguments":"[1]","result":{"outcome":"failed","parts":[]}}]}
    );
    try expectRefused(.repeated_call_id, 0,
        \\{"kind":"assistant","dialect":"d","model":"m","replies":[
        \\ {"kind":"call","call_id":"c","name":"n","arguments":"{}","result":{"outcome":"failed","parts":[]}},
        \\ {"kind":"call","call_id":"c","name":"n","arguments":"{}","result":{"outcome":"failed","parts":[]}}]}
    );
    try expectRefused(.lost_result_has_parts, 0,
        \\{"kind":"assistant","dialect":"d","model":"m","replies":[{"kind":"call","call_id":"c","name":"n","arguments":"{}","result":{"outcome":"lost","parts":[{"kind":"text","text":"x"}]}}]}
    );
    try expectRefused(.head_ahead, 3,
        \\{"kind":"head","first_kept":4}
    );
}

test "a line over the line limit is refused before it is parsed" {
    const line = try std.testing.allocator.alloc(u8, max_line_bytes + 1);
    defer std.testing.allocator.free(line);
    @memset(line, ' ');
    try expectRefused(.too_large, 0, line);
}
