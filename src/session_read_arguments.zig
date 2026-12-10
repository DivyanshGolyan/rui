const std = @import("std");
const cli_args = @import("cli_args.zig");
const protocol = @import("protocol.zig");
const session_search = @import("session_search.zig");

pub const Inspection = union(enum) {
    failed_response: protocol.FailedResponseExport,
    report: protocol.ReportProfile,
};

pub const InspectionError = error{ InvalidArguments, UnknownReportProfile, Overflow, InvalidCharacter };

pub fn inspection(parsed: *const cli_args.Parsed) InspectionError!Inspection {
    if (parsed.get("failed-response")) |part| return .{ .failed_response = .{
        .part = std.meta.stringToEnum(protocol.FailedResponsePart, part) orelse return error.InvalidArguments,
        .operation = (try parsed.number(u64, "operation")) orelse return error.InvalidArguments,
        .attempt = (try parsed.number(u64, "attempt")) orelse return error.InvalidArguments,
    } };
    if (parsed.get("operation") != null or parsed.get("attempt") != null) return error.InvalidArguments;
    const profile = parsed.get("profile") orelse return .{ .report = .current };
    return .{ .report = std.meta.stringToEnum(protocol.ReportProfile, profile) orelse return error.UnknownReportProfile };
}

pub fn search(parsed: *const cli_args.Parsed) error{ InvalidArguments, Overflow, InvalidCharacter }!session_search.Request {
    var arguments: session_search.Arguments = .{};
    if (parsed.get("cursor")) |cursor| {
        arguments.seen.insert(.cursor);
        arguments.cursor.set(cursor) catch return error.InvalidArguments;
    } else {
        arguments.seen.insert(.query);
        arguments.start.query.set(parsed.positional orelse "") catch return error.InvalidArguments;
        if (parsed.get("kind")) |kind| arguments.start.kinds = .initOne(std.meta.stringToEnum(session_search.Kind, kind) orelse return error.InvalidArguments);
        if (parsed.get("limit")) |limit| arguments.start.limit = try std.fmt.parseInt(u8, limit, 10);
    }
    return arguments.request() catch error.InvalidArguments;
}

fn parse(command: cli_args.Command, args: []const []const u8, storage: []u8) !cli_args.Parsed {
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    var refusal: cli_args.Refusal = undefined;
    return command.definition().parse(args, fixed.allocator(), &refusal);
}

test "an inspection exports one failed response with its operation and attempt, or reads a report profile" {
    const Row = struct { args: []const []const u8, want: InspectionError!Inspection };
    for ([_]Row{
        .{ .args = &.{ "--session", "k7m2qx" }, .want = .{ .report = .current } },
        .{ .args = &.{ "--session", "k7m2qx", "--profile", "current" }, .want = .{ .report = .current } },
        .{ .args = &.{ "--session", "k7m2qx", "--profile", "full" }, .want = .{ .report = .full } },
        .{ .args = &.{ "--session", "k7m2qx", "--failed-response", "body", "--operation", "1", "--attempt", "2" }, .want = .{ .failed_response = .{ .part = .body, .operation = 1, .attempt = 2 } } },
        .{ .args = &.{ "--session", "k7m2qx", "--failed-response", "metadata", "--operation", "9223372036854775807", "--attempt", "1" }, .want = .{ .failed_response = .{ .part = .metadata, .operation = 9223372036854775807, .attempt = 1 } } },
        .{ .args = &.{ "--session", "k7m2qx", "--failed-response", "body", "--operation", "1" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--session", "k7m2qx", "--failed-response", "metadata", "--attempt", "1" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--session", "k7m2qx", "--failed-response", "body" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--session", "k7m2qx", "--operation", "1" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--session", "k7m2qx", "--attempt", "1" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--session", "k7m2qx", "--operation", "1", "--attempt", "1" }, .want = error.InvalidArguments },
        .{ .args = &.{ "--session", "k7m2qx", "--profile", "full", "--operation", "1" }, .want = error.InvalidArguments },
    }) |row| {
        var storage: [2048]u8 = undefined;
        const parsed = try parse(.session_inspect, row.args, &storage);
        const got = inspection(&parsed);
        if (row.want) |want| try std.testing.expectEqualDeep(want, try got) else |err| try std.testing.expectError(err, got);
    }
}

test "a search starts from a query that fits with its kind and limit, or continues from a cursor" {
    const Want = error{ InvalidArguments, Overflow, InvalidCharacter }!session_search.Request;
    const Row = struct { args: []const []const u8, want: Want };
    const longest_query: [session_search.max_query_bytes]u8 = @splat('q');
    const long_query: [session_search.max_query_bytes + 1]u8 = @splat('q');
    const longest_cursor: [session_search.max_cursor_bytes]u8 = @splat('c');
    const long_cursor: [session_search.max_cursor_bytes + 1]u8 = @splat('c');
    var start: session_search.Start = .{ .query = .{} };
    try start.query.set("deploy");
    var user_three = start;
    user_three.kinds = .initOne(.user);
    user_three.limit = 3;
    var longest_start: session_search.Start = .{ .query = .{} };
    try longest_start.query.set(&longest_query);
    var cursor: session_search.Cursor = .{};
    try cursor.set("next-page");
    var longest: session_search.Cursor = .{};
    try longest.set(&longest_cursor);
    for ([_]Row{
        .{ .args = &.{"deploy"}, .want = .{ .start = start } },
        .{ .args = &.{ "deploy", "--kind", "user", "--limit", "3" }, .want = .{ .start = user_three } },
        .{ .args = &.{&longest_query}, .want = .{ .start = longest_start } },
        .{ .args = &.{&long_query}, .want = error.InvalidArguments },
        .{ .args = &.{""}, .want = error.InvalidArguments },
        .{ .args = &.{"\xff"}, .want = error.InvalidArguments },
        .{ .args = &.{ "--cursor", "next-page" }, .want = .{ .continue_from = cursor } },
        .{ .args = &.{ "--cursor", &longest_cursor }, .want = .{ .continue_from = longest } },
        .{ .args = &.{ "--cursor", &long_cursor }, .want = error.InvalidArguments },
        .{ .args = &.{ "--cursor", "" }, .want = error.InvalidArguments },
    }) |row| {
        var storage: [4096]u8 = undefined;
        const parsed = try parse(.session_search, row.args, &storage);
        const got = search(&parsed);
        if (row.want) |want| try std.testing.expectEqualDeep(want, try got) else |err| try std.testing.expectError(err, got);
    }
}
