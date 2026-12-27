const std = @import("std");
const Ast = std.zig.Ast;
const Items = @import("Items.zig");
const Sources = @import("Sources.zig");
const Types = @import("Types.zig");
const syntax = @import("ItemSyntax.zig");
const ItemId = Items.ItemId;
const Layer = Types.Layer;
const TypeRef = Types.TypeRef;

pub fn declType(items: *const Items.Items, sources: *const Sources, id: ItemId) TypeRef {
    const item = items.get(id);
    if (item.kind != .constant) return Types.unknown;
    const scope = item.parent orelse return Types.unknown;
    if (item.type_expr) |type_node| return Types.ofTypeExpr(items, sources, scope, item.file, type_node);
    const tree = &sources.files[@backingInt(item.file)].ast;
    const decl = tree.fullVarDecl(item.decl) orelse return Types.unknown;
    const init = syntax.ungroup(tree, decl.ast.init_node.unwrap() orelse return Types.unknown);
    var buffer: [2]Ast.Node.Index = undefined;
    const type_node = (tree.fullStructInit(&buffer, init) orelse return Types.unknown).ast.type_expr.unwrap() orelse return Types.unknown;
    return Types.ofTypeExpr(items, sources, scope, item.file, type_node);
}

pub fn asFunction(items: *const Items.Items, id: ItemId) ?ItemId {
    return if (items.get(id).kind == .function) id else null;
}

pub fn method(items: *const Items.Items, owner: ItemId, name: []const u8) ?ItemId {
    const found = Items.lookup(items, owner, name) orelse return null;
    return asFunction(items, found);
}

pub fn instanceOwner(t: TypeRef) ?ItemId {
    const value = if (t.layers.len > 0 and t.layers.slice()[0] == .pointer) Types.deref(t) else t;
    if (value.layers.len != 0) return null;
    return value.container;
}

pub fn literalOwner(result: TypeRef) ?ItemId {
    const t = stripWrappers(result);
    return if (t.layers.len == 0) t.container else null;
}

pub fn stripWrappers(t: TypeRef) TypeRef {
    var out = t;
    while (out.layers.len > 0) {
        out = switch (out.layers.slice()[0]) {
            .optional => Types.unwrap(out),
            .error_union => Types.payload(out),
            else => return out,
        };
    }
    return out;
}

pub fn pointee(t: TypeRef) TypeRef {
    if (t.layers.len == 0 or t.layers.slice()[0] != .pointer) return Types.unknown;
    return Types.deref(t);
}

pub fn sequenceOf(t: TypeRef) TypeRef {
    const layers = t.layers.slice();
    if (layers.len > 1 and layers[0] == .pointer and layers[1] == .sequence) return Types.deref(t);
    return t;
}

pub fn known(t: TypeRef) TypeRef {
    return if (t.container == null) Types.unknown else t;
}

pub fn sameType(a: TypeRef, b: TypeRef) bool {
    return a.container == b.container and std.mem.eql(Layer, a.layers.slice(), b.layers.slice());
}
