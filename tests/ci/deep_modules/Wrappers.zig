const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Items = @import("Items.zig");
const Names = @import("Names.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");
const syntax = @import("ItemSyntax.zig");
const ItemId = Items.ItemId;
const FileId = Sources.FileId;

pub const Wrapper = union(enum) {
    forwarder: struct { target: ItemId, fields: []const ItemId },
    accessor: struct { lent: []const ItemId, copied: []const ItemId, to_read: bool },
};

pub fn find(arena: Allocator, items: *const Items.Items, sources: *const Sources, refs: []const References.Reference) Allocator.Error!std.AutoHashMapUnmanaged(ItemId, Wrapper) {
    var named: std.AutoHashMapUnmanaged(u64, ItemId) = .empty;
    for (refs) |ref| try named.put(arena, tokenKey(ref.file, ref.token), ref.item);
    const cx: Ctx = .{ .arena = arena, .items = items, .sources = sources, .by_token = named };
    var found: std.AutoHashMapUnmanaged(ItemId, Wrapper) = .empty;
    for (items.list, 0..) |item, i| {
        if (item.kind != .function) continue;
        const id: ItemId = @fromBackingInt(@intCast(i));
        if (try cx.wrapperOf(id)) |wrapper| try found.put(arena, id, wrapper);
    }
    return found;
}

fn tokenKey(file: FileId, token: Ast.TokenIndex) u64 {
    return (@as(u64, @backingInt(file)) << 32) | token;
}

const Signature = struct { names: []const Ast.TokenIndex, return_type: ?Ast.Node.Index };

const Ctx = struct {
    arena: Allocator,
    items: *const Items.Items,
    sources: *const Sources,
    by_token: std.AutoHashMapUnmanaged(u64, ItemId),

    fn wrapperOf(cx: Ctx, id: ItemId) Allocator.Error!?Wrapper {
        const item = cx.items.get(id);
        const tree = &cx.sources.files[@backingInt(item.file)].ast;
        if (tree.nodeTag(item.decl) != .fn_decl) return null;
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, tree.nodeData(item.decl).node_and_node[1]) orelse return null;
        if (statements.len != 1) return null;
        const sig = (try cx.signature(id)) orelse return null;
        const statement = statements[0];
        if (tree.nodeTag(statement) == .assign) return cx.setter(id, statement, sig);
        const value = syntax.returnValue(tree, statement) orelse return null;
        if (try cx.forwarder(id, value, sig)) |wrapper| return wrapper;
        return cx.handsOut(id, value, sig);
    }

    fn signature(cx: Ctx, id: ItemId) Allocator.Error!?Signature {
        const item = cx.items.get(id);
        const tree = &cx.sources.files[@backingInt(item.file)].ast;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, syntax.protoNode(tree, item.decl)) orelse return null;
        var names: std.ArrayList(Ast.TokenIndex) = .empty;
        var params = proto.iterate(tree);
        while (params.next()) |param| try names.append(cx.arena, param.name_token orelse return null);
        return .{ .names = names.items, .return_type = proto.ast.return_type.unwrap() };
    }

    fn named(cx: Ctx, file: FileId, token: Ast.TokenIndex) ?ItemId {
        return cx.by_token.get(tokenKey(file, token));
    }

    fn forwarder(cx: Ctx, id: ItemId, value: Ast.Node.Index, sig: Signature) Allocator.Error!?Wrapper {
        const item = cx.items.get(id);
        const tree = &cx.sources.files[@backingInt(item.file)].ast;
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, value) orelse return null;
        const callee = syntax.ungroup(tree, call.ast.fn_expr);
        const token = syntax.calleeToken(tree, callee) orelse return null;
        const target = cx.named(item.file, token) orelse return null;
        if (cx.items.get(target).kind != .function) return null;
        if (tree.nodeTag(callee) == .field_access) {
            const base = tree.nodeData(callee).node_and_token[0];
            if (cx.selfField(id, base, sig)) |field| {
                if (callee != call.ast.fn_expr or !argsAre(tree, call.ast.params, sig.names[1..])) return null;
                return .{ .forwarder = .{ .target = target, .fields = try cx.arena.dupe(ItemId, &.{field}) } };
            }
            if (Names.isValueReceiver(cx.items, cx.sources, item.parent orelse return null, item.file, base)) return null;
        }
        if (!argsAre(tree, call.ast.params, sig.names)) return null;
        return .{ .forwarder = .{ .target = target, .fields = &.{} } };
    }

    fn handsOut(cx: Ctx, id: ItemId, value: Ast.Node.Index, sig: Signature) Allocator.Error!?Wrapper {
        const item = cx.items.get(id);
        const tree = &cx.sources.files[@backingInt(item.file)].ast;
        if (tree.nodeTag(value) == .address_of) {
            const field = cx.selfField(id, tree.nodeData(value).node, sig) orelse return null;
            return .{ .accessor = .{
                .lent = try cx.arena.dupe(ItemId, &.{field}),
                .copied = &.{},
                .to_read = returnsConst(tree, sig),
            } };
        }
        const field = cx.selfField(id, value, sig) orelse return null;
        return .{ .accessor = .{ .lent = &.{}, .copied = try cx.arena.dupe(ItemId, &.{field}), .to_read = false } };
    }

    fn setter(cx: Ctx, id: ItemId, statement: Ast.Node.Index, sig: Signature) Allocator.Error!?Wrapper {
        const item = cx.items.get(id);
        const tree = &cx.sources.files[@backingInt(item.file)].ast;
        const lhs, const rhs = tree.nodeData(statement).node_and_node;
        const field = cx.selfField(id, lhs, sig) orelse return null;
        const value_name = identifier(tree, rhs) orelse return null;
        for (sig.names[1..]) |name| {
            if (std.mem.eql(u8, tree.tokenSlice(name), value_name)) {
                return .{ .accessor = .{ .lent = try cx.arena.dupe(ItemId, &.{field}), .copied = &.{}, .to_read = false } };
            }
        }
        return null;
    }

    fn selfField(cx: Ctx, id: ItemId, expression: Ast.Node.Index, sig: Signature) ?ItemId {
        const item = cx.items.get(id);
        if (!item.takesSelf()) return null;
        const tree = &cx.sources.files[@backingInt(item.file)].ast;
        const node = syntax.ungroup(tree, expression);
        if (tree.nodeTag(node) != .field_access) return null;
        const base, const name = tree.nodeData(node).node_and_token;
        const receiver = identifier(tree, base) orelse return null;
        if (!std.mem.eql(u8, receiver, tree.tokenSlice(sig.names[0]))) return null;
        const field = cx.named(item.file, name) orelse return null;
        return if (cx.items.get(field).kind == .field) field else null;
    }
};

fn identifier(tree: *const Ast, expression: Ast.Node.Index) ?[]const u8 {
    const node = syntax.ungroup(tree, expression);
    if (tree.nodeTag(node) != .identifier) return null;
    return tree.tokenSlice(tree.nodeMainToken(node));
}

fn returnsConst(tree: *const Ast, sig: Signature) bool {
    const return_type = sig.return_type orelse return false;
    for (tree.firstToken(return_type)..tree.lastToken(return_type) + 1) |token| {
        if (tree.tokenTag(@intCast(token)) == .keyword_const) return true;
    }
    return false;
}

fn argsAre(tree: *const Ast, args: []const Ast.Node.Index, names: []const Ast.TokenIndex) bool {
    if (args.len != names.len) return false;
    for (args, names) |arg, name| {
        const value = identifier(tree, arg) orelse return false;
        if (!std.mem.eql(u8, value, tree.tokenSlice(name))) return false;
    }
    return true;
}
