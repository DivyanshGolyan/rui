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
const Names = @import("Names.zig");
const References = @import("References.zig");
const Roles = @import("Roles.zig");
const Sources = @import("Sources.zig");
const Types = @import("Types.zig");
const syntax = @import("ItemSyntax.zig");
const ItemId = Items.ItemId;
const NodeId = Sources.NodeId;

/// Primitive types that name no state: a field of these holds a handle or nothing.
const handles = [_][]const u8{ "void", "anyopaque", "noreturn", "type" };

/// Primitive values, which a generic type may take as an argument without naming a type.
const values = [_][]const u8{ "true", "false", "null", "undefined" };

const Set = std.AutoHashMapUnmanaged(ItemId, void);

fn roleOf(sources: *const Sources, roles: *const Roles.Roles, file: Sources.FileId) ?Roles.Role {
    return roles.of(sources.files[@backingInt(file)].path);
}

fn inScope(sources: *const Sources, scope: ?NodeId, node: NodeId) bool {
    const within = scope orelse return true;
    return sources.isWithin(node, within);
}

/// What one shell field or container-level `var` keeps that a shell may not.
const Kept = struct { field: ItemId, what: []const u8 };

/// What the shells keep in production: the fields and container-level `var`s that keep state,
/// every core type kept at any depth, and the units production code reaches.
const Holdings = struct { state: []const Kept, cores: Set, reached: Set };

fn holdings(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, roles: *const Roles.Roles) Allocator.Error!Holdings {
    const reached = try reachedUnits(arena, sources, items, refs);
    var walk: Walk = .{ .arena = arena, .sources = sources, .items = items, .roles = roles };
    var kept: std.ArrayList(Kept) = .empty;
    for (items.list, 0..) |item, index| {
        if (item.holds_nothing or roleOf(sources, roles, item.file) != .shell) continue;
        const parent = item.parent orelse continue;
        const held = switch (item.kind) {
            .field => items.get(parent).kind == .type,
            .constant => isVar(sources, item),
            else => false,
        };
        if (!held or !reached.contains(unit(items, if (item.kind == .field) parent else @fromBackingInt(@intCast(index))))) continue;
        const id: ItemId = @fromBackingInt(@intCast(index));
        walk.entered.clearRetainingCapacity();
        if (try walk.field(id)) |what| try kept.append(arena, .{ .field = id, .what = what });
    }
    return .{ .state = kept.items, .cores = walk.cores, .reached = reached };
}

fn isVar(sources: *const Sources, item: Items.Item) bool {
    const ast = &sources.files[@backingInt(item.file)].ast;
    const decl = ast.fullVarDecl(item.decl) orelse return false;
    return ast.tokenTag(decl.ast.mut_token) == .keyword_var;
}

/// The units production code reaches. A unit is a named type, a file's own struct (with its
/// fields and methods), or a free function or constant declared at file level. Every file and every `pub`
/// file-level function or constant is reached, and so is every unit that code in a reached unit names. A
/// unit's mentions of itself do not reach it, so a test fixture whose own methods and fakes name
/// it stays out, and so does whatever only it names.
fn reachedUnits(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference) Allocator.Error!Set {
    var reached: Set = .empty;
    for (items.files) |file| {
        try reached.put(arena, file, {});
        for (items.children[@backingInt(file)]) |child| {
            if (isPublicUnit(sources, items.get(child))) try reached.put(arena, child, {});
        }
    }
    var grew = true;
    while (grew) {
        grew = false;
        for (refs) |reference| {
            if (!reached.contains(unit(items, reference.holder))) continue;
            if ((try reached.getOrPut(arena, unit(items, reference.item))).found_existing) continue;
            grew = true;
        }
    }
    return reached;
}

fn isPublicUnit(sources: *const Sources, item: *const Items.Item) bool {
    const ast = &sources.files[@backingInt(item.file)].ast;
    return switch (item.kind) {
        .constant => (ast.fullVarDecl(item.decl) orelse return false).visib_token != null,
        .function => {
            var buffer: [1]Ast.Node.Index = undefined;
            return (ast.fullFnProto(&buffer, syntax.protoNode(ast, item.decl)) orelse return false).visib_token != null;
        },
        else => false,
    };
}

/// The unit that holds the item: its nearest named type, or the file-level constant or free
/// function it sits in, or its file (whose methods belong to it). A field's own struct type is part of the type that declares the field.
fn unit(items: *const Items.Items, id: ItemId) ItemId {
    var current = id;
    while (true) {
        const item = items.get(current);
        const parent = item.parent orelse return current;
        if ((item.kind == .type or item.kind == .namespace) and !item.unnamed) return current;
        if (items.get(parent).parent == null and (item.kind == .constant or (item.kind == .function and !item.takesSelf()))) return current;
        current = parent;
    }
}

/// Follows a shell field's type through every struct it holds. A core's or a per-client store's
/// type keeps what it likes; a shell's own types are checked where they are declared; anything
/// else is checked field by field. A type outside the loaded sources (std's, for one) is a handle,
/// but the arguments of a generic type and the target of an alias are checked like a field's type.
const Walk = struct {
    arena: Allocator,
    sources: *const Sources,
    items: *const Items.Items,
    roles: *const Roles.Roles,
    /// The containers entered for the current field, so a type that holds itself ends.
    entered: Set = .empty,
    /// Every core type kept at any depth: its fields are closed to shells.
    cores: Set = .empty,

    /// What the field keeps that a shell may not, or null.
    fn field(self: *Walk, id: ItemId) Allocator.Error!?[]const u8 {
        const item = self.items.get(id);
        return self.typeAt(item.file, item.parent orelse return null, item.type_expr orelse return null);
    }

    fn typeAt(self: *Walk, file: Sources.FileId, scope: ItemId, declared: Ast.Node.Index) Allocator.Error!?[]const u8 {
        const ast = &self.sources.files[@backingInt(file)].ast;
        if (holdsBytes(ast, declared)) return null;
        const node = syntax.elementType(ast, declared);
        switch (ast.nodeTag(node)) {
            .identifier => {
                const name = ast.tokenSlice(ast.nodeMainToken(node));
                if (std.zig.primitives.isPrimitive(name)) {
                    for (handles ++ values) |handle| if (std.mem.eql(u8, handle, name)) return null;
                    return name;
                }
            },
            .error_set_decl, .merge_error_sets => return "an error set declared here",
            .call_one, .call_one_comma, .call, .call_comma => return self.generic(file, scope, node),
            else => {},
        }
        if (syntax.isEnumOrUnion(ast, node)) return "an enum or union declared here";
        if (self.items.fieldType(file, node)) |own| return self.container(own);
        const target = Names.resolveToLastAlias(self.items, self.sources, scope, file, node) orelse return null;
        const item = self.items.get(target);
        return switch (item.kind) {
            .alias => self.typeAt(item.file, item.parent orelse return null, item.alias_of orelse return null),
            .type => self.container(target),
            else => null,
        };
    }

    /// A generic type keeps what its own container keeps and what each type argument keeps; an
    /// argument of `u8` is a run of bytes.
    fn generic(self: *Walk, file: Sources.FileId, scope: ItemId, node: Ast.Node.Index) Allocator.Error!?[]const u8 {
        const ast = &self.sources.files[@backingInt(file)].ast;
        var buffer: [1]Ast.Node.Index = undefined;
        const call = ast.fullCall(&buffer, node) orelse return null;
        var first: ?[]const u8 = null;
        if (Types.ofTypeExpr(self.items, self.sources, scope, file, node).container) |own| first = try self.container(own);
        for (call.ast.params) |argument| {
            if (ast.nodeTag(argument) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(argument)), "u8")) continue;
            const kept = try self.typeAt(file, scope, argument);
            first = first orelse kept;
        }
        return first;
    }

    fn container(self: *Walk, id: ItemId) Allocator.Error!?[]const u8 {
        if ((try self.entered.getOrPut(self.arena, id)).found_existing) return null;
        const item = self.items.get(id);
        const role = roleOf(self.sources, self.roles, item.file);
        if (role == .shell) return null;
        if (role == .core) try self.cores.put(self.arena, rootType(self.items, id), {});
        const inside = try self.fields(id);
        if (role != null) return null;
        if (isEnumOrUnionItem(self.sources, self.items, id)) return "an enum or union declared outside a core";
        const found = inside orelse return null;
        return try std.fmt.allocPrint(self.arena, "`{s}`, which holds {s}", .{ try Circle.itemName(self.arena, self.items, found.field), found.what });
    }

    /// Walks every field of the container, so every core type inside is recorded, and returns the
    /// first that keeps state.
    fn fields(self: *Walk, id: ItemId) Allocator.Error!?Kept {
        var first: ?Kept = null;
        for (self.items.children[@backingInt(id)]) |child| {
            const item = self.items.get(child);
            if (item.kind != .field or item.holds_nothing) continue;
            const what = try self.field(child) orelse continue;
            first = first orelse .{ .field = child, .what = what };
        }
        return first;
    }
};

fn isEnumOrUnionItem(sources: *const Sources, items: *const Items.Items, id: ItemId) bool {
    const item = items.get(id);
    const ast = &sources.files[@backingInt(item.file)].ast;
    if (item.unnamed) return syntax.isEnumOrUnion(ast, item.decl);
    const decl = ast.fullVarDecl(item.decl) orelse return false;
    return syntax.isEnumOrUnion(ast, decl.ast.init_node.unwrap() orelse return false);
}

/// `shell-state`: a field or container-level `var` declared in a shell that keeps, at any depth, a primitive other than a
/// run of bytes, or an enum, union or error set, unless a core's or a per-client store's type
/// holds it. Such a field is a flag, a counter, a mode or an id the shell remembers, and a later
/// branch on it is a decision.
pub fn state(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, roles: *const Roles.Roles, scope: ?NodeId) Allocator.Error![]const Diagnostic.Diagnostic {
    const held = try holdings(arena, sources, items, refs, roles);
    var found: std.ArrayList(Diagnostic.Diagnostic) = .empty;
    for (held.state) |kept| {
        if (!inScope(sources, scope, items.get(kept.field).home)) continue;
        try found.append(arena, try stateDiagnostic(arena, sources, items, kept.field, kept.what));
    }
    return found.items;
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

/// `core-read`: a shell's production code reads or writes a field of a core type that a shell
/// keeps, at any depth. The shell then decides from the core's insides instead of asking the core.
/// Values a shell only receives or passes on, such as Events, Effects, facts and views, are open.
pub fn read(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference, roles: *const Roles.Roles, scope: ?NodeId) Allocator.Error![]const Diagnostic.Diagnostic {
    const held = try holdings(arena, sources, items, refs, roles);
    var by_field: std.AutoArrayHashMapUnmanaged(ItemId, std.ArrayList(u32)) = .empty;
    for (refs, 0..) |reference, index| {
        const item = items.get(reference.item);
        if (item.kind != .field) continue;
        const owner = item.parent orelse continue;
        if (items.get(owner).kind != .type or !held.cores.contains(rootType(items, owner))) continue;
        if (roleOf(sources, roles, item.file) != .core) continue;
        if (roleOf(sources, roles, reference.file) != .shell) continue;
        if (!held.reached.contains(unit(items, reference.holder))) continue;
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
