//! Which client files are functional cores, which are shells and which hold per-client state.
//! src/logic_tests.zig owns the lists (`cores`, `shells`, `per_client`); this reads them from its
//! syntax so the lint and the core-boundary test name the same files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

pub const Role = enum { core, shell, per_client };

/// The repository path of the file that holds the lists.
pub const default_path = "src/logic_tests.zig";

pub const Roles = struct {
    /// Repository paths ("src/x.zig") by role.
    by_path: std.StringHashMapUnmanaged(Role) = .empty,

    pub fn of(self: *const Roles, path: []const u8) ?Role {
        return self.by_path.get(path);
    }
};

const lists = [_]struct { name: []const u8, role: Role }{
    .{ .name = "cores", .role = .core },
    .{ .name = "shells", .role = .shell },
    .{ .name = "per_client", .role = .per_client },
};

/// Reads every `"*.zig"` string inside the top-level `cores`, `shells` and `per_client`
/// declarations of `text`, relative to src/. A file named in two lists is refused, and so is text
/// that lacks one of the lists, so a renamed list cannot turn the lints off.
pub fn parse(arena: Allocator, text: [:0]const u8) error{ OutOfMemory, Duplicate, Missing }!Roles {
    const ast = try Ast.parse(arena, text, .{});
    var roles: Roles = .{};
    var found: std.EnumSet(Role) = .empty;
    for (ast.rootDecls()) |decl| {
        const var_decl = ast.fullVarDecl(decl) orelse continue;
        const name = ast.tokenSlice(var_decl.ast.mut_token + 1);
        const role = for (lists) |list| {
            if (std.mem.eql(u8, list.name, name)) break list.role;
        } else continue;
        found.insert(role);
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        var token = ast.firstToken(init);
        while (token <= ast.lastToken(init)) : (token += 1) {
            if (ast.tokenTag(token) != .string_literal) continue;
            const path = std.zig.string_literal.parseAlloc(arena, ast.tokenSlice(token)) catch continue;
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            const full = try std.fmt.allocPrint(arena, "src/{s}", .{path});
            const slot = try roles.by_path.getOrPut(arena, full);
            if (slot.found_existing and slot.value_ptr.* != role) return error.Duplicate;
            slot.value_ptr.* = role;
        }
    }
    if (found.count() != lists.len) return error.Missing;
    return roles;
}

test "parse reads each list's file names, relative to src" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const roles = try parse(arena.allocator(),
        \\const cores = .{
        \\    .{ "a.zig", @import("a.zig") },
        \\    .{ "dir/b.zig", @import("dir/b.zig") },
        \\};
        \\const shells = .{ "Shell.zig" };
        \\const per_client = .{ "Store.zig" };
        \\const other = .{ "x.zig" };
        \\test {
        \\    _ = @import("y.zig");
        \\}
    );
    try std.testing.expectEqual(Role.core, roles.of("src/a.zig").?);
    try std.testing.expectEqual(Role.core, roles.of("src/dir/b.zig").?);
    try std.testing.expectEqual(Role.shell, roles.of("src/Shell.zig").?);
    try std.testing.expectEqual(Role.per_client, roles.of("src/Store.zig").?);
    try std.testing.expectEqual(@as(?Role, null), roles.of("src/x.zig"));
    try std.testing.expectEqual(@as(?Role, null), roles.of("src/y.zig"));
}

test "a file in two lists is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.Duplicate, parse(arena.allocator(),
        \\const cores = .{ .{ "a.zig", @import("a.zig") } };
        \\const shells = .{ "a.zig" };
        \\const per_client = .{};
    ));
}

test "text without one of the lists is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.Missing, parse(arena.allocator(),
        \\const cores = .{};
        \\const shell_files = .{ "a.zig" };
        \\const per_client = .{};
    ));
}
