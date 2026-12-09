const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Bodies = @import("Bodies.zig");
const Circle = @import("Circle.zig");
const Diagnostic = @import("Diagnostic.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");
const TestCode = @import("TestCode.zig");
const ItemId = Items.ItemId;
const NodeId = Sources.NodeId;

pub const most_decisions = 10;

const system = [_][]const u8{ "std.posix", "std.os", "std.c", "std.process", "std.Thread", "std.net", "std.time", "std.fs", "std.Io" };

const values = [_][]const u8{
    "std.Io.Writer",               "std.Io.Reader",               "std.Io.Timestamp",          "std.Io.Clock.Timestamp",
    "std.Io.Duration",             "std.Io.Limit",                "std.Io.Dir.max_path_bytes", "std.Io.net.HostName.max_len",
    "std.Io.net.Ip4Address.parse", "std.Io.net.Ip6Address.parse", "std.fs.path",               "std.posix.PATH_MAX",
    "std.time.ns_per_",            "std.time.us_per_",            "std.time.ms_per_",          "std.time.s_per_",
    "std.time.epoch",
};

const Reason = union(enum) { names: []const u8, calls: ItemId };

pub fn check(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, scope: ?NodeId) Allocator.Error![]const Diagnostic.Diagnostic {
    const bodies = try Bodies.collect(arena, sources, items);
    const reasons = try doesIo(arena, sources, items, refs);
    const test_functions = try TestCode.functions(arena, sources, items);
    const helpers = try foldedHelpers(arena, sources, items, refs, reasons, test_functions);
    const own = try arena.alloc(usize, items.list.len);
    for (items.list, own, 0..) |item, *slot, index| {
        slot.* = if (reasons[index] == null) 0 else decisions(&sources.files[@backingInt(item.file)].ast, bodies.nodes[index]);
    }
    var found: std.ArrayList(Diagnostic.Diagnostic) = .empty;
    for (items.list, reasons, 0..) |item, reason, index| {
        const why = reason orelse continue;
        if (test_functions[index]) continue;
        if (helpers.into[index] != null) continue;
        if (scope) |within| if (!sources.isWithin(item.home, within)) continue;
        var folded: std.ArrayList(ItemId) = .empty;
        const count = try total(arena, &helpers, own, @fromBackingInt(@intCast(index)), &folded);
        if (count <= most_decisions) continue;
        try found.append(arena, try diagnostic(arena, sources, items, @fromBackingInt(@intCast(index)), count, why, folded.items));
    }
    return found.items;
}

const Helpers = struct {
    into: []?ItemId,
    of: []std.ArrayList(ItemId),
};

fn foldedHelpers(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, reasons: []const ?Reason, test_functions: []const bool) Allocator.Error!Helpers {
    const Caller = union(enum) { none, one: ItemId, many };
    const callers = try arena.alloc(Caller, items.list.len);
    @memset(callers, .none);
    for (refs) |reference| {
        const holder = @backingInt(reference.holder);
        const callee = @backingInt(reference.item);
        if (holder == callee or test_functions[holder]) continue;
        if (items.get(reference.holder).kind != .function or !calls(sources, reference) or dispatches(sources, reference)) {
            callers[callee] = .many;
            continue;
        }
        callers[callee] = switch (callers[callee]) {
            .none => .{ .one = reference.holder },
            .one => |first| if (first == reference.holder) .{ .one = first } else .many,
            .many => .many,
        };
    }
    const helpers: Helpers = .{ .into = try arena.alloc(?ItemId, items.list.len), .of = try arena.alloc(std.ArrayList(ItemId), items.list.len) };
    @memset(helpers.of, .empty);
    for (callers, reasons, 0..) |caller, reason, index| {
        helpers.into[index] = null;
        if (reason == null or test_functions[index]) continue;
        const only = switch (caller) {
            .one => |holder| holder,
            .none, .many => continue,
        };
        if (items.get(only).file != items.list[index].file) continue;
        helpers.into[index] = only;
    }
    breakCycles(helpers.into);
    for (helpers.into, 0..) |into, index| {
        const caller = into orelse continue;
        try helpers.of[@backingInt(caller)].append(arena, @fromBackingInt(@intCast(index)));
    }
    return helpers;
}

fn breakCycles(into: []?ItemId) void {
    for (into, 0..) |_, start| {
        var at: usize = start;
        var steps: usize = 0;
        var lowest: usize = start;
        while (into[at]) |next| : (steps += 1) {
            if (steps > into.len) break;
            at = @backingInt(next);
            lowest = @min(lowest, at);
            if (at == start) {
                into[lowest] = null;
                break;
            }
        }
    }
}

fn total(arena: Allocator, helpers: *const Helpers, own: []const usize, function: ItemId, folded: *std.ArrayList(ItemId)) Allocator.Error!usize {
    var count = own[@backingInt(function)];
    for (helpers.of[@backingInt(function)].items) |helper| {
        if (std.mem.indexOfScalar(ItemId, folded.items, helper) != null) continue;
        try folded.append(arena, helper);
        count += try total(arena, helpers, own, helper, folded);
    }
    return count;
}

fn doesIo(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference) Allocator.Error![]?Reason {
    const reasons = try arena.alloc(?Reason, items.list.len);
    for (items.list, reasons) |item, *slot| {
        slot.* = null;
        if (item.kind != .function) continue;
        const ast = &sources.files[@backingInt(item.file)].ast;
        if (namesIo(ast, item.decl, bindsC(ast, items, item.file))) |what| slot.* = .{ .names = what };
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (refs) |reference| {
            if (reasons[@backingInt(reference.holder)] != null) continue;
            if (items.get(reference.holder).kind != .function) continue;
            if (reasons[@backingInt(reference.item)] == null) continue;
            if (!calls(sources, reference)) continue;
            reasons[@backingInt(reference.holder)] = .{ .calls = reference.item };
            changed = true;
        }
    }
    return reasons;
}

fn calls(sources: *const Sources, reference: References.Reference) bool {
    const ast = &sources.files[@backingInt(reference.file)].ast;
    const at = reference.token;
    if (at + 1 < ast.tokens.len and ast.tokenTag(at + 1) == .l_paren) return true;
    return at >= 5 and ast.tokenTag(at - 1) == .comma and ast.tokenTag(at - 3) == .period and
        ast.tokenTag(at - 4) == .l_paren and ast.tokenTag(at - 5) == .builtin and std.mem.eql(u8, ast.tokenSlice(at - 5), "@call");
}

fn dispatches(sources: *const Sources, reference: References.Reference) bool {
    const ast = &sources.files[@backingInt(reference.file)].ast;
    var at = reference.token;
    while (at > 0) {
        at -= 1;
        switch (ast.tokenTag(at)) {
            .identifier, .period, .keyword_try, .keyword_return, .pipe, .asterisk => {},
            .equal_angle_bracket_right => return true,
            else => return false,
        }
    }
    return false;
}

fn bindsC(ast: *const Ast, items: *const Items.Items, file: Sources.FileId) bool {
    const found = Items.lookup(items, items.files[@backingInt(file)], "c") orelse return false;
    const decl = ast.fullVarDecl(items.get(found).decl) orelse return false;
    const init = decl.ast.init_node.unwrap() orelse return false;
    return std.mem.indexOf(u8, ast.getNodeSource(init), ".zig\"") == null;
}

pub fn namesIo(ast: *const Ast, decl: Ast.Node.Index, binds_c: bool) ?[]const u8 {
    const last = ast.lastToken(decl);
    var token = ast.firstToken(decl);
    while (token <= last) : (token += 1) {
        if (ast.tokenTag(token) != .identifier) continue;
        const text = ast.tokenSlice(token);
        if (std.mem.eql(u8, text, "io")) return "io";
        if (token > 0 and ast.tokenTag(token - 1) == .period) continue;
        if (binds_c and std.mem.eql(u8, text, "c") and token + 3 <= last and ast.tokenTag(token + 1) == .period and ast.tokenTag(token + 3) == .l_paren) return "a C function";
        if (!std.mem.eql(u8, text, "std")) continue;
        var buffer: [128]u8 = undefined;
        const path = dotted(ast, token, last, &buffer);
        if (startsWithAny(&values, path)) continue;
        for (system) |namespace| {
            if (std.mem.startsWith(u8, path, namespace) and (path.len == namespace.len or path[namespace.len] == '.')) return namespace;
        }
    }
    return null;
}

fn dotted(ast: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex, buffer: []u8) []const u8 {
    var len: usize = 0;
    var at = token;
    while (true) {
        const part = ast.tokenSlice(at);
        if (len + part.len + 1 > buffer.len) break;
        if (len > 0) {
            buffer[len] = '.';
            len += 1;
        }
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
        if (at + 2 > last or ast.tokenTag(at + 1) != .period or ast.tokenTag(at + 2) != .identifier) break;
        at += 2;
    }
    return buffer[0..len];
}

fn startsWithAny(list: []const []const u8, text: []const u8) bool {
    for (list) |entry| if (std.mem.startsWith(u8, text, entry)) return true;
    return false;
}

pub fn decisions(ast: *const Ast, nodes: []const Ast.Node.Index) usize {
    var count: usize = 0;
    for (nodes) |node| {
        count += switch (ast.nodeTag(node)) {
            .if_simple, .@"if", .while_simple, .while_cont, .@"while", .@"switch", .switch_comma, .bool_and, .bool_or => 1,
            .@"orelse" => @intFromBool(!isUnreachable(ast, ast.nodeData(node).node_and_node[1])),
            .@"catch" => @intFromBool(!passesOn(ast, node) and !namesFact(ast, ast.nodeData(node).node_and_node[1])),
            else => 0,
        };
    }
    return count;
}

fn isUnreachable(ast: *const Ast, node: Ast.Node.Index) bool {
    return ast.nodeTag(node) == .unreachable_literal;
}

fn namesFact(ast: *const Ast, handler: Ast.Node.Index) bool {
    return ast.nodeTag(handler) == .enum_literal;
}

fn passesOn(ast: *const Ast, node: Ast.Node.Index) bool {
    const handler = ast.nodeData(node).node_and_node[1];
    if (isUnreachable(ast, handler)) return true;
    if (ast.nodeTag(handler) != .@"return") return false;
    const operand = ast.nodeData(handler).opt_node.unwrap() orelse return false;
    if (ast.nodeTag(operand) != .identifier) return false;
    const pipe = ast.nodeMainToken(node) + 1;
    if (ast.tokenTag(pipe) != .pipe) return false;
    return std.mem.eql(u8, ast.tokenSlice(pipe + 1), ast.tokenSlice(ast.nodeMainToken(operand)));
}

fn diagnostic(arena: Allocator, sources: *const Sources, items: *const Items.Items, function: ItemId, count: usize, why: Reason, folded: []const ItemId) Allocator.Error!Diagnostic.Diagnostic {
    const item = items.get(function);
    const file = &sources.files[@backingInt(item.file)];
    const name = try Circle.itemName(arena, items, function);
    const at = sources.locate(item.file, file.ast.firstToken(item.decl));
    const reason = switch (why) {
        .names => |what| try std.fmt.allocPrint(arena, "it does I/O through `{s}`", .{what}),
        .calls => |callee| try std.fmt.allocPrint(arena, "it reaches I/O through `{s}.{s}`", .{ Circle.moduleLabel(sources, items.get(callee).home), try Circle.itemName(arena, items, callee) }),
    };
    const notes = try arena.alloc([]const u8, @as(usize, 1) + @intFromBool(folded.len != 0));
    notes[0] = reason;
    if (folded.len != 0) {
        var names: std.Io.Writer.Allocating = .init(arena);
        names.writer.writeAll("its count includes the I/O helpers only it calls:") catch return error.OutOfMemory;
        for (folded) |helper| names.writer.print(" `{s}`", .{try Circle.itemName(arena, items, helper)}) catch return error.OutOfMemory;
        notes[1] = names.written();
    }
    return .{
        .lint = .@"shell-decision",
        .key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ Circle.moduleLabel(sources, item.home), name }),
        .message = try std.fmt.allocPrint(arena, "`{s}` does I/O and makes {d} decisions; a function that does I/O, with the I/O helpers only it calls, makes at most {d}", .{ name, count, most_decisions }),
        .location = .{ .file = file.path, .line = at.line, .column = at.column },
        .notes = notes,
        .picture = .{ .lists = .{ .shown = 0, .hidden = 0, .lists = &.{} } },
        .measure = count,
    };
}
