//! Shell checks for client files listed as `shells` in src/logic_tests.zig.
//!
//! A shell decodes input, runs effects, draws a view and keeps the clock and terminal. It decides
//! nothing, so it keeps no state of its own (`shell-state`) and never looks inside the state a
//! core works on (`core-read`). Files join `shells` once they pass; neither lint takes allow
//! entries.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Circle = @import("Circle.zig");
const Diagnostic = @import("Diagnostic.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Roles = @import("Roles.zig");
const Sources = @import("Sources.zig");
const Types = @import("Types.zig");
const syntax = @import("ItemSyntax.zig");
const ItemId = Items.ItemId;
const NodeId = Sources.NodeId;

/// Primitive types that name no state: a field of these holds a handle or nothing.
const handles = [_][]const u8{ "void", "anyopaque", "noreturn", "type" };

fn roleOf(sources: *const Sources, roles: *const Roles.Roles, file: Sources.FileId) ?Roles.Role {
    return roles.of(sources.files[@backingInt(file)].path);
}

fn inScope(sources: *const Sources, scope: ?NodeId, node: NodeId) bool {
    const within = scope orelse return true;
    return sources.isWithin(node, within);
}

/// `shell-state`: a field declared in a shell whose type is a primitive other than a run of bytes,
/// an enum or union declared in place, or an enum or union declared outside a core. Such a field
/// is a flag, a counter, a mode or an id the shell remembers, and a later branch on it is a decision.
pub fn state(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, roles: *const Roles.Roles, scope: ?NodeId) Allocator.Error![]const Diagnostic.Diagnostic {
    var named: std.AutoHashMapUnmanaged(ItemId, void) = .empty;
    for (refs) |reference| try named.put(arena, reference.item, {});
    var found: std.ArrayList(Diagnostic.Diagnostic) = .empty;
    for (items.list, 0..) |item, index| {
        if (item.kind != .field or item.holds_nothing) continue;
        const parent = item.parent orelse continue;
        if (items.get(parent).kind != .type) continue;
        if (roleOf(sources, roles, item.file) != .shell or !inScope(sources, scope, item.home)) continue;
        if (!inProduction(items, &named, parent)) continue;
        const field: ItemId = @fromBackingInt(@intCast(index));
        const kept = keptState(sources, items, roles, field) orelse continue;
        try found.append(arena, try stateDiagnostic(arena, sources, items, field, kept));
    }
    return found.items;
}

/// Whether production code can reach the container: the file's own struct, a type production
/// code names, or a field's own struct type inside one.
fn inProduction(items: *const Items.Items, named: *const std.AutoHashMapUnmanaged(ItemId, void), container: ItemId) bool {
    var current = container;
    while (true) {
        const item = items.get(current);
        const parent = item.parent orelse return true;
        if (!item.unnamed) return named.contains(current);
        current = parent;
    }
}

/// What kind of state the field keeps, or null when it holds bytes, or its type is a core's, a
/// per-client store's, a struct (whose own fields are checked) or a type the lint cannot resolve.
/// Bytes are text and I/O buffers the shell keeps for drawing and running effects; their length,
/// like any other count, is state.
fn keptState(sources: *const Sources, items: *const Items.Items, roles: *const Roles.Roles, field: ItemId) ?[]const u8 {
    const item = items.get(field);
    const ast = &sources.files[@backingInt(item.file)].ast;
    const declared = item.type_expr orelse return null;
    const node = syntax.elementType(ast, declared);
    if (holdsBytes(ast, declared)) return null;
    if (ast.nodeTag(node) == .identifier) {
        const name = ast.tokenSlice(ast.nodeMainToken(node));
        if (std.zig.primitives.isPrimitive(name)) {
            for (handles) |handle| if (std.mem.eql(u8, handle, name)) return null;
            return name;
        }
    }
    if (syntax.isEnumOrUnion(ast, node)) return "an enum or union declared here";
    const container_id = Types.fieldType(items, sources, field).container orelse return null;
    const container = items.get(container_id);
    if (container.kind != .type or roleOf(sources, roles, container.file) == .core) return null;
    const container_ast = &sources.files[@backingInt(container.file)].ast;
    const decl = container_ast.fullVarDecl(container.decl) orelse return null;
    if (!syntax.isEnumOrUnion(container_ast, decl.ast.init_node.unwrap() orelse return null)) return null;
    return "an enum or union declared outside a core";
}

/// Whether the type is a run of bytes: an array, slice or many-pointer of `u8`, optionally
/// behind optionals or single pointers.
fn holdsBytes(ast: *const Ast, node: Ast.Node.Index) bool {
    var current = node;
    var run = false;
    while (true) switch (ast.nodeTag(current)) {
        .optional_type => current = ast.nodeData(current).node,
        .array_type, .array_type_sentinel => {
            run = true;
            current = (ast.fullArrayType(current) orelse return false).ast.elem_type;
        },
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pointer = ast.fullPtrType(current) orelse return false;
            run = run or pointer.size != .one;
            current = pointer.ast.child_type;
        },
        .identifier => return run and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(current)), "u8"),
        else => return false,
    };
}

fn stateDiagnostic(arena: Allocator, sources: *const Sources, items: *const Items.Items, field: ItemId, kept: []const u8) Allocator.Error!Diagnostic.Diagnostic {
    const item = items.get(field);
    const owner = try Circle.itemName(arena, items, item.parent.?);
    const name = try Circle.itemName(arena, items, field);
    const file = &sources.files[@backingInt(item.file)];
    const at = sources.locate(item.file, file.ast.firstToken(item.decl));
    return .{
        .lint = .@"shell-state",
        .key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ Circle.moduleLabel(sources, item.home), name }),
        .message = try std.fmt.allocPrint(arena, "shell `{s}` keeps `{s}`, which holds {s}", .{ owner, name, kept }),
        .location = .{ .file = file.path, .line = at.line, .column = at.column },
        .notes = &.{},
        .picture = .{ .lists = .{ .shown = 0, .hidden = 0, .lists = &.{} } },
    };
}

/// `core-read`: a shell's production code reads or writes a field of a type its core works on in
/// place. The shell then decides from the core's insides instead of asking the core. Values the
/// core takes or returns by value, such as Events, Effects, facts and views, are open.
pub fn read(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, roles: *const Roles.Roles, scope: ?NodeId) Allocator.Error![]const Diagnostic.Diagnostic {
    const worked = try workedOn(arena, sources, items, roles);
    var by_field: std.AutoArrayHashMapUnmanaged(ItemId, std.ArrayList(u32)) = .empty;
    for (refs, 0..) |reference, index| {
        const item = items.get(reference.item);
        if (item.kind != .field) continue;
        const owner = item.parent orelse continue;
        if (items.get(owner).kind != .type or !worked.contains(rootType(items, owner))) continue;
        if (roleOf(sources, roles, item.file) != .core) continue;
        if (roleOf(sources, roles, reference.file) != .shell) continue;
        if (!inScope(sources, scope, reference.from)) continue;
        const slot = try by_field.getOrPut(arena, reference.item);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(arena, @intCast(index));
    }
    var found: std.ArrayList(Diagnostic.Diagnostic) = .empty;
    for (by_field.keys(), by_field.values()) |field, uses| {
        try found.append(arena, try readDiagnostic(arena, sources, items, refs, field, uses.items));
    }
    return found.items;
}

/// A field's own struct type is part of the named type that declares the field.
fn rootType(items: *const Items.Items, container: ItemId) ItemId {
    var current = container;
    while (items.get(current).unnamed) current = items.get(current).parent.?;
    return current;
}

/// Every core type that a function in its own core takes by mutable pointer as its first
/// parameter: the state the core works on in place. A later pointer parameter is an output, such as
/// the Effects an update fills, and stays a value the shell may read.
fn workedOn(arena: Allocator, sources: *const Sources, items: *const Items.Items, roles: *const Roles.Roles) Allocator.Error!std.AutoHashMapUnmanaged(ItemId, void) {
    var worked: std.AutoHashMapUnmanaged(ItemId, void) = .empty;
    for (items.list) |item| {
        if (item.kind != .function or roleOf(sources, roles, item.file) != .core) continue;
        const ast = &sources.files[@backingInt(item.file)].ast;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = ast.fullFnProto(&buffer, syntax.protoNode(ast, item.decl)) orelse continue;
        const scope = item.parent orelse items.files[@backingInt(item.file)];
        var params = proto.iterate(ast);
        const first = params.next() orelse continue;
        const pointer = ast.fullPtrType(first.type_expr orelse continue) orelse continue;
        if (pointer.size != .one or pointer.const_token != null) continue;
        const held = Types.ofTypeExpr(items, sources, scope, item.file, pointer.ast.child_type).container orelse continue;
        if (items.get(held).kind != .type or roleOf(sources, roles, items.get(held).file) != .core) continue;
        try worked.put(arena, rootType(items, held), {});
    }
    return worked;
}

fn readDiagnostic(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, field: ItemId, uses: []const u32) Allocator.Error!Diagnostic.Diagnostic {
    const item = items.get(field);
    const name = try Circle.itemName(arena, items, field);
    var notes: std.ArrayList([]const u8) = .empty;
    for (uses[0..@min(uses.len, Diagnostic.held_in_mind)]) |index| {
        const reference = refs[index];
        try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: `{s}.{s}` reads `{s}`", .{
            try Circle.clickable(arena, Circle.siteOf(sources, reference)),
            Circle.moduleLabel(sources, items.get(reference.holder).home),
            try Circle.itemName(arena, items, reference.holder),
            item.name,
        }));
    }
    if (uses.len > Diagnostic.held_in_mind) {
        try notes.append(arena, try std.fmt.allocPrint(arena, "and {s}", .{try Circle.counted(arena, uses.len - Diagnostic.held_in_mind, "more place")}));
    }
    return .{
        .lint = .@"core-read",
        .key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ Circle.moduleLabel(sources, item.home), name }),
        .message = try std.fmt.allocPrint(arena, "a shell reads `{s}`, which its core works on: {s}", .{ name, try Circle.counted(arena, uses.len, "place") }),
        .location = Circle.siteOf(sources, refs[uses[0]]),
        .notes = notes.items,
        .picture = .{ .lists = .{ .shown = 0, .hidden = 0, .lists = &.{} } },
    };
}
