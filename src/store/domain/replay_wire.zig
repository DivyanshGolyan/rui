const connection = @import("../../connection.zig");
const std = @import("std");
const provider_name = @import("../../provider_name.zig");
const codecs = @import("../../codecs.zig");
const replay_binding = @import("../../replay_binding.zig");

pub fn wireOf(provider: connection.Name, codec: provider_name.Codec) replay_binding.Wire {
    return .{ .connection = provider, .dialect = codecs.dialect(codec) };
}

pub fn bindingOf(wire: replay_binding.Wire, model: []const u8) replay_binding.Binding {
    return .{ .wire = wire, .model = model };
}

pub fn optionalBinding(provider: ?connection.Name, codec: ?provider_name.Codec, model: ?[]const u8) error{CorruptStore}!replay_binding.Binding {
    return bindingOf(wireOf(provider orelse return error.CorruptStore, codec orelse return error.CorruptStore), model orelse return error.CorruptStore);
}

test "client clock and hosted replay differ even for the same connection and model" {
    const name = connection.Name.parse("personal").?;
    const hosted = bindingOf(wireOf(name, .@"openai-responses/2"), "gpt-6.3-astra");
    const local = bindingOf(wireOf(name, .@"openai-client-clock/1"), "gpt-6.3-astra");
    try std.testing.expect(!hosted.eql(local));
    try std.testing.expect(!hosted.wire.eql(local.wire));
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
    comptime var out: []const u8 = "CASE " ++ codec;
    inline for (std.meta.tags(provider_name.Codec)) |tag| {
        out = out ++ " WHEN '" ++ @tagName(tag) ++ "' THEN '" ++ @tagName(codecs.dialect(tag)) ++ "'";
    }
    return out ++ " END";
}

pub fn sameBindingSql(comptime left: Side, comptime right: Side) []const u8 {
    return "(" ++ left.provider ++ "=" ++ right.provider ++ " AND " ++ dialectSql(left.codec) ++ "=" ++ dialectSql(right.codec) ++
        " AND " ++ left.model ++ "=" ++ right.model ++ ")";
}
