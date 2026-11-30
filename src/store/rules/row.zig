const std = @import("std");
const rule = @import("rule.zig");
const evaluator = @import("eval.zig");

pub inline fn accepts(comptime rule_value: anytype, comptime bound: []const []const u8, values: anytype) bool {
    const names = comptime reads(rule_value);
    var row: [names.len]evaluator.Value = undefined;
    inline for (names, 0..) |name, at| {
        const position = comptime positionOf(bound, name) orelse return true;
        row[at] = switch (values[position] orelse return true) {
            .null => .null,
            .int => |number| .{ .int = number },
            .octets => |bytes| .{ .text = bytes },
        };
    }
    const answer = evaluator.eval(&rule_value, evaluator.Scope.ofRow(.{}, "", names, &row)) catch return false;
    return answer != .int or answer.int != 0;
}

fn positionOf(comptime bound: []const []const u8, comptime name: []const u8) ?usize {
    for (bound, 0..) |candidate, at| if (std.mem.eql(u8, candidate, name)) return at;
    return null;
}

fn reads(comptime expr: anytype) []const []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var names: []const []const u8 = &.{};
        collect(expr, &names);
        return names;
    }
}

fn collect(comptime expr: anytype, comptime names: *[]const []const u8) void {
    switch (expr) {
        .col => |c| {
            if (c.alias.len != 0) @compileError("rule: " ++ c.alias ++ "." ++ c.name ++ " is not a column of the checked row");
            for (names.*) |seen| if (std.mem.eql(u8, seen, c.name)) return;
            names.* = names.* ++ &[_][]const u8{c.name};
        },
        .int, .text, .null_value => {},
        .param => @compileError("rule: a CHECK rule reads the checked row, not a statement's parameters"),
        .cmp => |c| {
            collect(c.left.*, names);
            collect(c.right.*, names);
        },
        .is_null, .is_not_null, .not, .group => |inner| collect(inner.*, names),
        .all, .any, .coalesce => |parts| for (parts) |part| collect(part, names),
        .case => |c| {
            for (c.arms) |arm| {
                collect(arm.when, names);
                collect(arm.then, names);
            }
            if (c.otherwise) |otherwise| collect(otherwise.*, names);
        },
        .one_of => |s| collect(s.value.*, names),
        .between => |b| {
            collect(b.value.*, names);
            collect(b.low.*, names);
            collect(b.high.*, names);
        },
        .in_list => |l| {
            collect(l.value.*, names);
            for (l.items) |item| collect(item, names);
        },
        .call => |c| for (c.args) |arg| collect(arg, names),
        .exists, .count, .scalar => @compileError("rule: a subquery reads other rows, not one checked row"),
    }
}
