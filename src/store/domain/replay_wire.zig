const connection = @import("../../connection.zig");
const std = @import("std");
const provider_name = @import("../../provider_name.zig");
const codecs = @import("../../codecs.zig");
const replay_binding = @import("../../replay_binding.zig");
const configuration_domain = @import("configuration.zig");

pub fn wireOf(provider: connection.Name, codec: provider_name.Codec) replay_binding.Wire {
    return .{ .connection = provider, .dialect = codecs.dialect(codec) };
}

pub fn bindingOf(wire: replay_binding.Wire, model: []const u8) replay_binding.Binding {
    return .{ .wire = wire, .model = model };
}

pub fn optionalBinding(provider: ?connection.Name, codec: ?provider_name.Codec, model: ?[]const u8) error{CorruptStore}!replay_binding.Binding {
    return bindingOf(wireOf(provider orelse return error.CorruptStore, codec orelse return error.CorruptStore), model orelse return error.CorruptStore);
}

pub fn operationBindingSql(comptime alias: []const u8) []const u8 {
    return alias ++ ".provider," ++ alias ++ ".codec," ++ alias ++ ".model";
}

pub fn operationBindingAsSql(comptime alias: []const u8, comptime prefix: []const u8) []const u8 {
    return alias ++ ".provider AS " ++ prefix ++ "_provider," ++ alias ++ ".codec AS " ++ prefix ++ "_codec," ++ alias ++ ".model AS " ++ prefix ++ "_model";
}

pub const Side = struct {
    provider: []const u8,
    codec: []const u8,
    model: []const u8,
};

pub fn revisionSide(comptime alias: []const u8) Side {
    return .{ .provider = alias ++ ".provider", .codec = alias ++ ".codec", .model = alias ++ ".model" };
}

fn dialectSql(comptime codec: []const u8) []const u8 {
    comptime var out: []const u8 = "CASE";
    inline for (std.meta.tags(provider_name.Codec)) |tag| {
        out = out ++ " WHEN " ++ codec ++ "='" ++ @tagName(tag) ++ "' THEN '" ++ @tagName(codecs.dialect(tag)) ++ "'";
    }
    return out ++ " END";
}

pub fn sameBindingSql(comptime left: Side, comptime right: Side) []const u8 {
    return "(" ++ left.provider ++ "=" ++ right.provider ++ " AND " ++ dialectSql(left.codec) ++ "=" ++ dialectSql(right.codec) ++
        " AND " ++ left.model ++ "=" ++ right.model ++ ")";
}

/// Whether the compaction Operation `base` was written by the Host: its settings revision had compaction instructions.
pub fn hostWrittenSql(comptime base: []const u8) []const u8 {
    return "(" ++ configuration_domain.compactionInstructionsSql(base ++ ".session_ref", base ++ ".settings_revision") ++ " IS NOT NULL)";
}

/// Whether the base Operation `base`, whose binding is `producer`, replays into `request`: a Host summary replays on any binding.
pub fn baseReplaysSql(comptime base: []const u8, comptime producer: Side, comptime request: Side) []const u8 {
    return "(" ++ hostWrittenSql(base) ++ " OR " ++ sameBindingSql(producer, request) ++ ")";
}

/// The item kind that carries the base `base`: a Host summary is a message (2), a provider's compaction its own item (4).
pub fn baseItemKindSql(comptime base: []const u8) []const u8 {
    return "CASE WHEN " ++ hostWrittenSql(base) ++ " THEN 2 ELSE 4 END";
}
