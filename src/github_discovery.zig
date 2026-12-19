const std = @import("std");
const catalog = @import("github_catalog.zig");
const Value = std.json.Value;
const Text = []const u8;
const Allocator = std.mem.Allocator;

pub fn describe(arena: Allocator, args: Value) !Value {
    if (args != .object or args.object.count() != 1) return invalid(arena, "invalid_arguments", "describe");
    const query = args.object.get("describe") orelse return invalid(arena, "invalid_arguments", "describe");
    if (query != .object) return invalid(arena, "invalid_arguments", "describe");
    var target: ?catalog.Target = null;
    var event: ?Text = null;
    var it = query.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "target")) {
            if (value != .string) return invalid(arena, "invalid_arguments", "describe.target");
            target = std.meta.stringToEnum(catalog.Target, value.string) orelse return invalid(arena, "unsupported_target", "describe.target");
        } else if (std.mem.eql(u8, key, "event")) {
            if (value != .string) return invalid(arena, "invalid_arguments", "describe.event");
            event = value.string;
        } else return invalid(arena, "unknown_field", try std.fmt.allocPrint(arena, "describe.{s}", .{key}));
    }
    if (event) |name| {
        const fields = catalog.fields(target, name) orelse return invalid(arena, "unknown_event", "describe.event");
        if (target) |kind| {
            if (!catalog.supports(kind, name)) return invalid(arena, "unsupported_event", "describe.event");
        }
        return encode(arena, .{ .event = name, .fields = fields });
    }
    if (target) |kind| {
        var groups: Value = .{ .object = .empty };
        if (catalog.group(kind, "ci")) |ci| try groups.object.put(arena, "ci", try parse(arena, ci));
        return encode(arena, .{
            .target = @tagName(kind),
            .events = catalog.events(kind),
            .groups = groups,
            .defaults = try parse(arena, catalog.defaults(kind)),
            .terminal = terminal(kind),
        });
    }
    const Summary = struct { target: Text, summary: Text };
    const kinds = std.enums.values(catalog.Target);
    var targets: [kinds.len]Summary = undefined;
    for (kinds, &targets) |kind, *item| item.* = .{ .target = @tagName(kind), .summary = summary(kind) };
    return encode(arena, .{ .targets = targets });
}

fn summary(target: catalog.Target) Text {
    return switch (target) {
        .repository => "New pull requests and issues",
        .pull_request => "Commits, reviews, comments and CI",
        .discussion => "Discussion updates, comments and replies",
        .issue => "Issue updates and comments",
        .comment => "Comment changes and reactions",
        .review_comment => "Review replies, thread updates and reactions",
        .workflow => "Workflow runs",
        .workflow_run => "Run completion and job failures",
        .check_run => "Check progress and conclusion",
        .job => "Job progress and conclusion",
        .commit => "CI and commit comments",
        .branch => "Branch head changes",
    };
}

fn terminal(target: catalog.Target) ?Text {
    return switch (target) {
        .pull_request => "closed or merged",
        .issue, .discussion => "closed",
        .comment, .review_comment, .branch => "deleted",
        .workflow_run, .check_run, .job => "completed",
        .workflow, .commit, .repository => null,
    };
}

fn invalid(arena: Allocator, code: Text, path: Text) !Value {
    return encode(arena, .{ .@"error" = code, .path = path });
}

fn encode(arena: Allocator, value: anytype) !Value {
    return parse(arena, try std.json.Stringify.valueAlloc(arena, value, .{}));
}

fn parse(arena: Allocator, source: Text) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, source, .{});
}

test "GitHub discovery needs no URL or account and returns compact summaries" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const overview = try describe(a, try parse(a, "{\"describe\":{}}"));
    const targets = overview.object.get("targets").?.array.items;
    try std.testing.expectEqual(std.enums.values(catalog.Target).len, targets.len);
    for (targets) |entry| {
        try std.testing.expect(entry.object.get("summary").?.string.len != 0);
        try std.testing.expect(!entry.object.contains("defaults"));
    }
    const repository = try describe(a, try parse(a,
        \\{"describe":{"target":"repository"}}
    ));
    try std.testing.expect(repository.object.get("terminal").? == .null);
    const discussion = try describe(a, try parse(a,
        \\{"describe":{"target":"discussion"}}
    ));
    try std.testing.expectEqualStrings("closed", discussion.object.get("terminal").?.string);
    try std.testing.expectEqualStrings("discussion_comment", discussion.object.get("events").?.array.items[1].string);
    const issue = try describe(a, try parse(a,
        \\{"describe":{"target":"issue"}}
    ));
    try std.testing.expect(!issue.object.get("groups").?.object.contains("ci"));
    const pr = try describe(a, try parse(a,
        \\{"describe":{"target":"pull_request"}}
    ));
    try std.testing.expectEqualStrings("closed or merged", pr.object.get("terminal").?.string);
    try std.testing.expect(pr.object.get("groups").?.object.get("ci").?.array.items.len != 0);
    try std.testing.expect(pr.object.get("defaults").?.array.items.len != 0);
    const check = try describe(a, try parse(a,
        \\{"describe":{"event":"check_run"}}
    ));
    for (check.object.get("fields").?.array.items) |field| {
        if (!std.mem.eql(u8, field.object.get("path").?.string, "check_run.conclusion")) continue;
        try std.testing.expect(field.object.get("nullable").?.bool);
        try std.testing.expect(field.object.get("values").?.array.items.len != 0);
        return;
    }
    return error.MissingConclusion;
}

test "GitHub discovery rejects mixed operations and unsupported requests locally" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_]struct { Text, Text }{
        .{ "{\"describe\":{},\"url\":\"x\"}", "invalid_arguments" },
        .{ "{\"describe\":{},\"account\":\"bot\"}", "invalid_arguments" },
        .{ "{\"describe\":true}", "invalid_arguments" },
        .{ "{\"describe\":{\"bad\":true}}", "unknown_field" },
        .{ "{\"describe\":{\"event\":\"bad\"}}", "unknown_event" },
        .{ "{\"describe\":{\"target\":\"bad\"}}", "unsupported_target" },
        .{
            \\{"describe":{"target":"issue","event":"check_run"}}
            ,
            "unsupported_event",
        },
    }) |case| {
        const result = try describe(a, try parse(a, case[0]));
        try std.testing.expectEqualStrings(case[1], result.object.get("error").?.string);
    }
}

test "GitHub discovery scopes queue actions to direct PRs" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    inline for (.{ "repository", "pull_request" }) |target| {
        const args = try parse(a, "{\"describe\":{\"target\":\"" ++ target ++ "\",\"event\":\"pull_request\"}}");
        const reply = try std.json.Stringify.valueAlloc(a, try describe(a, args), .{});
        inline for (.{ "enqueued", "dequeued" }) |name| try std.testing.expectEqual(std.mem.eql(u8, target, "pull_request"), std.mem.indexOf(u8, reply, name) != null);
    }
}
