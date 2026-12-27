const std = @import("std");
const Ast = std.zig.Ast;
const syntax = @import("ItemSyntax.zig");

pub const Access = enum { copy, borrow, call, assign, reach };

const Place = struct { roots: []const Ast.Node.Index, access: Access };

pub fn placeOf(ast: *const Ast, node: Ast.Node.Index, buffer: *[1]Ast.Node.Index) ?Place {
    switch (ast.nodeTag(node)) {
        .assign_destructure => return .{ .roots = ast.assignDestructure(node).ast.variables, .access = .assign },
        .address_of => {
            buffer[0] = ast.nodeData(node).node;
            return .{ .roots = buffer[0..1], .access = .borrow };
        },
        .array_access => {
            buffer[0] = ast.nodeData(node).node_and_node[0];
            return .{ .roots = buffer[0..1], .access = .reach };
        },
        .slice_open, .slice, .slice_sentinel => {
            buffer[0] = (ast.fullSlice(node) orelse return null).ast.sliced;
            return .{ .roots = buffer[0..1], .access = .reach };
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var call_buffer: [1]Ast.Node.Index = undefined;
            const call = ast.fullCall(&call_buffer, node) orelse return null;
            if (ast.nodeTag(call.ast.fn_expr) != .field_access) return null;
            buffer[0] = ast.nodeData(call.ast.fn_expr).node_and_token[0];
            return .{ .roots = buffer[0..1], .access = .call };
        },
        else => {
            if (!isAssign(ast.nodeTag(node))) return null;
            buffer[0] = ast.nodeData(node).node_and_node[0];
            return .{ .roots = buffer[0..1], .access = .assign };
        },
    }
}

pub fn placeStep(ast: *const Ast, access: Access, node: Ast.Node.Index) ?Ast.Node.Index {
    const base = switch (ast.nodeTag(node)) {
        .field_access, .unwrap_optional => ast.nodeData(node).node_and_token[0],
        .deref => ast.nodeData(node).node,
        .array_access => if (access == .assign) ast.nodeData(node).node_and_node[0] else return null,
        else => return null,
    };
    return syntax.ungroup(ast, base);
}

pub fn isAssign(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shl_sat, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or, .assign_mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_sat, .assign_add_sat, .assign_sub_sat => true,
        else => false,
    };
}

pub fn isStructInit(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .struct_init_one, .struct_init_one_comma, .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init, .struct_init_comma => true,
        else => false,
    };
}
