//! `shell-decision`: a function that does I/O and also makes many decisions.
//!
//! Functional core, imperative shell: the code that touches the world (files, sockets, the Store,
//! threads, the clock) should have few paths, so a handful of integration tests cover it, and the
//! decisions belong in pure functions that take values and return values. A function does I/O
//! when it names an `io` value, a `std` namespace that reaches the operating system, or a C
//! function, or when it calls or names a first-party function that does. Its decisions are its `if`s,
//! `while`s, `switch`es, `orelse`s, `catch`es, `and`s and `or`s. A `switch` counts once, since it
//! carries out a decision its operand already holds. `try`, `catch unreachable`, `orelse
//! unreachable` and a `catch |e| return e` that passes the error on unchanged decide nothing. Nor
//! does a `catch` whose handler is only an enum literal, such as `read() catch .unreadable`: it
//! names the failure as a fact for a core to judge, which is the shell's job, since an error cannot
//! reach a core as a value any other way. A handler of `null`, `false`, `0` or a string still
//! counts: it stands in a value the success path can give, so the shell picks the fallback.
//! A handler, a `catch` or the `else |err|` arm of an `if`, also decides nothing when every outcome
//! passes the captured error on or names one and the same enum literal (`if (err ==
//! error.OutOfMemory) return err else .unreadable`); one that picks between two facts still counts,
//! since that choice is a core's. An `if (comptime ...)` and a `while (true)` decide nothing either:
//! the build decides the first, and the second only repeats, leaving its exits to the `if`s and
//! `switch`es that take them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Bodies = @import("Bodies.zig");
const Circle = @import("Circle.zig");
const Diagnostic = @import("Diagnostic.zig");
const Items = @import("Items.zig");
const ItemSyntax = @import("ItemSyntax.zig");
const Names = @import("Names.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");
const ItemId = Items.ItemId;
const NodeId = Sources.NodeId;

/// The most decisions a function that does I/O may make.
pub const most_decisions = 10;

/// `std` namespaces that reach the operating system.
const system = [_][]const u8{ "std.posix", "std.os", "std.c", "std.process", "std.Thread", "std.net", "std.time", "std.fs", "std.Io" };

/// Plain values inside those namespaces, which cores may use too (src/core_boundary.zig).
const values = [_][]const u8{
    "std.Io.Writer",               "std.Io.Reader",               "std.Io.Timestamp",          "std.Io.Clock.Timestamp",
    "std.Io.Duration",             "std.Io.Limit",                "std.Io.Dir.max_path_bytes", "std.Io.net.HostName.max_len",
    "std.Io.net.Ip4Address.parse", "std.Io.net.Ip6Address.parse", "std.fs.path",               "std.posix.PATH_MAX",
    "std.time.ns_per_",            "std.time.us_per_",            "std.time.ms_per_",          "std.time.s_per_",
    "std.time.epoch",
};

/// Why a function counts as doing I/O: what it names itself, or the first-party function it calls.
const Reason = union(enum) { names: []const u8, calls: ItemId };

pub fn check(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, test_functions: []const bool, scope: ?NodeId) Allocator.Error![]const Diagnostic.Diagnostic {
    const bodies = try Bodies.collect(arena, sources, items);
    const reasons = try doesIo(arena, sources, items, refs);
    const helpers = try foldedHelpers(arena, sources, items, refs, reasons, test_functions);
    const own = try arena.alloc(usize, items.list.len);
    for (own, 0..) |*slot, index| {
        slot.* = if (reasons[index] == null) 0 else try decisions(arena, try .of(arena, sources, items, @fromBackingInt(@intCast(index))), bodies.nodes[index]);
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

/// Each I/O function's single-use I/O helpers: a function that does I/O and that exactly one other
/// production function in its own file calls (and so does I/O too) is part of that caller. Splitting a shell into
/// helpers only it calls moves no decision out of the shell, so the helpers' decisions count as the
/// caller's, and a helper is not reported on its own.
const Helpers = struct {
    /// The caller a function folds into, or null when it stands on its own.
    into: []?ItemId,
    /// The helpers that fold into each function.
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
        // A function named as a value (a handler table, a callback) or handed a case by a dispatch is an
        // operation of its own, whoever else calls it.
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

/// Helpers that only call each other, with no caller outside the circle, would all fold away and none
/// be reported: the circle's lowest function stands on its own and the others fold into it.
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

/// A function's decisions with those of every helper folded into it, listing the helpers in `folded`.
fn total(arena: Allocator, helpers: *const Helpers, own: []const usize, function: ItemId, folded: *std.ArrayList(ItemId)) Allocator.Error!usize {
    var count = own[@backingInt(function)];
    for (helpers.of[@backingInt(function)].items) |helper| {
        if (std.mem.indexOfScalar(ItemId, folded.items, helper) != null) continue;
        try folded.append(arena, helper);
        count += try total(arena, helpers, own, helper, folded);
    }
    return count;
}

/// Each function's reason for doing I/O, or null when it does none that this tool can see.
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

/// Whether `reference` calls its function: naming a function as a value (a widget's handler, a
/// callback) does not run it, so it carries no I/O to the function that names it.
fn calls(sources: *const Sources, reference: References.Reference) bool {
    const ast = &sources.files[@backingInt(reference.file)].ast;
    const at = reference.token;
    if (at + 1 < ast.tokens.len and ast.tokenTag(at + 1) == .l_paren) return true;
    // `@call(.modifier, f, args)` calls `f` too.
    return at >= 5 and ast.tokenTag(at - 1) == .comma and ast.tokenTag(at - 3) == .period and
        ast.tokenTag(at - 4) == .l_paren and ast.tokenTag(at - 5) == .builtin and std.mem.eql(u8, ast.tokenSlice(at - 5), "@call");
}

/// Whether `reference` is the whole of a switch prong (`.tag => |x| try handler(...)`): a dispatch hands
/// each case to its own handler, which stands on its own rather than folding into the dispatcher.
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

/// Whether the file declares `c` as something other than a Zig file: a translated C module.
fn bindsC(ast: *const Ast, items: *const Items.Items, file: Sources.FileId) bool {
    const found = Items.lookup(items, items.files[@backingInt(file)], "c") orelse return false;
    const decl = ast.fullVarDecl(items.get(found).decl) orelse return false;
    const init = decl.ast.init_node.unwrap() orelse return false;
    return std.mem.indexOf(u8, ast.getNodeSource(init), ".zig\"") == null;
}

/// The first thing in `decl`'s text that does I/O: an `io` value, a `std` namespace that reaches
/// the operating system, a non-value `std.Io` declaration, or, when the file binds `c` to a
/// translated C module, a call to a C function (`c.name(`).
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

/// The dotted name that starts at `token`, such as `std.Io.Dir.cwd`, cut to fit `buffer`.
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

/// The decisions among a function's body nodes.
pub fn decisions(arena: Allocator, function: Function, nodes: []const Ast.Node.Index) Allocator.Error!usize {
    const ast = function.ast;
    // Subtrees that decide nothing: a comptime condition and a handler that only passes on or names a fact.
    var free: std.ArrayList(Ast.Node.Index) = .empty;
    for (nodes) |node| if (freeRegion(function, node)) |region| try free.append(arena, region);
    const repeats = try repeatedHandlers(arena, function, nodes, free.items);
    try free.appendSlice(arena, repeats.handlers);
    var count: usize = 0;
    for (nodes) |node| {
        if (insideAny(ast, node, free.items)) continue;
        count += switch (ast.nodeTag(node)) {
            .if_simple, .@"if", .@"switch", .switch_comma, .bool_and, .bool_or => @intFromBool(freeRegion(function, node) == null),
            .while_simple, .while_cont, .@"while" => @intFromBool(!forever(ast, node)),
            .@"orelse" => @intFromBool(!isUnreachable(ast, ast.nodeData(node).node_and_node[1])),
            .@"catch" => @intFromBool(!passesOn(ast, node) and freeRegion(function, node) == null and std.mem.indexOfScalar(Ast.Node.Index, repeats.catches, node) == null),
            else => 0,
        };
    }
    return count;
}

pub const Function = struct {
    ast: *const Ast,
    items: *const Items.Items,
    sources: *const Sources,
    item: ItemId,
    comptime_params: []const []const u8,

    pub fn of(arena: Allocator, sources: *const Sources, items: *const Items.Items, item: ItemId) Allocator.Error!Function {
        const ast = &sources.files[@backingInt(items.get(item).file)].ast;
        var names: std.ArrayList([]const u8) = .empty;
        var buffer: [1]Ast.Node.Index = undefined;
        if (ast.fullFnProto(&buffer, ItemSyntax.protoNode(ast, items.get(item).decl))) |proto| {
            var params = proto.iterate(ast);
            while (params.next()) |param| {
                const name = param.name_token orelse continue;
                const marked = if (param.comptime_noalias) |token| ast.tokenTag(token) == .keyword_comptime else false;
                const typed = if (param.type_expr) |type_node| isIdentifier(ast, type_node, "type") else false;
                if (marked or typed) try names.append(arena, ast.tokenSlice(name));
            }
        }
        return .{ .ast = ast, .items = items, .sources = sources, .item = item, .comptime_params = names.items };
    }

    fn isComptimeParam(self: Function, name: []const u8) bool {
        for (self.comptime_params) |param| if (std.mem.eql(u8, param, name)) return true;
        return false;
    }

    fn namesContainer(self: Function, node: Ast.Node.Index) bool {
        const scope = self.items.get(self.item).parent orelse self.item;
        const found = Names.resolvePath(self.items, self.sources, scope, self.items.get(self.item).file, node) orelse return false;
        return switch (self.items.get(found).kind) {
            .type, .namespace => true,
            else => false,
        };
    }

    fn decidedByBuild(self: Function, node: Ast.Node.Index) bool {
        const ast = self.ast;
        return switch (ast.nodeTag(node)) {
            .number_literal, .string_literal, .char_literal, .enum_literal, .error_value, .@"comptime" => true,
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .optional_type, .array_type, .array_type_sentinel => true,
            .identifier => {
                const name = ast.tokenSlice(ast.nodeMainToken(node));
                if (std.mem.eql(u8, name, "undefined")) return false;
                return self.isComptimeParam(name) or std.zig.primitives.isPrimitive(name) or self.namesContainer(node);
            },
            .field_access => {
                if (self.namesContainer(node)) return true;
                const base = ast.nodeData(node).node_and_token[0];
                return !self.namesContainer(base) and self.decidedByBuild(base);
            },
            .equal_equal, .bang_equal, .bool_and, .bool_or => {
                const sides = ast.nodeData(node).node_and_node;
                return self.decidedByBuild(sides[0]) and self.decidedByBuild(sides[1]);
            },
            .bool_not => self.decidedByBuild(ast.nodeData(node).node),
            .grouped_expression => self.decidedByBuild(ast.nodeData(node).node_and_token[0]),
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const name = ast.tokenSlice(ast.nodeMainToken(node));
                if (!std.mem.eql(u8, name, "@typeInfo") and !std.mem.eql(u8, name, "@hasDecl") and !std.mem.eql(u8, name, "@hasField")) return false;
                var buffer: [2]Ast.Node.Index = undefined;
                for (ast.builtinCallParams(&buffer, node).?) |param| if (!self.decidedByBuild(param)) return false;
                return true;
            },
            else => false,
        };
    }
};

fn isIdentifier(ast: *const Ast, node: Ast.Node.Index, name: []const u8) bool {
    return ast.nodeTag(node) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), name);
}

const Repeats = struct { catches: []const Ast.Node.Index, handlers: []const Ast.Node.Index };

fn repeatedHandlers(arena: Allocator, function: Function, nodes: []const Ast.Node.Index, free: []const Ast.Node.Index) Allocator.Error!Repeats {
    const ast = function.ast;
    var counted: std.ArrayList(Ast.Node.Index) = .empty;
    for (nodes) |node| {
        if (ast.nodeTag(node) != .@"catch" or passesOn(ast, node) or freeRegion(function, node) != null) continue;
        if (insideAny(ast, node, free) or classifies(ast, node)) continue;
        try counted.append(arena, node);
    }
    std.mem.sort(Ast.Node.Index, counted.items, ast, catchBefore);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var catches: std.ArrayList(Ast.Node.Index) = .empty;
    var handlers: std.ArrayList(Ast.Node.Index) = .empty;
    for (counted.items) |node| {
        if (insideAny(ast, node, handlers.items)) continue;
        const handler = ast.nodeData(node).node_and_node[1];
        var text: std.Io.Writer.Allocating = .init(arena);
        var token = ast.nodeMainToken(node) + 1;
        while (token <= ast.lastToken(handler)) : (token += 1) {
            text.writer.writeAll(ast.tokenSlice(token)) catch return error.OutOfMemory;
            text.writer.writeByte(' ') catch return error.OutOfMemory;
        }
        const entry = try seen.getOrPut(arena, text.written());
        if (!entry.found_existing) continue;
        try catches.append(arena, node);
        try handlers.append(arena, handler);
    }
    return .{ .catches = catches.items, .handlers = handlers.items };
}

fn catchBefore(ast: *const Ast, a: Ast.Node.Index, b: Ast.Node.Index) bool {
    return ast.nodeMainToken(a) < ast.nodeMainToken(b);
}

fn classifies(ast: *const Ast, node: Ast.Node.Index) bool {
    const pipe = ast.nodeMainToken(node) + 1;
    if (ast.tokenTag(pipe) != .pipe) return false;
    const capture = ast.tokenSlice(pipe + 1);
    const last = ast.lastToken(ast.nodeData(node).node_and_node[1]);
    var token = pipe + 3;
    while (token + 1 <= last) : (token += 1) {
        if (ast.tokenTag(token) != .keyword_switch and ast.tokenTag(token) != .keyword_if) continue;
        if (ast.tokenTag(token + 1) != .l_paren) continue;
        var depth: usize = 0;
        var inner = token + 1;
        while (inner <= last) : (inner += 1) {
            switch (ast.tokenTag(inner)) {
                .l_paren => depth += 1,
                .r_paren => {
                    depth -= 1;
                    if (depth == 0) break;
                },
                .identifier => if (std.mem.eql(u8, ast.tokenSlice(inner), capture)) return true,
                else => {},
            }
        }
    }
    return false;
}

/// The subtree under `node` that decides nothing, when `node` is an `if (comptime ...)` (its condition), an
/// `if` whose `else |err|` arm only passes on or names one fact (that arm), or such a `catch` (its handler).
fn freeRegion(function: Function, node: Ast.Node.Index) ?Ast.Node.Index {
    const ast = function.ast;
    switch (ast.nodeTag(node)) {
        .if_simple, .@"if" => {
            const full = ast.fullIf(node).?;
            if (function.decidedByBuild(full.ast.cond_expr)) return full.ast.cond_expr;
            const err = full.error_token orelse return null;
            const arm = full.ast.else_expr.unwrap() orelse return null;
            return if (handlesAsFact(ast, arm, ast.tokenSlice(err))) arm else null;
        },
        .@"switch", .switch_comma => {
            const condition = ast.fullSwitch(node).?.ast.condition;
            return if (function.decidedByBuild(condition)) condition else null;
        },
        .bool_and, .bool_or => return if (function.decidedByBuild(node)) node else null,
        .@"catch" => {
            const handler = ast.nodeData(node).node_and_node[1];
            const pipe = ast.nodeMainToken(node) + 1;
            const capture = if (ast.tokenTag(pipe) == .pipe) ast.tokenSlice(pipe + 1) else "";
            return if (handlesAsFact(ast, handler, capture)) handler else null;
        },
        else => return null,
    }
}

/// Whether `node` lies inside one of the `regions`, by the tokens each spans.
fn insideAny(ast: *const Ast, node: Ast.Node.Index, regions: []const Ast.Node.Index) bool {
    const first = ast.firstToken(node);
    const last = ast.lastToken(node);
    for (regions) |region| {
        if (first >= ast.firstToken(region) and last <= ast.lastToken(region)) return true;
    }
    return false;
}

/// `while (true)`: the loop picks nothing; whatever ends it counts where it does.
fn forever(ast: *const Ast, node: Ast.Node.Index) bool {
    const cond = ast.fullWhile(node).?.ast.cond_expr;
    return ast.nodeTag(cond) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(cond)), "true");
}

/// A handler whose every outcome passes the captured error on or names one and the same enum literal, and
/// names at least one: the failure becomes that fact, and the errors it passes on are not handled here.
fn handlesAsFact(ast: *const Ast, handler: Ast.Node.Index, capture: []const u8) bool {
    var fact: ?[]const u8 = null;
    return outcomes(ast, handler, capture, &fact) and fact != null;
}

/// Whether each outcome of `node` returns `capture` or is the enum literal `fact` (set by the first one).
fn outcomes(ast: *const Ast, node: Ast.Node.Index, capture: []const u8, fact: *?[]const u8) bool {
    switch (ast.nodeTag(node)) {
        .enum_literal => {
            const name = ast.tokenSlice(ast.nodeMainToken(node));
            if (fact.*) |named| return std.mem.eql(u8, named, name);
            fact.* = name;
            return true;
        },
        .@"return" => {
            const operand = ast.nodeData(node).opt_node.unwrap() orelse return false;
            return capture.len != 0 and isCapture(ast, operand, capture);
        },
        .if_simple, .@"if" => {
            const full = ast.fullIf(node).?;
            if (full.payload_token != null or full.error_token != null or !asksWhich(ast, full.ast.cond_expr, capture)) return false;
            const otherwise = full.ast.else_expr.unwrap() orelse return false;
            return outcomes(ast, full.ast.then_expr, capture, fact) and outcomes(ast, otherwise, capture, fact);
        },
        .@"switch", .switch_comma => {
            const full = ast.fullSwitch(node).?;
            if (!isCapture(ast, full.ast.condition, capture)) return false;
            for (full.ast.cases) |case| {
                const prong = ast.fullSwitchCase(case).?;
                if (prong.payload_token != null) return false;
                for (prong.ast.values) |value| if (ast.nodeTag(value) != .error_value) return false;
                if (!outcomes(ast, prong.ast.target_expr, capture, fact)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// A condition that only asks which error was caught: `err == error.X`, joined by `or`.
fn asksWhich(ast: *const Ast, node: Ast.Node.Index, capture: []const u8) bool {
    switch (ast.nodeTag(node)) {
        .bool_or => {
            const sides = ast.nodeData(node).node_and_node;
            return asksWhich(ast, sides[0], capture) and asksWhich(ast, sides[1], capture);
        },
        .equal_equal => {
            const sides = ast.nodeData(node).node_and_node;
            return isCapture(ast, sides[0], capture) and ast.nodeTag(sides[1]) == .error_value;
        },
        else => return false,
    }
}

fn isCapture(ast: *const Ast, node: Ast.Node.Index, capture: []const u8) bool {
    return capture.len != 0 and ast.nodeTag(node) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), capture);
}

fn isUnreachable(ast: *const Ast, node: Ast.Node.Index) bool {
    return ast.nodeTag(node) == .unreachable_literal;
}

/// `catch unreachable`, or `catch |e| return e`: the error is not handled here.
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
