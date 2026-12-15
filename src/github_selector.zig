const std = @import("std");
const catalog = @import("github_catalog.zig");
const schema = @import("github_fields_generated.zig");
const Value = std.json.Value;
const Text = []const u8;

pub const Diagnostic = struct {
    @"error": enum { unknown_event, unsupported_event, unknown_field, invalid_value, invalid_pattern, pattern_too_complex, empty_subscription },
    path: Text,
    value: ?Scalar = null,
    allowed: []const Text = &.{},
};

pub const Result = union(enum) { ok: Subscription, invalid: Diagnostic };

pub const Subscription = struct {
    include: []const Selector,
    exclude: []const Selector,
    until: []const Selector,

    pub fn observes(self: Subscription, event: Text) bool {
        for ([_][]const Selector{ self.include, self.until }) |selectors| {
            for (selectors) |selector| if (std.mem.eql(u8, selector.event, event)) return true;
        }
        return false;
    }

    pub fn selected(self: Subscription, payload: Value) bool {
        return matches(self.include, payload) and !matches(self.exclude, payload);
    }

    pub fn untilMatched(self: Subscription, payload: Value) bool {
        return matches(self.until, payload);
    }
};

const Selector = struct {
    event: Text,
    conditions: []Condition,
};

const Scalar = union(enum) {
    string: Text,
    integer: i64,
    boolean: bool,
    null_value,

    fn from(value: Value) ?Scalar {
        return switch (value) {
            .string => |v| .{ .string = v },
            .integer => |v| .{ .integer = v },
            .bool => |v| .{ .boolean = v },
            .null => .null_value,
            else => null,
        };
    }

    pub fn jsonStringify(self: Scalar, writer: anytype) !void {
        switch (self) {
            .null_value => try writer.write(null),
            inline else => |v| try writer.write(v),
        }
    }
};

const Condition = struct {
    path: Text,
    alternatives: []const Scalar,

    fn accepts(self: Condition, actual: Scalar) bool {
        for (self.alternatives) |expected| {
            if (switch (expected) {
                .string => |s| actual == .string and std.mem.eql(u8, s, actual.string),
                .integer => |n| actual == .integer and n == actual.integer,
                .boolean => |b| actual == .boolean and b == actual.boolean,
                .null_value => actual == .null_value,
            }) return true;
        }
        return false;
    }
};

fn matches(selectors: []const Selector, payload: Value) bool {
    if (payload != .object) return false;
    const event = payload.object.get("event") orelse return false;
    if (event != .string) return false;
    next: for (selectors) |selector| {
        if (!std.mem.eql(u8, selector.event, event.string)) continue;
        for (selector.conditions) |condition| {
            var actual = payload;
            var parts = std.mem.splitScalar(u8, condition.path, '.');
            while (parts.next()) |part| {
                if (actual != .object) continue :next;
                actual = actual.object.get(part) orelse continue :next;
            }
            if (!condition.accepts(Scalar.from(actual) orelse continue :next)) continue :next;
        }
        return true;
    }
    return false;
}

pub fn parse(arena: std.mem.Allocator, args: Value, target: catalog.Target) !Result {
    var parser: Parser = .{ .arena = arena, .target = target };
    const subscription = parser.subscription(args) catch |err| switch (err) {
        error.InvalidSelector => return .{ .invalid = parser.diagnostic },
        else => return err,
    };
    return .{ .ok = subscription };
}

const ParseError = error{ InvalidSelector, OutOfMemory };

const Parser = struct {
    arena: std.mem.Allocator,
    target: catalog.Target,
    diagnostic: Diagnostic = undefined,
    remaining_comparisons: usize = 1 << 20,

    fn fail(self: *Parser, diagnostic: Diagnostic) ParseError {
        self.diagnostic = diagnostic;
        return error.InvalidSelector;
    }

    fn subscription(self: *Parser, args: Value) ParseError!Subscription {
        if (args != .object) return self.fail(.{ .@"error" = .invalid_pattern, .path = "$" });
        const base = args.object.get("only") orelse try self.builtin(catalog.defaults(self.target));
        const only = try self.list("only", base);
        const include = if (args.object.get("include")) |v|
            try std.mem.concat(self.arena, Selector, &.{ only, try self.list("include", v) })
        else
            only;
        const exclude = if (args.object.get("exclude")) |v| try self.list("exclude", v) else &.{};
        const until = if (args.object.get("until")) |v| try self.list("until", v) else &.{};
        for (include) |candidate| {
            if (exclude.len == 0 or !try self.covered(candidate, exclude)) break;
        } else return self.fail(.{ .@"error" = .empty_subscription, .path = "exclude" });
        return .{ .include = include, .exclude = exclude, .until = until };
    }

    fn covered(self: *Parser, base: Selector, exclude: []const Selector) ParseError!bool {
        const fields = catalog.fields(self.target, base.event).?;
        const domain = try self.arena.alloc(Condition, fields.len);
        var used = base.conditions.len;
        @memcpy(domain[0..used], base.conditions);
        next: for (fields) |field| {
            if (!field.required or (field.kind != .boolean and field.values.len == 0)) continue;
            for (base.conditions) |condition| {
                if (std.mem.eql(u8, condition.path, field.path)) continue :next;
            }
            const count = if (field.kind == .boolean) 2 else field.values.len;
            const values = try self.arena.alloc(Scalar, count + @as(usize, @intFromBool(field.nullable)));
            if (field.kind == .boolean) {
                values[0] = .{ .boolean = false };
                values[1] = .{ .boolean = true };
            } else {
                for (field.values, 0..) |value, i| values[i] = .{ .string = value };
            }
            if (field.nullable) values[count] = .null_value;
            domain[used] = .{ .path = field.path, .alternatives = values };
            used += 1;
        }
        return self.coversDomain(.{ .event = base.event, .conditions = domain[0..used] }, exclude);
    }

    fn charge(self: *Parser, comparisons: usize) ParseError!void {
        if (comparisons > self.remaining_comparisons) return self.fail(.{ .@"error" = .pattern_too_complex, .path = "exclude" });
        self.remaining_comparisons -= comparisons;
    }

    fn coversDomain(self: *Parser, base: Selector, exclude: []const Selector) ParseError!bool {
        var split: ?*Condition = null;
        next: for (exclude) |rule| {
            try self.charge(1);
            if (!std.mem.eql(u8, rule.event, base.event)) continue;
            var partial: ?*Condition = null;
            for (rule.conditions) |filter| {
                for (base.conditions) |*condition| {
                    if (!std.mem.eql(u8, condition.path, filter.path)) continue;
                    var hits: usize = 0;
                    for (condition.alternatives) |option| {
                        try self.charge(filter.alternatives.len);
                        hits += @intFromBool(filter.accepts(option));
                    }
                    if (hits == 0) continue :next;
                    if (hits < condition.alternatives.len) partial = condition;
                    break;
                } else continue :next;
            }
            split = partial orelse return true;
        }
        const condition = split orelse return false;
        const options = condition.alternatives;
        defer condition.alternatives = options;
        for (options, 0..) |_, i| {
            condition.alternatives = options[i..][0..1];
            if (!try self.coversDomain(base, exclude)) return false;
        }
        return true;
    }

    fn builtin(self: *Parser, definition: Text) ParseError!Value {
        return std.json.parseFromSliceLeaky(Value, self.arena, definition, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
    }

    fn list(self: *Parser, name: Text, value: Value) ParseError![]const Selector {
        if (value != .array) return self.fail(.{ .@"error" = .invalid_pattern, .path = name });
        if (value.array.items.len == 0) return self.fail(.{
            .@"error" = if (std.mem.eql(u8, name, "only")) .empty_subscription else .invalid_pattern,
            .path = name,
        });
        const expanded = try self.arena.alloc([]const Selector, value.array.items.len);
        for (value.array.items, expanded, 0..) |item, *entry, i| {
            const path = try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, i });
            const members = if (item == .string and catalog.isGroup(item.string)) blk: {
                const definition = catalog.group(self.target, item.string) orelse return self.fail(.{ .@"error" = .unsupported_event, .path = path, .value = Scalar.from(item) });
                break :blk (try self.builtin(definition)).array.items;
            } else value.array.items[i..][0..1];
            const selectors = try self.arena.alloc(Selector, members.len);
            for (members, selectors) |member, *slot| slot.* = try self.selector(path, member);
            entry.* = selectors;
        }
        return std.mem.concat(self.arena, Selector, expanded);
    }

    fn selector(self: *Parser, path: Text, item: Value) ParseError!Selector {
        var event = item;
        var event_path = path;
        var pattern: ?Value = null;
        if (item == .object) {
            for (item.object.keys()) |key| {
                if (!std.mem.eql(u8, key, "event") and !std.mem.eql(u8, key, "match"))
                    return self.fail(.{ .@"error" = .unknown_field, .path = try self.child(path, key) });
            }
            event_path = try self.child(path, "event");
            event = item.object.get("event") orelse return self.fail(.{ .@"error" = .invalid_pattern, .path = event_path });
            pattern = item.object.get("match");
        }
        if (event != .string) return self.fail(.{ .@"error" = .invalid_pattern, .path = event_path });
        const fields = catalog.fields(self.target, event.string) orelse return self.fail(.{ .@"error" = .unknown_event, .path = event_path, .value = Scalar.from(event) });
        const supported = catalog.events(self.target);
        if (!catalog.supports(self.target, event.string)) return self.fail(.{ .@"error" = .unsupported_event, .path = event_path, .value = Scalar.from(event), .allowed = supported });
        const match = pattern orelse return .{ .event = event.string, .conditions = &.{} };
        const conditions = try self.arena.alloc(Condition, fields.len);
        const count = try self.object(conditions, fields, "", try self.child(path, "match"), match);
        return .{ .event = event.string, .conditions = conditions[0..count] };
    }

    fn child(self: *Parser, parent: Text, key: Text) !Text {
        return std.fmt.allocPrint(self.arena, "{s}.{s}", .{ parent, key });
    }

    fn object(self: *Parser, out: []Condition, fields: []const schema.Field, prefix: Text, path: Text, value: Value) ParseError!usize {
        if (value != .object or value.object.count() == 0) return self.fail(.{ .@"error" = .invalid_pattern, .path = path });
        var used: usize = 0;
        var it = value.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const location = try self.child(path, key);
            const unknown: Diagnostic = .{ .@"error" = .unknown_field, .path = location };
            if (key.len == 0 or std.mem.indexOfScalar(u8, key, '.') != null) return self.fail(unknown);
            const name = if (prefix.len == 0) key else try self.child(prefix, key);
            for (fields) |field| {
                if (!std.mem.startsWith(u8, field.path, name)) continue;
                if (field.path.len == name.len) {
                    out[used] = try self.leaf(field, location, entry.value_ptr);
                    used += 1;
                    break;
                }
                if (field.path[name.len] == '.') {
                    used += try self.object(out[used..], fields, name, location, entry.value_ptr.*);
                    break;
                }
            } else return self.fail(unknown);
        }
        return used;
    }

    fn leaf(self: *Parser, field: schema.Field, path: Text, value: *const Value) ParseError!Condition {
        const options: []const Value = if (value.* == .array) value.array.items else value[0..1];
        if (options.len == 0) return self.fail(.{ .@"error" = .invalid_pattern, .path = path });
        const alternatives = try self.arena.alloc(Scalar, options.len);
        for (options, 0..) |option, i| {
            const valid = switch (option) {
                .string => field.kind == .string,
                .bool => field.kind == .boolean,
                .integer => field.kind == .integer,
                .null => field.nullable,
                else => false,
            };
            if (valid and (option != .string or field.values.len == 0 or contains(field.values, option.string))) {
                alternatives[i] = Scalar.from(option).?;
                continue;
            }
            return self.fail(.{
                .@"error" = if (valid) .invalid_value else .invalid_pattern,
                .path = if (value.* == .array) try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ path, i }) else path,
                .value = Scalar.from(option),
                .allowed = field.values,
            });
        }
        return .{ .path = field.path, .alternatives = alternatives };
    }
};

fn contains(names: []const Text, name: Text) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn json(arena: std.mem.Allocator, raw: Text) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, raw, .{});
}

test "GitHub selectors validate every target default and supported event" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for (std.enums.values(catalog.Target)) |target| {
        try std.testing.expect(try parse(a, try json(a, "{}"), target) == .ok);
        for (catalog.events(target)) |event| try std.testing.expect(schema.fields(event) != null);
    }
}

test "GitHub selectors compose only, include and exclude independently of until" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const result = try parse(a, try json(a,
        \\{"only":["ci"],"include":[{"event":"check_run","match":{"check_run":{"conclusion":"skipped"}}}],
        \\"exclude":[{"event":"check_run","match":{"check_run":{"name":"lint"}}}],
        \\"until":[{"event":"check_run","match":{"action":"completed","check_run":{"conclusion":["failure","timed_out"]}}}]}
    ), .pull_request);
    const subscription = result.ok;
    const failure = try json(a,
        \\{"event":"check_run","action":"completed","check_run":{"name":"lint","conclusion":"timed_out"}}
    );
    try std.testing.expect(!subscription.selected(failure));
    try std.testing.expect(subscription.untilMatched(failure));
    try std.testing.expect(!subscription.untilMatched(try json(a,
        \\{"event":"check_run","check_run":{"conclusion":"failure"}}
    )));
    const skipped = try json(a,
        \\{"event":"check_run","action":"completed","check_run":{"conclusion":"skipped"}}
    );
    const defaults = (try parse(a, try json(a, "{}"), .pull_request)).ok;
    try std.testing.expect(!defaults.selected(skipped));
    try std.testing.expect(subscription.selected(skipped));
    try std.testing.expect(subscription.selected(try json(a,
        \\{"event":"status","state":"success"}
    )));
    const comment = try json(a,
        \\{"event":"issue_comment","action":"created","comment":{"user":{"type":"Bot"}}}
    );
    try std.testing.expect(defaults.selected(comment));
    try std.testing.expect(!subscription.selected(comment));
}

test "GitHub selectors distinguish absent fields from null and compare typed scalars" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const sub = (try parse(a, try json(a,
        \\{"only":[{"event":"pull_request","match":{"pull_request":{"merged":[null,false],"number":7,"head":{"sha":"abc"}}}}]}
    ), .pull_request)).ok;
    for ([_]Text{
        \\{"event":"pull_request","pull_request":{"number":7,"merged":null,"head":{"sha":"abc"}}}
        ,
        \\{"event":"pull_request","pull_request":{"number":7,"merged":false,"head":{"sha":"abc"}}}
        ,
    }) |payload| try std.testing.expect(sub.selected(try json(a, payload)));
    for ([_]Text{
        \\{"event":"pull_request","pull_request":{"number":7,"head":{"sha":"abc"}}}
        ,
        \\{"event":"pull_request","pull_request":{"number":"7","merged":false,"head":{"sha":"abc"}}}
        ,
        \\{"event":"pull_request","pull_request":{"number":7,"merged":false,"head":{"sha":"ABC"}}}
        ,
        \\{"event":"pull_request","pull_request":{"number":7,"merged":false,"head":null}}
        ,
    }) |payload| try std.testing.expect(!sub.selected(try json(a, payload)));
}

test "GitHub selectors reject malformed and empty subscriptions with precise paths" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const Case = struct { Text, @FieldType(Diagnostic, "error"), Text };
    for ([_]Case{
        .{ "{\"only\":[]}", .empty_subscription, "only" },
        .{ "{\"only\":[],\"include\":[\"status\"]}", .empty_subscription, "only" },
        .{ "{\"include\":[]}", .invalid_pattern, "include" },
        .{ "{\"exclude\":[]}", .invalid_pattern, "exclude" },
        .{ "{\"until\":[]}", .invalid_pattern, "until" },
        .{ "{\"only\":[\"ci\"],\"exclude\":[\"ci\"]}", .empty_subscription, "exclude" },
        .{ "{\"include\":null}", .invalid_pattern, "include" },
        .{ "{\"until\":[\"unknown\"]}", .unknown_event, "until[0]" },
        .{ "{\"exclude\":[\"push\"]}", .unsupported_event, "exclude[0]" },
        .{ "{\"only\":[{}]}", .invalid_pattern, "only[0].event" },
        .{
            \\{"only":[{"event":"check_run","action":"completed"}]}
            ,
            .unknown_field,
            "only[0].action",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"check_run.id":1}}]}
            ,
            .unknown_field,
            "only[0].match.check_run.id",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"check_run":{}}}]}
            ,
            .invalid_pattern,
            "only[0].match.check_run",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"check_run":{"id":[1,[2]]}}}]}
            ,
            .invalid_pattern,
            "only[0].match.check_run.id[1]",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"check_run":{"id":null}}}]}
            ,
            .invalid_pattern,
            "only[0].match.check_run.id",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"check_run":{"conclusion":["success","failed"]}}}]}
            ,
            .invalid_value,
            "only[0].match.check_run.conclusion[1]",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"action":[]}}]}
            ,
            .invalid_pattern,
            "only[0].match.action",
        },
        .{
            \\{"only":[{"event":"check_run","match":{"action":["created","completed"]}}],
            \\"exclude":[{"event":"check_run","match":{"action":"created"}},{"event":"check_run","match":{"action":"completed"}}]}
            ,
            .empty_subscription,
            "exclude",
        },
    }) |case| {
        const result = try parse(a, try json(a, case[0]), .pull_request);
        try std.testing.expectEqual(case[1], result.invalid.@"error");
        try std.testing.expectEqualStrings(case[2], result.invalid.path);
    }
}

test "GitHub selectors expose a rejected enum and its valid replacements" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const result = try parse(a, try json(a,
        \\{"only":[{"event":"status","match":{"state":"failed"}}]}
    ), .commit);
    const diagnostic = try json(a, try std.json.Stringify.valueAlloc(a, result.invalid, .{}));
    try std.testing.expectEqualStrings("failed", diagnostic.object.get("value").?.string);
    try std.testing.expectEqualStrings("invalid_value", diagnostic.object.get("error").?.string);
    for (diagnostic.object.get("allowed").?.array.items) |allowed| {
        if (std.mem.eql(u8, allowed.string, "failure")) return;
    }
    return error.MissingFailure;
}

test "GitHub selectors choose distinct CI defaults for PRs and direct execution watches" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const args = try json(a, "{}");
    const pr = (try parse(a, args, .pull_request)).ok;
    const workflow = (try parse(a, args, .workflow)).ok;
    const run = (try parse(a, args, .workflow_run)).ok;
    const check = (try parse(a, args, .check_run)).ok;
    const started = try json(a,
        \\{"event":"check_run","check_run":{"status":"in_progress"}}
    );
    const job_failed = try json(a,
        \\{"event":"workflow_job","action":"completed","workflow_job":{"conclusion":"failure"}}
    );
    const succeeded = try json(a,
        \\{"event":"workflow_run","action":"completed","workflow_run":{"conclusion":"success"}}
    );
    try std.testing.expect(check.selected(started));
    try std.testing.expect(!pr.selected(started));
    try std.testing.expect(!pr.selected(succeeded));
    try std.testing.expect(!pr.selected(job_failed));
    try std.testing.expect(workflow.selected(succeeded));
    try std.testing.expect(!workflow.selected(job_failed));
    try std.testing.expect(run.selected(job_failed));
}

test "GitHub selectors request sources for expanded includes and independent until rules" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const sub = (try parse(a, try json(a,
        \\{"only":["ci"],"include":["issue_comment"],"exclude":["status","reaction"],"until":[{"event":"pull_request_review","match":{"action":"submitted"}}]}
    ), .pull_request)).ok;
    for ([_]Text{ "check_run", "status", "issue_comment", "pull_request_review" }) |event| try std.testing.expect(sub.observes(event));
    for ([_]Text{ "ci", "reaction", "pull_request", "workflow_job" }) |event| try std.testing.expect(!sub.observes(event));
    const ci = try json(a, "{\"only\":[\"ci\"]}");
    for ([_]catalog.Target{ .issue, .comment, .review_comment, .repository, .branch }) |target| {
        try std.testing.expect(catalog.group(target, "ci") == null);
        const result = try parse(a, ci, target);
        try std.testing.expectEqual(.unsupported_event, result.invalid.@"error");
    }
}

test "GitHub selectors expand until groups independently of delivered events" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const args = try json(a,
        \\{"only":["issue_comment"],"exclude":["ci"],"until":["ci"]}
    );
    const sub = (try parse(a, args, .pull_request)).ok;
    try std.testing.expect(sub.observes("check_run"));
    try std.testing.expect(sub.observes("status"));
    const failure = try json(a,
        \\{"event":"check_run","action":"completed","check_run":{"conclusion":"failure"}}
    );
    try std.testing.expect(sub.untilMatched(failure));
    try std.testing.expect(!sub.selected(failure));
    try std.testing.expect(!sub.untilMatched(try json(a,
        \\{"event":"check_run","action":"completed","check_run":{"conclusion":"skipped"}}
    )));
    try std.testing.expect(sub.untilMatched(try json(a,
        \\{"event":"status","state":"success"}
    )));
    const unsupported = try parse(a, try json(a, "{\"until\":[\"ci\"]}"), .issue);
    try std.testing.expectEqual(.unsupported_event, unsupported.invalid.@"error");
    try std.testing.expectEqualStrings("until[0]", unsupported.invalid.path);
}

test "GitHub selectors reject exhaustive exclusions over unrestricted required fields" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_]struct { catalog.Target, Text }{
        .{
            .commit,
            \\{"only":["status"],"exclude":[{"event":"status","match":{"state":["error","failure","pending","success"]}}]}
        },
        .{
            .commit,
            \\{"only":["status"],"exclude":[{"event":"status","match":{"state":["success","pending"]}},{"event":"status","match":{"state":["error","failure"]}}]}
        },
        .{
            .branch,
            \\{"only":["push"],"exclude":[{"event":"push","match":{"deleted":true}},{"event":"push","match":{"deleted":false}}]}
        },
    }) |case| {
        const result = try parse(a, try json(a, case[1]), case[0]);
        try std.testing.expectEqual(.empty_subscription, result.invalid.@"error");
    }
    const partial = (try parse(a, try json(a,
        \\{"only":["status"],"exclude":[{"event":"status","match":{"state":["failure","pending","success"]}}]}
    ), .commit)).ok;
    try std.testing.expect(partial.selected(try json(a,
        \\{"event":"status","state":"error"}
    )));
}

test "GitHub selectors keep missing optional fields and nullable outcomes distinct" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const optional = (try parse(a, try json(a,
        \\{"only":["pull_request"],"exclude":[{"event":"pull_request","match":{"pull_request":{"merged":[true,false,null]}}}]}
    ), .pull_request)).ok;
    try std.testing.expect(optional.selected(try json(a,
        \\{"event":"pull_request","pull_request":{}}
    )));
    try std.testing.expect(!optional.selected(try json(a,
        \\{"event":"pull_request","pull_request":{"merged":null}}
    )));
    const required =
        \\{"only":["check_run"],"exclude":[{"event":"check_run","match":{"check_run":{"conclusion":["action_required","cancelled","failure","neutral","pending","skipped","stale","startup_failure","success","timed_out","waiting"
    ;
    const partial = (try parse(a, try json(a, required ++ "]}}}]}"), .check_run)).ok;
    try std.testing.expect(partial.selected(try json(a,
        \\{"event":"check_run","check_run":{"conclusion":null}}
    )));
    const all = try parse(a, try json(a, required ++ ",null]}}}]}"), .check_run);
    try std.testing.expectEqual(.empty_subscription, all.invalid.@"error");
}

test "GitHub selectors bound exclusion work separately from enum validation" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var ids: [1025]u16 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i);
    const rule = .{ .event = "check_run", .match = .{ .check_run = .{ .id = &ids } } };
    const args = try json(a, try std.json.Stringify.valueAlloc(a, .{ .only = .{rule}, .exclude = .{rule} }, .{}));
    const result = try parse(a, args, .check_run);
    try std.testing.expectEqual(.pattern_too_complex, result.invalid.@"error");
    try std.testing.expectEqualStrings("exclude", result.invalid.path);
}

test "GitHub selectors limit merge queue actions to direct pull requests" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    inline for (.{ "enqueued", "dequeued" }) |name| {
        const args = try json(a, "{\"until\":[{\"event\":\"pull_request\",\"match\":{\"action\":\"" ++ name ++ "\"}}]}");
        try std.testing.expect((try parse(a, args, .pull_request)) == .ok);
        const rejected = (try parse(a, args, .repository)).invalid;
        try std.testing.expect(rejected.@"error" == .invalid_value);
        try std.testing.expect(!contains(rejected.allowed, name));
    }
}
