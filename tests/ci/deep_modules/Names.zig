const std = @import("std");
const Ast = std.zig.Ast;
const Imports = @import("Imports.zig");
const Items = @import("Items.zig");
const Sources = @import("Sources.zig");
const syntax = @import("ItemSyntax.zig");
const Values = @import("Values.zig");
const ItemId = Items.ItemId;
const FileId = Sources.FileId;

const max_hops = 16;

pub fn resolvePath(items: *const Items.Items, sources: *const Sources, scope: ItemId, file: FileId, node: Ast.Node.Index) ?ItemId {
    return resolveNode(items, sources, scope, file, node, 0);
}

pub fn isValueReceiver(items: *const Items.Items, sources: *const Sources, scope: ItemId, file: FileId, base: Ast.Node.Index) bool {
    const found = resolvePath(items, sources, scope, file, base) orelse return true;
    return holdsValue(items, sources, found);
}

fn holdsValue(items: *const Items.Items, sources: *const Sources, found: ItemId) bool {
    return switch (items.get(found).kind) {
        .field => true,
        .constant => Values.declType(items, sources, found).container != null,
        .type, .namespace, .function, .alias => false,
    };
}

pub const File = struct {
    locals: []const LocalBinding,
    member_names: std.AutoHashMapUnmanaged(Ast.Node.Index, void),
};

const LocalBinding = struct {
    token: Ast.TokenIndex,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    init: Ast.Node.OptionalIndex = .none,

    fn byName(ast: *const Ast, a: LocalBinding, b: LocalBinding) bool {
        const name = Name{ .ast = ast, .text = ast.tokenSlice(a.token), .first = a.first };
        return name.order(b) == .lt;
    }
};

fn addVariable(arena: Allocator, locals: *std.ArrayList(LocalBinding), ast: *const Ast, decl: Ast.full.VarDecl, first: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error!void {
    try locals.append(arena, .{
        .token = decl.ast.mut_token + 1,
        .first = first,
        .last = last,
        .init = if (syntax.isConst(ast, decl)) .fromOptional(syntax.pathInit(ast, decl)) else .none,
    });
    const init = syntax.ungroup(ast, decl.ast.init_node.unwrap() orelse return);
    var buffer: [2]Ast.Node.Index = undefined;
    const container = ast.fullContainerDecl(&buffer, init) orelse return;
    for (container.ast.members) |member| {
        const nested = ast.fullVarDecl(member) orelse continue;
        try addVariable(arena, locals, ast, nested, ast.firstToken(init), ast.lastToken(init));
    }
}

pub fn collect(arena: Allocator, sources: *const Sources) Allocator.Error![]const File {
    const files = try arena.alloc(File, sources.files.len);
    for (sources.files, files) |*source, *file| file.* = try collectFile(arena, &source.ast);
    return files;
}

fn collectFile(arena: Allocator, ast: *const Ast) Allocator.Error!File {
    var found: std.ArrayList(LocalBinding) = .empty;
    var member_names: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (0..ast.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (syntax.isEnumOrUnion(ast, node)) {
            var buffer: [2]Ast.Node.Index = undefined;
            const decl = ast.fullContainerDecl(&buffer, node).?;
            for (decl.ast.members) |member| {
                const field = ast.fullContainerField(member) orelse continue;
                if (!field.ast.tuple_like) continue;
                const name = field.ast.type_expr.unwrap() orelse continue;
                try member_names.put(arena, name, {});
            }
            continue;
        }
        if (ast.nodeTag(node) == .fn_decl) {
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = ast.fullFnProto(&buffer, node).?;
            var params = proto.iterate(ast);
            while (params.next()) |param| {
                const token = param.name_token orelse continue;
                try found.append(arena, .{ .token = token, .first = token, .last = ast.lastToken(node) });
            }
            continue;
        }
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = ast.blockStatements(&buffer, node) orelse continue;
        for (statements) |statement| {
            const decl = ast.fullVarDecl(statement) orelse continue;
            try addVariable(arena, &found, ast, decl, decl.ast.mut_token + 1, ast.lastToken(node));
        }
    }
    std.mem.sortUnstable(LocalBinding, found.items, ast, LocalBinding.byName);
    return .{ .locals = found.items, .member_names = member_names };
}

const Name = struct {
    ast: *const Ast,
    text: []const u8,
    first: Ast.TokenIndex,

    fn order(self: Name, binding: LocalBinding) std.math.Order {
        const by_name = std.mem.order(u8, self.text, self.ast.tokenSlice(binding.token));
        return if (by_name == .eq) std.math.order(self.first, binding.first) else by_name;
    }
};

fn localAt(items: *const Items.Items, ast: *const Ast, file: FileId, token: Ast.TokenIndex) ?LocalBinding {
    const locals = items.names[@backingInt(file)].locals;
    const name = Name{ .ast = ast, .text = ast.tokenSlice(token), .first = token };
    var end = std.sort.upperBound(LocalBinding, locals, name, Name.order);
    while (end > 0) {
        end -= 1;
        const binding = locals[end];
        if (!std.mem.eql(u8, name.text, ast.tokenSlice(binding.token))) break;
        if (token <= binding.last) return binding;
    }
    return null;
}

pub fn localAliasTarget(items: *const Items.Items, sources: *const Sources, file: FileId, decl: Ast.TokenIndex) ?ItemId {
    const ast = &sources.files[@backingInt(file)].ast;
    const local = localAt(items, ast, file, decl + 1) orelse return null;
    if (local.token != decl + 1) return null;
    const init = local.init.unwrap() orelse return null;
    return resolveNode(items, sources, containerAt(items, sources, file, decl), file, init, 0);
}

fn containerAt(items: *const Items.Items, sources: *const Sources, file: FileId, token: Ast.TokenIndex) ItemId {
    const ast = &sources.files[@backingInt(file)].ast;
    var current = items.files[@backingInt(file)];
    while (innerContainer(items, ast, current, token)) |child| current = child;
    return current;
}

fn innerContainer(items: *const Items.Items, ast: *const Ast, container: ItemId, token: Ast.TokenIndex) ?ItemId {
    for (items.children[@backingInt(container)]) |child| {
        const item = items.get(child);
        if (item.kind != .type and item.kind != .namespace) continue;
        const body = item.type_expr orelse continue;
        if (ast.firstToken(body) <= token and token <= ast.lastToken(body)) return child;
    }
    return null;
}

const Binding = union(enum) {
    item: ItemId,
    local: struct { scope: ItemId, init: Ast.Node.Index },
};

fn bindingAt(items: *const Items.Items, sources: *const Sources, scope: ItemId, file: FileId, node: Ast.Node.Index) ?Binding {
    if (items.names[@backingInt(file)].member_names.contains(node)) return null;
    const ast = &sources.files[@backingInt(file)].ast;
    const token = ast.nodeMainToken(node);
    if (localAt(items, ast, file, token)) |local| {
        const init = local.init.unwrap() orelse return null;
        return .{ .local = .{ .scope = containerAt(items, sources, file, local.token), .init = init } };
    }
    return .{ .item = lookupName(items, scope, ast.tokenSlice(token)) orelse return null };
}

pub const ImportedMember = struct { module: []const u8, name: []const u8 };

pub fn importedMember(items: *const Items.Items, sources: *const Sources, holder: ItemId, expression: Ast.Node.Index) ?ImportedMember {
    const file = items.get(holder).file;
    const ast = &sources.files[@backingInt(file)].ast;
    var scope = holder;
    var node = syntax.ungroup(ast, expression);
    var member: ?Ast.TokenIndex = null;
    var hops: u32 = 0;
    while (true) switch (ast.nodeTag(node)) {
        .identifier => {
            if (hops >= max_hops) return null;
            hops += 1;
            switch (bindingAt(items, sources, scope, file, node) orelse return null) {
                .local => |local| {
                    scope = local.scope;
                    node = local.init;
                },
                .item => |id| {
                    const decl = items.get(id);
                    scope = decl.parent orelse return null;
                    node = decl.alias_of orelse return null;
                    if (!syntax.isConst(ast, ast.fullVarDecl(decl.decl).?)) return null;
                },
            }
        },
        .field_access => {
            if (member != null) return null;
            const base, const field = ast.nodeData(node).node_and_token;
            member = field;
            node = syntax.ungroup(ast, base);
        },
        else => {
            if (!syntax.isBuiltinNamed(ast, node, "@import")) return null;
            return .{
                .module = Imports.literalArgument(ast, node) orelse return null,
                .name = ast.tokenSlice(member orelse return null),
            };
        },
    };
}

pub fn resolveToLastAlias(items: *const Items.Items, sources: *const Sources, scope: ItemId, file: FileId, node: Ast.Node.Index) ?ItemId {
    var found = resolveOneHop(items, sources, scope, file, node, 0) orelse return null;
    var hops: u32 = 0;
    while (items.get(found).kind == .alias and hops < max_hops) : (hops += 1) {
        const alias = items.get(found);
        const value = alias.alias_of orelse return found;
        found = resolveOneHop(items, sources, alias.parent orelse return found, alias.file, value, 0) orelse return found;
    }
    return found;
}

fn resolveOneHop(items: *const Items.Items, sources: *const Sources, scope: ItemId, file: FileId, expression: Ast.Node.Index, hops: u32) ?ItemId {
    const ast = &sources.files[@backingInt(file)].ast;
    const node = syntax.ungroup(ast, expression);
    return switch (ast.nodeTag(node)) {
        .identifier => switch (bindingAt(items, sources, scope, file, node) orelse return null) {
            .item => |id| return id,
            .local => |local| {
                if (hops >= max_hops) return null;
                return resolveOneHop(items, sources, local.scope, file, local.init, hops + 1);
            },
        },
        .field_access => {
            const base_node, const name_token = ast.nodeData(node).node_and_token;
            const base = resolveNode(items, sources, scope, file, base_node, hops) orelse return null;
            return Items.lookup(items, base, ast.tokenSlice(name_token));
        },
        else => resolveNode(items, sources, scope, file, node, hops),
    };
}

pub fn chaseAlias(items: *const Items.Items, sources: *const Sources, item: ItemId) ?ItemId {
    if (items.get(item).kind != .alias) return item;
    return resolveAlias(items, sources, item, 0);
}

fn resolveAlias(items: *const Items.Items, sources: *const Sources, alias: ItemId, hops: u32) ?ItemId {
    if (hops >= max_hops) return null;
    const decl = items.get(alias);
    const scope = decl.parent orelse return null;
    const value = decl.alias_of orelse return null;
    return resolveNode(items, sources, scope, decl.file, value, hops + 1);
}

fn settle(items: *const Items.Items, sources: *const Sources, found: ItemId, hops: u32) ?ItemId {
    if (items.get(found).kind != .alias) return found;
    return resolveAlias(items, sources, found, hops);
}

fn resolveNode(items: *const Items.Items, sources: *const Sources, scope: ItemId, file: FileId, expression: Ast.Node.Index, hops: u32) ?ItemId {
    const ast = &sources.files[@backingInt(file)].ast;
    const node = syntax.ungroup(ast, expression);
    switch (ast.nodeTag(node)) {
        .identifier => switch (bindingAt(items, sources, scope, file, node) orelse return null) {
            .item => |id| return settle(items, sources, id, hops),
            .local => |local| {
                if (hops >= max_hops) return null;
                return resolveNode(items, sources, local.scope, file, local.init, hops + 1);
            },
        },
        .field_access => {
            const base_node, const name_token = ast.nodeData(node).node_and_token;
            const base = resolveNode(items, sources, scope, file, base_node, hops) orelse return null;
            const found = Items.lookup(items, base, ast.tokenSlice(name_token)) orelse return null;
            return settle(items, sources, found, hops);
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const name = ast.tokenSlice(ast.nodeMainToken(node));
            if (std.mem.eql(u8, name, "@This")) return scope;
            if (std.mem.eql(u8, name, "@import")) return importedFile(items, sources, file, node);
            return null;
        },
        else => return null,
    }
}

fn lookupName(items: *const Items.Items, scope: ItemId, name: []const u8) ?ItemId {
    var current: ?ItemId = scope;
    while (current) |container| : (current = items.get(container).parent) {
        for (items.children[@backingInt(container)]) |child| {
            const item = items.get(child);
            if (item.kind != .field and std.mem.eql(u8, item.name, name)) return child;
        }
    }
    return null;
}

fn importedFile(items: *const Items.Items, sources: *const Sources, file: FileId, node: Ast.Node.Index) ?ItemId {
    const ast = &sources.files[@backingInt(file)].ast;
    const name = Imports.literalArgument(ast, node) orelse return null;
    const target = sources.importTarget(file, name) orelse return null;
    return items.files[@backingInt(target)];
}

const testing = std.testing;
const Allocator = std.mem.Allocator;

const Loaded = struct { sources: Sources, items: Items.Items, main: FileId };

const modules = [_]Sources.NamedModule{.{ .name = "os", .path = "src/os/os.zig" }};

fn loadFixture(arena: Allocator, entries: []const Sources.Memory.Entry) !Loaded {
    const memory: Sources.Memory = .{ .entries = entries };
    var failure: Sources.Failure = .{};
    const sources = try Sources.load(arena, memory.reader(), "src/main.zig", &modules, &failure);
    const items = try Items.collect(arena, &sources);
    return .{ .sources = sources, .items = items, .main = sources.findFile("src/main.zig").? };
}

fn scopeAt(items: *const Items.Items, file: FileId, dotted: []const u8) ItemId {
    var current = items.files[@backingInt(file)];
    if (dotted.len == 0) return current;
    var parts = std.mem.splitScalar(u8, dotted, '.');
    while (parts.next()) |part| current = Items.lookup(items, current, part).?;
    return current;
}

fn pathOf(arena: Allocator, items: *const Items.Items, id: ItemId) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var current: ?ItemId = id;
    while (current) |c| : (current = items.get(c).parent) try parts.append(arena, items.get(c).name);
    std.mem.reverse([]const u8, parts.items);
    return std.mem.join(arena, ".", parts.items);
}

fn nodeWithSource(ast: *const Ast, text: []const u8) ?Ast.Node.Index {
    for (0..ast.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (std.mem.eql(u8, ast.getNodeSource(node), text)) return node;
    }
    return null;
}

fn lastNodeWithSource(ast: *const Ast, text: []const u8) ?Ast.Node.Index {
    var i = ast.nodes.len;
    while (i > 0) {
        i -= 1;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (std.mem.eql(u8, ast.getNodeSource(node), text)) return node;
    }
    return null;
}

const main_text =
    \\const std = @import("std");
    \\const b = @import("b.zig");
    \\const x = b;
    \\const Std = std.mem;
    \\pub const Outer = struct {
    \\    const Shared = struct {};
    \\    pub const Holder = struct {
    \\        const Inner = struct {};
    \\        const Self = @This();
    \\        const K = b.Key;
    \\        const Loop_a = Loop_b;
    \\        const Loop_b = Loop_a;
    \\        count: u8,
    \\        pub fn probes() void {
    \\            _ = Inner;
    \\            _ = Shared;
    \\            _ = Holder.Inner;
    \\            _ = Self;
    \\            _ = Self.Inner;
    \\            _ = @This();
    \\            _ = K;
    \\            _ = x.Thing;
    \\            _ = b.Thing;
    \\            _ = Loop_a;
    \\            _ = std.mem;
    \\            _ = Std;
    \\            _ = count;
    \\            _ = Thing;
    \\            _ = Holder.count;
    \\            _ = Inner.missing;
    \\            _ = @import("os");
    \\        }
    \\    };
    \\};
    \\
;

const b_text = "pub const Thing = struct {};\npub const Key = Thing;\n";

const Row = struct { scope: []const u8, expr: []const u8, expect: ?[]const u8 };

const rows = [_]Row{
    .{ .scope = "Outer.Holder", .expr = "Inner", .expect = "main.Outer.Holder.Inner" },
    .{ .scope = "Outer.Holder", .expr = "Shared", .expect = "main.Outer.Shared" },
    .{ .scope = "Outer", .expr = "Holder.Inner", .expect = "main.Outer.Holder.Inner" },
    .{ .scope = "Outer.Holder", .expr = "Holder.Inner", .expect = "main.Outer.Holder.Inner" },
    .{ .scope = "Outer.Holder", .expr = "Self", .expect = "main.Outer.Holder" },
    .{ .scope = "Outer.Holder", .expr = "Self.Inner", .expect = "main.Outer.Holder.Inner" },
    .{ .scope = "Outer.Holder", .expr = "@This()", .expect = "main.Outer.Holder" },
    .{ .scope = "Outer.Holder", .expr = "x.Thing", .expect = "b.Thing" },
    .{ .scope = "Outer.Holder", .expr = "b.Thing", .expect = "b.Thing" },
    .{ .scope = "Outer.Holder", .expr = "K", .expect = "b.Thing" },
    .{ .scope = "Outer.Holder", .expr = "Holder.count", .expect = "main.Outer.Holder.count" },
    .{ .scope = "Outer.Holder", .expr = "Loop_a", .expect = null },
    .{ .scope = "Outer.Holder", .expr = "std.mem", .expect = null },
    .{ .scope = "Outer.Holder", .expr = "Std", .expect = null },
    .{ .scope = "Outer.Holder", .expr = "count", .expect = null },
    .{ .scope = "Outer.Holder", .expr = "Thing", .expect = null },
    .{ .scope = "Outer.Holder", .expr = "Inner.missing", .expect = null },
    .{ .scope = "Outer.Holder", .expr = "@import(\"os\")", .expect = "os" },
};

test "resolvePath finds names in scope, through imports and aliases, and says unknown otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = main_text },
        .{ .path = "src/b.zig", .text = b_text },
        .{ .path = "src/os/os.zig", .text = "pub const Thing = struct {};\n" },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const ast = &sources.files[@backingInt(loaded.main)].ast;
    for (rows) |row| {
        errdefer std.debug.print("row: `{s}` in {s}\n", .{ row.expr, row.scope });
        const scope = scopeAt(items, loaded.main, row.scope);
        const node = nodeWithSource(ast, row.expr) orelse return error.TestNodeMissing;
        const got = resolvePath(items, sources, scope, loaded.main, node);
        if (row.expect) |expect| {
            const id = got orelse return error.TestExpectedItem;
            try testing.expectEqualStrings(expect, try pathOf(a, items, id));
        } else {
            try testing.expectEqual(@as(?ItemId, null), got);
        }
    }
}

test "chaseAlias follows re-exports and gives up on cycles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = main_text },
        .{ .path = "src/b.zig", .text = b_text },
        .{ .path = "src/os/os.zig", .text = "pub const Thing = struct {};\n" },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const b_file = sources.findFile("src/b.zig").?;

    const key = scopeAt(items, loaded.main, "Outer.Holder.K");
    const thing = scopeAt(items, b_file, "Thing");
    try testing.expectEqual(@as(?ItemId, thing), chaseAlias(items, sources, key));
    try testing.expectEqual(@as(?ItemId, thing), chaseAlias(items, sources, thing));
    const loop = scopeAt(items, loaded.main, "Outer.Holder.Loop_a");
    try testing.expectEqual(@as(?ItemId, null), chaseAlias(items, sources, loop));
}

const alias_main_text =
    \\const ns = @import("b.zig");
    \\pub fn run() void {
    \\    {
    \\        const T = ns.Thing;
    \\        _ = T;
    \\        var v: T.Inner = undefined;
    \\        _ = &v;
    \\        T.consume();
    \\    }
    \\}
    \\pub fn later() void {
    \\    _ = T.consume;
    \\}
    \\
;

const alias_b_text =
    \\pub const Thing = struct {
    \\    pub const Inner = struct {};
    \\    pub fn consume() void {}
    \\};
    \\
;

test "a function-local alias resolves a direct reference to what its initializer names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = alias_main_text },
        .{ .path = "src/b.zig", .text = alias_b_text },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const ast = &sources.files[@backingInt(loaded.main)].ast;
    const scope = scopeAt(items, loaded.main, "run");
    const node = nodeWithSource(ast, "T") orelse return error.TestNodeMissing;
    const id = resolvePath(items, sources, scope, loaded.main, node) orelse return error.TestExpectedItem;
    try testing.expectEqualStrings("b.Thing", try pathOf(a, items, id));
}

test "a call through a function-local alias resolves to the aliased function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = alias_main_text },
        .{ .path = "src/b.zig", .text = alias_b_text },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const ast = &sources.files[@backingInt(loaded.main)].ast;
    const scope = scopeAt(items, loaded.main, "run");
    const node = nodeWithSource(ast, "T.consume") orelse return error.TestNodeMissing;
    const id = resolvePath(items, sources, scope, loaded.main, node) orelse return error.TestExpectedItem;
    try testing.expectEqualStrings("b.Thing.consume", try pathOf(a, items, id));
}

test "an explicit type through a function-local alias resolves to the nested type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = alias_main_text },
        .{ .path = "src/b.zig", .text = alias_b_text },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const ast = &sources.files[@backingInt(loaded.main)].ast;
    const scope = scopeAt(items, loaded.main, "run");
    const node = nodeWithSource(ast, "T.Inner") orelse return error.TestNodeMissing;
    const id = resolvePath(items, sources, scope, loaded.main, node) orelse return error.TestExpectedItem;
    try testing.expectEqualStrings("b.Thing.Inner", try pathOf(a, items, id));
}

test "a function-local alias is unknown outside the block that declares it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = alias_main_text },
        .{ .path = "src/b.zig", .text = alias_b_text },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const ast = &sources.files[@backingInt(loaded.main)].ast;
    const scope = scopeAt(items, loaded.main, "later");
    const node = lastNodeWithSource(ast, "T.consume") orelse return error.TestNodeMissing;
    try testing.expectEqual(@as(?ItemId, null), resolvePath(items, sources, scope, loaded.main, node));
}

const alias_scope_main_text =
    \\const helper_ns = @import("helpers.zig");
    \\fn helper() void {}
    \\fn direct() void {
    \\    const Local = helper_ns;
    \\    _ = Local.helper;
    \\}
    \\fn Factory() type {
    \\    const Root = @This();
    \\    const H = helper_ns;
    \\    return struct {
    \\        const helper_ns = struct { pub fn helper() void {} };
    \\        pub fn run() void {
    \\            _ = Root.helper;
    \\            _ = H.helper;
    \\        }
    \\    };
    \\}
    \\
;

const alias_scope_helpers_text = "pub fn helper() void {}\n";

const AliasScopeRow = struct { scope: []const u8, expr: []const u8, expect: []const u8 };

const alias_scope_rows = [_]AliasScopeRow{
    .{ .scope = "direct", .expr = "Local.helper", .expect = "helpers.helper" },
    .{ .scope = "Factory.run", .expr = "Root.helper", .expect = "main.helper" },
    .{ .scope = "Factory.run", .expr = "H.helper", .expect = "helpers.helper" },
};

test "a function-local alias resolves its initializer in the container that declares it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try loadFixture(a, &.{
        .{ .path = "src/main.zig", .text = alias_scope_main_text },
        .{ .path = "src/helpers.zig", .text = alias_scope_helpers_text },
    });
    const items = &loaded.items;
    const sources = &loaded.sources;
    const ast = &sources.files[@backingInt(loaded.main)].ast;
    for (alias_scope_rows) |row| {
        errdefer std.debug.print("row: `{s}` in {s}\n", .{ row.expr, row.scope });
        const scope = scopeAt(items, loaded.main, row.scope);
        const node = nodeWithSource(ast, row.expr) orelse return error.TestNodeMissing;
        const id = resolvePath(items, sources, scope, loaded.main, node) orelse return error.TestExpectedItem;
        try testing.expectEqualStrings(row.expect, try pathOf(a, items, id));
    }
}
