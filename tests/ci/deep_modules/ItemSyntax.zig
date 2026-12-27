const std = @import("std");
const Ast = std.zig.Ast;

pub const Plain = enum { scalar, data, nothing, no };

pub const Container = struct { members: []const Ast.Node.Index, is_struct: bool };

pub fn containerIn(ast: *const Ast, buffer: *[2]Ast.Node.Index, node: Ast.Node.Index) ?Container {
    const decl = ast.fullContainerDecl(buffer, node) orelse return null;
    return .{ .members = decl.ast.members, .is_struct = ast.tokenTag(decl.ast.main_token) == .keyword_struct };
}

pub fn ungroup(ast: *const Ast, expression: Ast.Node.Index) Ast.Node.Index {
    var node = expression;
    while (ast.nodeTag(node) == .grouped_expression) node = ast.nodeData(node).node_and_token[0];
    return node;
}

pub fn calleeToken(ast: *const Ast, node: Ast.Node.Index) ?Ast.TokenIndex {
    return switch (ast.nodeTag(node)) {
        .identifier => ast.nodeMainToken(node),
        .field_access => ast.nodeData(node).node_and_token[1],
        else => null,
    };
}

pub fn elementType(ast: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var current = node;
    while (true) {
        const target = ungroup(ast, current);
        current = switch (ast.nodeTag(target)) {
            .optional_type => ast.nodeData(target).node,
            .array_type, .array_type_sentinel => (ast.fullArrayType(target) orelse return target).ast.elem_type,
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => (ast.fullPtrType(target) orelse return target).ast.child_type,
            else => return target,
        };
    }
}

pub fn isEnumOrUnion(ast: *const Ast, node: Ast.Node.Index) bool {
    return switch (ast.nodeTag(node)) {
        .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing, .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => true,
        .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing => switch (ast.tokenTag(ast.nodeMainToken(node))) {
            .keyword_enum, .keyword_union => true,
            else => false,
        },
        else => false,
    };
}

pub fn hasFields(ast: *const Ast, members: []const Ast.Node.Index) bool {
    for (members) |node| switch (ast.nodeTag(node)) {
        .container_field_init, .container_field_align, .container_field => return true,
        else => {},
    };
    return false;
}

pub fn isBuiltinNamed(ast: *const Ast, node: Ast.Node.Index, name: []const u8) bool {
    return switch (ast.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), name),
        else => false,
    };
}

fn purePath(ast: *const Ast, node: Ast.Node.Index) bool {
    return switch (ast.nodeTag(node)) {
        .identifier => {
            const name = ast.tokenSlice(ast.nodeMainToken(node));
            return !std.mem.eql(u8, name, "true") and !std.mem.eql(u8, name, "false") and !std.mem.eql(u8, name, "null") and !std.mem.eql(u8, name, "undefined");
        },
        .field_access => purePath(ast, ungroup(ast, ast.nodeData(node).node_and_token[0])),
        else => isBuiltinNamed(ast, node, "@import"),
    };
}

fn isType(ast: *const Ast, expression: Ast.Node.Index) bool {
    const node = ungroup(ast, expression);
    return ast.nodeTag(node) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), "type");
}

pub fn isConst(ast: *const Ast, decl: Ast.full.VarDecl) bool {
    return ast.tokenTag(decl.ast.mut_token) == .keyword_const;
}

pub fn pathInit(ast: *const Ast, decl: Ast.full.VarDecl) ?Ast.Node.Index {
    if (decl.ast.type_node.unwrap()) |annotation| {
        if (!isConst(ast, decl) or !isType(ast, annotation)) return null;
    }
    const value = ungroup(ast, decl.ast.init_node.unwrap() orelse return null);
    return if (purePath(ast, value) or isBuiltinNamed(ast, value, "@This")) value else null;
}

pub fn protoNode(ast: *const Ast, decl: Ast.Node.Index) Ast.Node.Index {
    return if (ast.nodeTag(decl) == .fn_decl) ast.nodeData(decl).node_and_node[0] else decl;
}

pub fn returnValue(ast: *const Ast, statement: Ast.Node.Index) ?Ast.Node.Index {
    const node = ungroup(ast, statement);
    if (ast.nodeTag(node) != .@"return") return null;
    return ungroup(ast, ast.nodeData(node).opt_node.unwrap() orelse return null);
}

pub fn typeReturningContainer(ast: *const Ast, proto: Ast.full.FnProto, body: ?Ast.Node.Index) ?Ast.Node.Index {
    if (!isType(ast, proto.ast.return_type.unwrap() orelse return null)) return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const statements = ast.blockStatements(&buffer, body orelse return null) orelse return null;
    for (statements) |statement| {
        const value = returnValue(ast, statement) orelse continue;
        var container_buffer: [2]Ast.Node.Index = undefined;
        if (ast.fullContainerDecl(&container_buffer, value) != null) return value;
    }
    return null;
}

fn dataOf(inner: Plain) Plain {
    return if (inner == .scalar or inner == .data) .data else .no;
}

fn scalarName(name: []const u8) Plain {
    if (std.mem.eql(u8, name, "void")) return .nothing;
    if (std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "usize") or std.mem.eql(u8, name, "isize") or std.mem.eql(u8, name, "comptime_int")) return .scalar;
    if (name.len < 2 or (name[0] != 'u' and name[0] != 'i' and name[0] != 'f')) return .no;
    for (name[1..]) |c| {
        if (!std.ascii.isDigit(c)) return .no;
    }
    if (name[0] == 'f') return .scalar;
    return if (std.mem.eql(u8, name, "u0") or std.mem.eql(u8, name, "i0")) .nothing else .scalar;
}

pub fn plainOf(ast: *const Ast, expression: Ast.Node.Index) Plain {
    const node = ungroup(ast, expression);
    switch (ast.nodeTag(node)) {
        .identifier => return scalarName(ast.tokenSlice(ast.nodeMainToken(node))),
        .optional_type => return dataOf(plainOf(ast, ast.nodeData(node).node)),
        .array_type, .array_type_sentinel => return dataOf(plainOf(ast, ast.fullArrayType(node).?.ast.elem_type)),
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type => {
            const pointer = ast.fullPtrType(node).?;
            if (pointer.size != .slice) return .no;
            return dataOf(plainOf(ast, pointer.ast.child_type));
        },
        .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing => {
            var buffer: [2]Ast.Node.Index = undefined;
            const decl = ast.fullContainerDecl(&buffer, node).?;
            const empty_struct = decl.ast.members.len == 0 and ast.tokenTag(decl.ast.main_token) == .keyword_struct;
            return if (empty_struct) .nothing else .no;
        },
        else => return .no,
    }
}
