const std = @import("std");
const session_id = @import("session_id.zig");
const catalog = @import("skills.zig");
const skill_reference = @import("skill_reference.zig");
const protocol = @import("protocol.zig");
const wire_request = @import("wire_request.zig");
const storage = @import("store.zig");
const agents_md_chain = @import("agents_md.zig");

pub fn initial(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, key: []const u8, configuration: *const wire_request.Configuration, home: ?[]const u8) !?*const storage.InitialSkills {
    var inherited: protocol.Bounded(protocol.max_workspace_bytes) = .{};
    if (try creationReplay(store, key, configuration, &inherited)) return null;
    return captureInitial(allocator, scratch_allocator, io, creationWorkspace(configuration, &inherited), home);
}

fn creationReplay(store: *storage.Store, key: []const u8, configuration: *const wire_request.Configuration, inherited: *protocol.Bounded(protocol.max_workspace_bytes)) !bool {
    return if (configuration.parent.state == .value)
        store.creationHint(key, configuration.parent.value.slice(), inherited)
    else
        store.commandExists(key);
}

fn creationWorkspace(configuration: *const wire_request.Configuration, inherited: *const protocol.Bounded(protocol.max_workspace_bytes)) []const u8 {
    return if (configuration.parent.state == .value) inherited.slice() else rootWorkspace(configuration);
}

pub fn rootWorkspace(configuration: *const wire_request.Configuration) []const u8 {
    return if (configuration.workspace.state == .value) configuration.workspace.value.slice() else "/";
}

pub fn captureInitial(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, workspace: []const u8, home: ?[]const u8) !*const storage.InitialSkills {
    const out = try allocator.create(storage.InitialSkills);
    var found: catalog.Catalog = .{ .entries = &.{} };
    out.* = try prepareInitial(allocator, scratch_allocator, io, workspace, home, &found);
    return out;
}

fn initialFailure(err: anyerror) error{OutOfMemory}!storage.InitialSkills {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return .unavailable;
}

fn prepareInitial(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, workspace: []const u8, home: ?[]const u8, found: *catalog.Catalog) !storage.InitialSkills {
    found.* = catalog.discoverWithScratch(allocator, scratch_allocator, io, workspace, home) catch |err| return initialFailure(err);
    return initialFromCatalog(allocator, found.*);
}

fn initialFromCatalog(allocator: std.mem.Allocator, found: catalog.Catalog) !storage.InitialSkills {
    const rendered = catalog.initialCatalog(allocator, found) catch |err| return initialFailure(err);
    return .{ .ready = .{ .encoded = rendered.encoded, .instruction = rendered.instruction } };
}

pub const Capture = storage.CapturedSkill;

pub fn unknownSession() Capture {
    return .{ .failed = .{ .code = .unknown_session, .bytes = "Rui could not use skills: unknown Session." } };
}

pub fn capture(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, session: []const u8, request: *const protocol.SkillRequest, home: ?[]const u8) !Capture {
    const state = store.readSkills(allocator, session) catch |err| switch (err) {
        error.SessionNotFound => return unknownSession(),
        else => return err,
    };
    return captureFrom(allocator, scratch_allocator, io, state.workspace.slice(), state.catalog, request, home, .{ .stored = .{ .store = store, .session = session } });
}

const Instructions = union(enum) {
    stored: struct { store: *storage.Store, session: []const u8 },
    latest: []const storage.AgentsMdLatest,
};

pub fn captureFrom(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, workspace: []const u8, advertised: catalog.Catalog, request: *const protocol.SkillRequest, home: ?[]const u8, instructions: Instructions) !Capture {
    switch (request.operation) {
        .invoke => {
            const requested_name = request.name orelse return .{ .failed = .{ .code = .unknown_skill, .bytes = "Skill invocation requires a name." } };
            const name = requested_name.slice();
            const selected = for (advertised.entries) |entry| {
                if (std.mem.eql(u8, entry.name, name)) break entry;
            } else return .{ .failed = .{ .code = .unknown_skill, .bytes = "No advertised skill has that name. Reload skills to refresh the catalog." } };
            const bytes = catalog.invocation(allocator, io, selected) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failed = try readFailure(@FieldType(Capture, "failed"), allocator, name, err) },
            };
            return .{ .invocation = bytes };
        },
        .reload => {
            const found = try reloadCatalog(allocator, scratch_allocator, io, workspace, home);
            if (found == .failed) return found;
            const agents_md = switch (instructions) {
                .stored => |source| try agents_md_chain.changed(allocator, scratch_allocator, io, source.store, source.session) orelse return unknownSession(),
                .latest => |latest| try agents_md_chain.changedSince(allocator, scratch_allocator, io, latest),
            };
            return .{ .reload = .{ .catalog = found.reload.catalog, .agents_md = agents_md } };
        },
    }
}

pub fn reloadCatalog(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, workspace: []const u8, home: ?[]const u8) !Capture {
    const found = catalog.discoverWithScratch(allocator, scratch_allocator, io, workspace, home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .{ .code = .skills_unavailable, .bytes = try std.fmt.allocPrint(allocator, "Rui could not reload skills: {s}. The previous catalog is unchanged.", .{@errorName(err)}) } },
    };
    return .{ .reload = .{ .catalog = found, .agents_md = &.{} } };
}

fn readFailure(comptime Failure: type, allocator: std.mem.Allocator, name: []const u8, err: anyerror) !Failure {
    return .{ .code = switch (err) {
        error.SkillFileTooLarge, error.SkillBatchTooLarge => .skill_file_too_large,
        error.InvalidUtf8 => .skill_text_invalid,
        else => .skill_file_unavailable,
    }, .bytes = try std.fmt.allocPrint(allocator, "Rui could not read skill {s}: {s}. The catalog was not changed.", .{ name, @errorName(err) }) };
}

pub const PreparedMessage = struct {
    initial: ?*const storage.InitialSkills = null,
    captured: ?storage.MessageCapture = null,
};

pub const Text = union(enum) {
    field: *const wire_request.ContentField,
    bytes: []const u8,
    parts: @import("InputCapture.zig").Loan,
    stored: struct { store: *storage.Store, session: []const u8, reference: storage.ContentReference },
};

pub fn prepareMessage(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, command: *const wire_request.MessageCommand, home: ?[]const u8) !*PreparedMessage {
    const text: Text = .{ .field = &command.text };
    const prepared = try allocator.create(PreparedMessage);
    prepared.* = .{};
    if (command.configuration) |*configuration| {
        const inherited = try allocator.create(protocol.Bounded(protocol.max_workspace_bytes));
        inherited.* = .{ .len = 0 };
        if (try creationReplay(store, command.key.slice(), configuration, inherited)) return prepared;
        prepared.* = try prepareCreation(allocator, scratch_allocator, io, creationWorkspace(configuration, inherited), home, text);
    } else {
        var workspace: protocol.Bounded(protocol.max_workspace_bytes) = .{ .len = 0 };
        switch (try store.messagePreflight(command.key.slice(), command.session.slice(), &workspace)) {
            .replay, .session_gone => return prepared,
            .fresh => {},
        }
        prepared.captured = try bindAt(allocator, io, store, command.session.slice(), &.{workspace.slice()}, text);
    }
    return prepared;
}

pub fn prepareCreation(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, workspace: []const u8, home: ?[]const u8, text: Text) !PreparedMessage {
    var found: catalog.Catalog = .{ .entries = &.{} };
    const initial_value = try allocator.create(storage.InitialSkills);
    initial_value.* = try prepareInitial(allocator, scratch_allocator, io, workspace, home, &found);
    if (initial_value.* == .unavailable) return .{ .initial = initial_value };
    return .{ .initial = initial_value, .captured = with(try bind(allocator, io, text, found), try agents_md_chain.candidates(allocator, io, &.{workspace}, .{})) };
}

fn bindAt(allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, session: []const u8, places: ?[]const []const u8, text: Text) !?storage.MessageCapture {
    const agents_md = try agents_md_chain.unshown(allocator, io, store, session, places, .{}) orelse return null;
    if (!try hasReferences(allocator, io, text)) return with(null, agents_md);
    const skills = store.readSkills(allocator, session) catch |err| switch (err) {
        error.SessionNotFound => return null,
        else => return err,
    };
    return with(try bind(allocator, io, text, skills.catalog), agents_md);
}

pub fn with(skills: ?storage.MessageCapture, agents_md: []const storage.AgentsMdCandidate) ?storage.MessageCapture {
    const value = skills orelse return if (agents_md.len == 0) null else .{ .bound = .{ .agents_md = agents_md } };
    return switch (value) {
        .failed => |failed| .{ .failed = .{ .skill = failed.skill, .bound = .{ .agents_md = agents_md } } },
        .bound => |bound| .{ .bound = .{ .skills = bound.skills, .agents_md = agents_md } },
    };
}

pub fn bind(allocator: std.mem.Allocator, io: std.Io, text: Text, found: catalog.Catalog) !?storage.MessageCapture {
    var binder: catalog.Selection = .{ .allocator = allocator, .found = found };
    defer binder.deinit();
    try eachReference(allocator, io, text, &binder);
    return readSelected(allocator, io, binder.selected.items);
}

pub const host: ?type = if (@import("build_options").bundled_tools) @This() else null;
pub const bundled_mail_files: @FieldType(storage.MailLoop, "files") = .{ .directories = mailDirectories, .capture = mailCapture };
pub const mail_files = if (host != null) bundled_mail_files else null;

fn mailDirectories(arena: std.mem.Allocator, io: std.Io, workspace: []const u8) ![]const []const u8 {
    return agents_md_chain.directoriesWithFiles(arena, io, &.{workspace});
}

fn mailCapture(arena: std.mem.Allocator, io: std.Io, entries: []const catalog.Entry, unseen: []const []const u8) !?storage.MessageCapture {
    return with(try readSelected(arena, io, entries), try agents_md_chain.read(arena, io, unseen, .{}));
}

fn readSelected(allocator: std.mem.Allocator, io: std.Io, selected: []const catalog.Entry) !?storage.MessageCapture {
    if (selected.len == 0) return null;
    const bound = try allocator.alloc(storage.BoundSkill, selected.len);
    var total: usize = 0;
    for (selected, bound) |entry, *skill| {
        const bytes = catalog.invocation(allocator, io, entry) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{ .failed = .{ .skill = try bindFailure(allocator, entry.name, err) } },
        };
        total += bytes.len;
        if (total > max_batch_body_bytes) return .{ .failed = .{ .skill = try bindFailure(allocator, entry.name, error.SkillBatchTooLarge) } };
        skill.* = .{ .name = entry.name, .bytes = bytes };
    }
    return .{ .bound = .{ .skills = bound } };
}

fn bindFailure(allocator: std.mem.Allocator, name: []const u8, err: anyerror) !storage.MessageSkillFailure {
    const failure = try readFailure(storage.MessageSkillFailure, allocator, name, err);
    return .{ .code = failure.code, .bytes = try std.fmt.allocPrint(allocator, "Rui could not read skill {s}: {s}.", .{ name, @errorName(err) }) };
}

pub fn hasReferences(allocator: std.mem.Allocator, io: std.Io, text: Text) !bool {
    var any: AnyReference = .{};
    try eachReference(allocator, io, text, &any);
    return any.found;
}

const AnyReference = struct {
    found: bool = false,
    fn visit(self: *AnyReference, _: []const u8) !bool {
        self.found = true;
        return false;
    }
};

fn eachReference(allocator: std.mem.Allocator, io: std.Io, text: Text, visitor: anytype) !void {
    var scanner: skill_reference.References = .{};
    switch (text) {
        .bytes => |bytes| for (bytes) |byte| if (scanner.feed(byte)) |name| if (!try visitor.visit(name)) return,
        .field => |field| if (field.borrowedBytes()) |bytes| {
            for (bytes) |byte| if (scanner.feed(byte)) |name| if (!try visitor.visit(name)) return;
        } else if (field.length != 0) {
            const range = field.sealedRange() orelse return error.MissingContentCapture;
            const buffer = try allocator.alloc(u8, protocol.content_window_bytes);
            defer allocator.free(buffer);
            var offset: u64 = 0;
            while (offset < range.length) {
                const size: usize = @intCast(@min(buffer.len, range.length - offset));
                const count = try range.file.readPositionalAll(io, buffer[0..size], range.offset + offset);
                if (count != size) return error.ContentLengthMismatch;
                for (buffer[0..count]) |byte| if (scanner.feed(byte)) |name| if (!try visitor.visit(name)) return;
                offset += count;
            }
        },
        .parts => |loan| {
            var cursor = loan.cursor();
            const buffer = try allocator.alloc(u8, protocol.content_window_bytes);
            defer allocator.free(buffer);
            while (try cursor.next()) |part| {
                if (part.kind != .text) continue;
                scanner = .{};
                var offset: u64 = 0;
                while (offset < part.range.length) {
                    const size: usize = @intCast(@min(buffer.len, part.range.length - offset));
                    const count = try part.range.file.readPositionalAll(io, buffer[0..size], part.range.offset + offset);
                    if (count != size) return error.ContentLengthMismatch;
                    for (buffer[0..count]) |byte| if (scanner.feed(byte)) |name| if (!try visitor.visit(name)) return;
                    offset += count;
                }
                if (scanner.finish()) |name| if (!try visitor.visit(name)) return;
                scanner = .{};
            }
        },
        .stored => |stored| {
            var reader: storage.ContentReader = undefined;
            reader.openReply(try stored.store.openSessionContent(stored.store.bindToRef(stored.session), stored.reference), true);
            defer reader.close();
            const buffer = try allocator.alloc(u8, protocol.content_window_bytes);
            defer allocator.free(buffer);
            var offset: u64 = 0;
            while (offset < stored.reference.length) {
                const count = try reader.read(offset, buffer[0..@intCast(@min(buffer.len, stored.reference.length - offset))]);
                if (count == 0) return error.ShortCanonicalRead;
                for (buffer[0..count]) |byte| if (scanner.feed(byte)) |name| if (!try visitor.visit(name)) return;
                offset += count;
            }
        },
    }
    if (scanner.finish()) |name| _ = try visitor.visit(name);
}

const max_batch_body_bytes = 1024 * 1024;

pub fn suggestions(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, scope: @import("skill_suggestions.zig").Scope, prefix: []const u8, home: ?[]const u8) !@import("skill_suggestions.zig").Page {
    if (prefix.len > 64 or !std.unicode.utf8ValidateSlice(prefix)) return error.InvalidPrefix;
    var memory: std.heap.ArenaAllocator = .init(scratch_allocator);
    defer memory.deinit();
    const found = switch (scope) {
        .session => |session| (try store.readSkills(memory.allocator(), session)).catalog,
        .workspace => |workspace| if (host != null) try catalog.discoverWithScratch(memory.allocator(), scratch_allocator, io, workspace, home) else return .{},
    };
    return selectSuggestions(allocator, found, prefix);
}

pub fn selectSuggestions(allocator: std.mem.Allocator, found: catalog.Catalog, prefix: []const u8) !@import("skill_suggestions.zig").Page {
    const suggestion = @import("skill_suggestions.zig");
    const commands = @import("slash_commands.zig");
    const completion = @import("skill_completion.zig");
    const Selected = struct { entry: catalog.Entry, matched: commands.Match };
    var selected: [suggestion.capacity]Selected = undefined;
    var retained: usize = 0;
    var count: usize = 0;
    var total: usize = 0;
    var revision: std.hash.Wyhash = .init(0);
    for (found.entries) |entry| {
        for ([_][]const u8{ entry.name, entry.description, entry.path }) |field| {
            var size: [8]u8 = undefined;
            std.mem.writeInt(u64, &size, field.len, .big);
            revision.update(&size);
            revision.update(field);
        }
        const matched = commands.match(prefix, entry.name, entry.description) orelse continue;
        total += 1;
        var at: usize = 0;
        while (at < retained and completion.order(selected[at].matched, selected[at].entry.name, matched, entry.name) != .gt) : (at += 1) {}
        if (at == selected.len) continue;
        const next = @min(retained + 1, selected.len);
        var move = next - 1;
        while (move > at) : (move -= 1) selected[move] = selected[move - 1];
        selected[at] = .{ .entry = entry, .matched = matched };
        retained = next;
    }
    const entries = try allocator.alloc(suggestion.Entry, @min(total, suggestion.capacity));
    var page: suggestion.Page = .{ .entries = entries[0..0], .revision = revision.final(), .total = total };
    errdefer {
        for (entries[0..count]) |entry| {
            allocator.free(entry.name);
            allocator.free(entry.description);
        }
        allocator.free(entries);
    }
    for (selected[0..retained]) |item| {
        const entry = item.entry;
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        const description = try allocator.dupe(u8, entry.description);
        entries[count] = .{ .name = name, .description = description };
        count += 1;
    }
    page.entries = entries;
    return page;
}

test "inline skills suggestions bound pages and retain prefix-independent revision" {
    const names = [_][]const u8{ "alpha", "beta", "delta" };
    var entries: [3]catalog.Entry = undefined;
    for (names, 0..) |name, i| entries[i] = .{ .name = name, .description = "description", .path = "/not-exported" };
    var all = try selectSuggestions(std.testing.allocator, .{ .entries = &entries }, "");
    defer all.deinit(std.testing.allocator);
    var filtered = try selectSuggestions(std.testing.allocator, .{ .entries = &entries }, "b");
    defer filtered.deinit(std.testing.allocator);
    try std.testing.expectEqual(all.revision, filtered.revision);
    try std.testing.expectEqual(@as(usize, 3), all.total);
    try std.testing.expectEqual(@as(usize, 1), filtered.total);
    try std.testing.expectEqualStrings("beta", filtered.entries[0].name);
}

test "inline skills suggestions use shared case-insensitive name and description ranking" {
    const entries = [_]catalog.Entry{
        .{ .name = "alpha", .description = "REView changes", .path = "/never-read" },
        .{ .name = "pre-review", .description = "Metadata", .path = "/never-read" },
        .{ .name = "review", .description = "Metadata", .path = "/never-read" },
        .{ .name = "reviewer", .description = "Metadata", .path = "/never-read" },
    };
    var page = try selectSuggestions(std.testing.allocator, .{ .entries = &entries }, "ReViEw");
    defer page.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), page.total);
    for (page.entries, [_][]const u8{ "review", "reviewer", "pre-review", "alpha" }) |entry, expected|
        try std.testing.expectEqualStrings(expected, entry.name);
}

test "inline skills suggestions retain late best ranks beyond page capacity" {
    const suggestion = @import("skill_suggestions.zig");
    var names: [suggestion.capacity][16]u8 = undefined;
    var entries: [suggestion.capacity + 2]catalog.Entry = undefined;
    for (&names, entries[0..names.len], 0..) |*name, *entry, index| entry.* = .{
        .name = try std.fmt.bufPrint(name, "earlier-{d:0>2}", .{index}),
        .description = "Review changes",
        .path = "/never-read",
    };
    entries[names.len] = .{ .name = "review", .description = "Metadata", .path = "/never-read" };
    entries[names.len + 1] = .{ .name = "reviewer", .description = "Metadata", .path = "/never-read" };
    var page = try selectSuggestions(std.testing.allocator, .{ .entries = &entries }, "REVIEW");
    defer page.deinit(std.testing.allocator);
    try std.testing.expectEqual(entries.len, page.total);
    try std.testing.expectEqual(suggestion.capacity, page.entries.len);
    try std.testing.expectEqualStrings("review", page.entries[0].name);
    try std.testing.expectEqualStrings("reviewer", page.entries[1].name);
    for (page.entries[2..], entries[0 .. suggestion.capacity - 2]) |actual, expected|
        try std.testing.expectEqualStrings(expected.name, actual.name);
}

test "inline skills suggestions use shared rank and lexical order regardless of catalog traversal at the page boundary" {
    const suggestion = @import("skill_suggestions.zig");
    const best = [_][]const u8{ "review", "review-a", "review-b", "a-review", "b-review" };
    var names: [suggestion.capacity][16]u8 = undefined;
    var entries: [best.len + suggestion.capacity]catalog.Entry = undefined;
    for (best, entries[0..best.len]) |name, *entry| entry.* = .{ .name = name, .description = "Metadata", .path = "/never-read" };
    for (&names, entries[best.len..], 0..) |*name, *entry, index| entry.* = .{
        .name = try std.fmt.bufPrint(name, "metadata-{d:0>2}", .{index}),
        .description = "REVIEW changes",
        .path = "/never-read",
    };
    var permuted: [entries.len]catalog.Entry = undefined;
    for ([_]usize{ suggestion.capacity - 1, suggestion.capacity, suggestion.capacity + 1, entries.len }) |total| {
        for (0..total) |rotation| for ([_]bool{ false, true }) |reverse| {
            for (permuted[0..total], 0..) |*entry, index| {
                const offset = if (reverse) total - 1 - index else index;
                entry.* = entries[(rotation + offset) % total];
            }
            var page = try selectSuggestions(std.testing.allocator, .{ .entries = permuted[0..total] }, "ReViEw");
            defer page.deinit(std.testing.allocator);
            try std.testing.expectEqual(total, page.total);
            try std.testing.expectEqual(@min(total, suggestion.capacity), page.entries.len);
            for (page.entries[0..best.len], best) |entry, expected| try std.testing.expectEqualStrings(expected, entry.name);
            for (page.entries[best.len..], 0..) |entry, index| {
                var expected: [16]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "metadata-{d:0>2}", .{index}), entry.name);
                try std.testing.expectEqualStrings("REVIEW changes", entry.description);
            }
        };
    }
}

test "inline skills bind the complete catalog beyond a truncated suggestion preview" {
    const skill_suggestions = @import("skill_suggestions.zig");
    var names: [skill_suggestions.capacity][16]u8 = undefined;
    var entries: [skill_suggestions.capacity + 1]catalog.Entry = undefined;
    for (&names, entries[0..names.len], 0..) |*name, *entry, index| entry.* = .{
        .name = try std.fmt.bufPrint(name, "earlier-{d:0>2}", .{index}),
        .description = "Preview",
        .path = "/never-read",
    };
    entries[entries.len - 1] = .{ .name = "review", .description = "Beyond the preview", .path = "/never-read" };
    const found: catalog.Catalog = .{ .entries = &entries };
    var preview = try selectSuggestions(std.testing.allocator, found, "");
    defer preview.deinit(std.testing.allocator);
    try std.testing.expectEqual(entries.len, preview.total);
    try std.testing.expectEqual(skill_suggestions.capacity, preview.entries.len);
    for (preview.entries) |entry| try std.testing.expect(!std.mem.eql(u8, "review", entry.name));
    for ([_][]const u8{ "/review this change", "/genuinely-unknown this change" }, [_][]const []const u8{ &.{"review"}, &.{} }) |text, expected| {
        const field: wire_request.ContentField = .{ .state = .value, .borrowed = text.ptr, .length = text.len };
        try expectBound(&field, found, expected);
    }
}

fn expectBound(text: *const wire_request.ContentField, found: catalog.Catalog, expected: []const []const u8) !void {
    var binder: catalog.Selection = .{ .allocator = std.testing.allocator, .found = found };
    defer binder.deinit();
    try eachReference(std.testing.allocator, std.testing.io, .{ .field = text }, &binder);
    try std.testing.expectEqual(expected.len, binder.selected.items.len);
    for (expected, binder.selected.items) |name, entry| try std.testing.expectEqualStrings(name, entry.name);
}

test "inline skills bind each catalog name a /name word names, once, in text order" {
    const entries = [_]catalog.Entry{
        .{ .name = "alpha", .description = "Metadata", .path = "/never-read" },
        .{ .name = "beta", .description = "Metadata", .path = "/never-read" },
        .{ .name = "tmp", .description = "Metadata", .path = "/never-read" },
    };
    const text = "use /beta, not /tmp/etc or /gamma; then /alpha and /beta again /tmp";
    const borrowed: wire_request.ContentField = .{ .state = .value, .borrowed = text.ptr, .length = text.len };
    try expectBound(&borrowed, .{ .entries = &entries }, &.{ "beta", "alpha", "tmp" });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const padding = protocol.content_window_bytes - 3;
    const file = try tmp.dir.createFile(std.testing.io, "text", .{ .read = true });
    defer file.close(std.testing.io);
    var bytes: [padding + " /alpha".len]u8 = undefined;
    @memset(bytes[0..padding], 'x');
    @memcpy(bytes[padding..], " /alpha");
    const prefix = "/beta ";
    try file.writeStreamingAll(std.testing.io, prefix);
    try file.writeStreamingAll(std.testing.io, &bytes);
    try file.writeStreamingAll(std.testing.io, " /tmp");
    const sealed: wire_request.ContentField = .{ .state = .value, .file = file, .offset = prefix.len, .length = bytes.len };
    try expectBound(&sealed, .{ .entries = &entries }, &.{"alpha"});
    const empty: wire_request.ContentField = .{ .state = .value };
    try expectBound(&empty, .{ .entries = &entries }, &.{});
}

test "inline skills refuse a Message whose bound files together exceed the body cap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const raw = try std.testing.allocator.alloc(u8, 600 * 1024);
    defer std.testing.allocator.free(raw);
    @memset(raw, 'x');
    for ([_][]const u8{ "first.md", "second.md" }) |name| {
        const file = try tmp.dir.createFile(std.testing.io, name, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, raw);
    }
    var first_path: [protocol.max_workspace_bytes]u8 = undefined;
    var second_path: [protocol.max_workspace_bytes]u8 = undefined;
    const entries = [_]catalog.Entry{
        .{ .name = "first", .description = "Metadata", .path = try std.fmt.bufPrint(&first_path, "{s}/first.md", .{root}) },
        .{ .name = "second", .description = "Metadata", .path = try std.fmt.bufPrint(&second_path, "{s}/second.md", .{root}) },
    };
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    for ([_]struct { text: []const u8, bound: usize }{ .{ .text = "/first", .bound = 1 }, .{ .text = "/second and /first", .bound = 0 } }) |case| {
        const text: wire_request.ContentField = .{ .state = .value, .borrowed = case.text.ptr, .length = case.text.len };
        const captured = (try bind(memory.allocator(), std.testing.io, .{ .field = &text }, .{ .entries = &entries })).?;
        if (case.bound == 0) {
            try std.testing.expectEqual(.skill_file_too_large, captured.failed.skill.code);
            try std.testing.expect(std.mem.indexOf(u8, captured.failed.skill.bytes, "first") != null);
        } else {
            try std.testing.expectEqual(case.bound, captured.bound.skills.len);
            try std.testing.expectEqualStrings("first", captured.bound.skills[0].name);
            try std.testing.expect(std.mem.endsWith(u8, captured.bound.skills[0].bytes, raw));
        }
    }
    const prose: wire_request.ContentField = .{ .state = .value, .borrowed = "/tmp/etc /month".ptr, .length = "/tmp/etc /month".len };
    try std.testing.expect(try bind(memory.allocator(), std.testing.io, .{ .field = &prose }, .{ .entries = &entries }) == null);
}

test "inline skills cap the bytes a Message saves, each file's framing included" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const raw = try std.testing.allocator.alloc(u8, max_batch_body_bytes / 2);
    defer std.testing.allocator.free(raw);
    @memset(raw, 'x');
    var paths: [2][protocol.max_workspace_bytes]u8 = undefined;
    var entries: [2]catalog.Entry = undefined;
    for ([_][]const u8{ "first", "second" }, &paths, &entries, [_]usize{ raw.len, raw.len - 16 }) |name, *path, *entry, size| {
        const file_name = try std.fmt.bufPrint(path, "{s}.md", .{name});
        const file = try tmp.dir.createFile(std.testing.io, file_name, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, raw[0..size]);
        entry.* = .{ .name = name, .description = "Metadata", .path = try std.fmt.bufPrint(path, "{s}/{s}.md", .{ root, name }) };
    }
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const text = "/first /second";
    const field: wire_request.ContentField = .{ .state = .value, .borrowed = text.ptr, .length = text.len };
    const captured = (try bind(memory.allocator(), std.testing.io, .{ .field = &field }, .{ .entries = &entries })).?;
    try std.testing.expectEqual(.skill_file_too_large, captured.failed.skill.code);
    try std.testing.expect(std.mem.indexOf(u8, captured.failed.skill.bytes, "second") != null);
    for ([_][]const u8{ "/first", "/second" }) |one| {
        const alone: wire_request.ContentField = .{ .state = .value, .borrowed = one.ptr, .length = one.len };
        const bound = (try bind(memory.allocator(), std.testing.io, .{ .field = &alone }, .{ .entries = &entries })).?.bound.skills;
        try std.testing.expectEqual(@as(usize, 1), bound.len);
        try std.testing.expect(bound[0].bytes.len <= max_batch_body_bytes);
    }
}

test "inline skills bind in time linear in the text's references" {
    var names: [4096][6]u8 = undefined;
    var entries: [names.len]catalog.Entry = undefined;
    for (&names, &entries, 0..) |*name, *entry, index| {
        _ = try std.fmt.bufPrint(name, "s{d:0>5}", .{index});
        entry.* = .{ .name = name, .description = "Metadata", .path = "/never-read" };
    }
    const text = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(text);
    var used: usize = 0;
    var next: usize = 0;
    while (used + " /s00000".len <= text.len) : (next = (next + 1) % names.len) {
        @memcpy(text[used..][0.." /s00000".len], " /" ++ names[next]);
        used += " /s00000".len;
    }
    @memset(text[used..], ' ');
    var binder: catalog.Selection = .{ .allocator = std.testing.allocator, .found = .{ .entries = &entries } };
    defer binder.deinit();
    const started = std.Io.Clock.awake.now(std.testing.io);
    try eachReference(std.testing.allocator, std.testing.io, .{ .bytes = text }, &binder);
    const elapsed = started.durationTo(std.Io.Clock.awake.now(std.testing.io)).toNanoseconds();
    std.debug.print("bind references={d} skills={d} ns={d}\n", .{ used / " /s00000".len, names.len, elapsed });
    try std.testing.expectEqual(names.len, binder.selected.items.len);
    for (binder.selected.items, &names) |entry, *name| try std.testing.expectEqualStrings(name, entry.name);
    try std.testing.expect(elapsed < 5 * std.time.ns_per_s);
}

test "inline skills initial render limits remain keyed refusals with ordinary configuration precedence" {
    const entries = try std.testing.allocator.alloc(catalog.Entry, catalog.max_entries + 1);
    defer std.testing.allocator.free(entries);
    const unavailable = try initialFromCatalog(std.testing.allocator, .{ .entries = entries });
    try std.testing.expect(unavailable == .unavailable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [protocol.max_store_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/catalog-limit.sqlite", .{root});
    var store: storage.Store = undefined;
    try @import("store.zig").opening.open(&store, std.testing.io, database, root);
    defer store.close() catch unreachable;
    var configuration = try storage.testingCompleteConfiguration("unused", "", root, "");
    var command: wire_request.MessageCommand = .{ .configuration = configuration.configuration, .text = .{ .state = .value, .length = 0, .digest = protocol.contentDigest("") } };
    try command.key.set("invalid-config-render-limit");
    const invalid = store.submitMessageWithInitialSkills(&command, null, &unavailable, .{});
    try std.testing.expect(invalid == .rejected);
    try std.testing.expectEqual(.invalid_model, invalid.rejected.code);
    try configuration.configuration.model.value.set("model-a");
    command.configuration = configuration.configuration;
    try command.key.set("valid-config-render-limit");
    const refused = store.submitMessageWithInitialSkills(&command, null, &unavailable, .{});
    try std.testing.expect(refused == .rejected);
    try std.testing.expectEqual(.skills_unavailable, refused.rejected.code);
    try std.testing.expect(!store.isFenced());
    var used: std.atomic.Value(u64) = .init(0);
    const bytes = try storage.testingSessionList(&store, &tmp, .{}, &used, 1);
    defer std.testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("sessions").?.array.items.len);
}

test "skills discovery at attached creation scans Home but not a missing project" {
    if (host == null) return error.SkipZigTest;
    try storage.testing.forEachEngine(struct {
        fn run(engine: *storage.testing.Case) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const root = try catalog.fixturePath(arena, tmp.dir);
            const home = try std.fs.path.join(arena, &.{ root, "account" });
            try tmp.dir.createDirPath(io, ".git");
            try catalog.fixtureSkill(tmp.dir, ".agents/skills/project-only", "project-only", "Project skill");
            try catalog.fixtureSkill(tmp.dir, "account/.agents/skills/home-only", "home-only", "Home skill");
            var store: storage.Store = undefined;
            try storage.testing.testingStore(engine, &store, &tmp, io);
            defer store.close() catch unreachable;
            var create = try storage.testingCompleteConfiguration("root", "", root, "model-a");
            const source = (try store.configure(&create, .{})).accepted.session;
            const fork = try storage.testing.forkWhole(&store, source.slice(), null, 1);
            for ([_][]const u8{ source.slice(), &fork }, 0..) |parent, i| {
                const origin = try store.readSkills(arena, parent);
                try std.testing.expectEqualStrings(if (i == 0) root else "", origin.workspace.slice());
                var child = try storage.testingCompleteConfiguration(if (i == 0) "with-origin" else "without-origin", "", root, "model-a");
                child.configuration.workspace = .{};
                child.configuration.parent.state = .value;
                try child.configuration.parent.value.set(parent);
                const captured = try initial(arena, std.testing.allocator, io, &store, child.key.slice(), &child.configuration, home);
                const result = try store.configureWithInitialSkills(&child, null, captured, .{});
                try std.testing.expect(result == .accepted);
                const saved = try store.readSkills(arena, result.accepted.session.slice());
                try std.testing.expectEqual(2 - i, saved.catalog.entries.len);
                try std.testing.expectEqualStrings("home-only", saved.catalog.entries[0].name);
                if (i == 0) try std.testing.expectEqualStrings("project-only", saved.catalog.entries[1].name);
                try std.testing.expect(try initial(arena, std.testing.allocator, io, &store, child.key.slice(), &child.configuration, home) == null);
            }
        }
    }.run);
}

test "skills creation capture shares one materialized catalog in the request arena" {
    const owner = @This();
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try catalog.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, ".git");
    const description = try allocator.alloc(u8, 4 * 1024);
    for (0..1024) |index| @memcpy(description[4 * index ..][0..4], "😀");
    defer allocator.free(description);
    var oracle: std.Io.Writer.Allocating = .init(allocator);
    defer oracle.deinit();
    try oracle.writer.writeAll("{\"entries\":[");
    const population = 128;
    for (0..population) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "dense-{d:0>4}", .{index});
        const directory = try std.fs.path.join(allocator, &.{ ".agents/skills", name });
        defer allocator.free(directory);
        try catalog.fixtureSkill(tmp.dir, directory, name, description);
        if (index != 0) try oracle.writer.writeByte(',');
        try oracle.writer.print("{{\"name\":\"{s}\",\"description\":\"{s}\",\"path\":\"{s}/{s}/SKILL.md\"}}", .{ name, description, root, directory });
    }
    try oracle.writer.writeAll("]}");
    var backing: catalog.TestHighWaterAllocator = .{ .child = allocator };
    var scratch: catalog.TestHighWaterAllocator = .{ .child = allocator };
    {
        var arena: std.heap.ArenaAllocator = .init(backing.allocator());
        defer arena.deinit();
        var requested = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const started = std.Io.Clock.awake.now(io);
        const captured = try owner.captureInitial(requested.allocator(), scratch.allocator(), io, root, null);
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        try std.testing.expect(captured.* == .ready);
        const ready = captured.ready;
        try std.testing.expectEqualStrings(oracle.written(), ready.encoded);
        const instruction = ready.instruction.?;
        try std.testing.expect(std.mem.endsWith(u8, instruction, ready.encoded));
        std.debug.print("creation capture: entries={d} json={d} requested={d} backing_peak={d} backing_live={d} scratch_peak={d} ns={d}\n", .{ population, ready.encoded.len, requested.allocated_bytes, backing.peak, backing.live, scratch.peak, elapsed });
        try std.testing.expectEqual(@intFromPtr(instruction.ptr) + instruction.len - ready.encoded.len, @intFromPtr(ready.encoded.ptr));
        const metadata = population * (@sizeOf(catalog.Entry) + "dense-0000".len + description.len + root.len + "/.agents/skills/dense-0000/SKILL.md".len);
        try std.testing.expect(requested.allocated_bytes < instruction.len + 2 * metadata);
        try std.testing.expectEqual(@as(usize, 0), scratch.live);
    }
    try std.testing.expectEqual(@as(usize, 0), backing.live);
    {
        var arenas: [4]std.heap.ArenaAllocator = undefined;
        for (&arenas) |*arena| arena.* = .init(backing.allocator());
        defer for (&arenas) |*arena| arena.deinit();
        var held: [4]*const @import("store.zig").InitialSkills = undefined;
        for (&arenas, &held) |*arena, *held_capture| held_capture.* = try owner.captureInitial(arena.allocator(), scratch.allocator(), io, root, null);
        for (held) |held_capture| try std.testing.expectEqualStrings(oracle.written(), held_capture.ready.encoded);
        std.debug.print("creation held captures: live_exchanges=4 backing_peak={d} backing_live={d}\n", .{ backing.peak, backing.live });
    }
    try std.testing.expectEqual(@as(usize, 0), backing.live);
}

test "skills invocation capture retains only final max-body bytes in the request arena" {
    const owner = @This();
    const store = @import("store.zig");
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try catalog.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, ".git");
    const directory = ".agents/skills/demo";
    try catalog.fixtureSkill(tmp.dir, directory, "demo", "metadata");
    var initial_memory: std.heap.ArenaAllocator = .init(allocator);
    defer initial_memory.deinit();
    const initial_skills = try owner.captureInitial(initial_memory.allocator(), allocator, io, root, null);
    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("capture-memory-create", "", root, "model-a");
    const session = (try database.configureWithInitialSkills(&create, null, initial_skills, .{})).accepted.session;
    const raw = try allocator.alloc(u8, catalog.max_skill_bytes);
    defer allocator.free(raw);
    @memset(raw, 'x');
    const header = "\xef\xbb\xbf---\r\nname: demo\r\ndescription: metadata\r\n---\r\n雪 e\xcc\x81\r\n";
    @memcpy(raw[0..header.len], header);
    @memcpy(raw[raw.len - 5 ..], "\r\n\n \n");
    try tmp.dir.writeFile(io, .{ .sub_path = directory ++ "/SKILL.md", .data = raw });
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}/SKILL.md", .{ root, directory });
    defer allocator.free(path);
    const expected = try std.fmt.allocPrint(allocator, "Skill file: \"{s}\"\n\n{s}", .{ path, raw });
    defer allocator.free(expected);
    var backing: catalog.TestHighWaterAllocator = .{ .child = allocator };
    {
        var arena: std.heap.ArenaAllocator = .init(backing.allocator());
        defer arena.deinit();
        var requested = std.testing.FailingAllocator.init(arena.allocator(), .{});
        var name: protocol.Bounded(64) = .{};
        try name.set("demo");
        const started = std.Io.Clock.awake.now(io);
        const captured = try owner.capture(requested.allocator(), allocator, io, &database, session.slice(), &.{ .operation = .invoke, .name = name }, null);
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        try std.testing.expect(captured == .invocation);
        try std.testing.expectEqualStrings(expected, captured.invocation);
        std.debug.print("invocation capture: raw={d} final={d} requested={d} backing_peak={d} backing_live={d} ns={d}\n", .{ raw.len, captured.invocation.len, requested.allocated_bytes, backing.peak, backing.live, elapsed });
        try std.testing.expect(requested.allocated_bytes < captured.invocation.len + 32 * 1024);
        try std.testing.expect(backing.peak < 2 * captured.invocation.len);
    }
    try std.testing.expectEqual(@as(usize, 0), backing.live);
    {
        var arenas: [4]std.heap.ArenaAllocator = undefined;
        for (&arenas) |*arena| arena.* = .init(backing.allocator());
        defer for (&arenas) |*arena| arena.deinit();
        var held: [4]owner.Capture = undefined;
        var name: protocol.Bounded(64) = .{};
        try name.set("demo");
        for (&arenas, &held) |*arena, *held_capture| held_capture.* = try owner.capture(arena.allocator(), allocator, io, &database, session.slice(), &.{ .operation = .invoke, .name = name }, null);
        for (held) |held_capture| try std.testing.expectEqualStrings(expected, held_capture.invocation);
        std.debug.print("invocation held captures: live_exchanges=4 backing_peak={d} backing_live={d}\n", .{ backing.peak, backing.live });
    }
    try std.testing.expectEqual(@as(usize, 0), backing.live);
}

test "CM-42 skill references are read from ordered text parts only" {
    const InputCapture = @import("InputCapture.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spool = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
    const index = try tmp.dir.createFile(std.testing.io, "index", .{ .read = true });
    var used: std.atomic.Value(u64) = .init(0);
    var input_capture: InputCapture = undefined;
    input_capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 100000 });
    defer input_capture.close();
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    const entries = [_]struct { bytes: []const u8, kind: InputCapture.Incoming }{
        .{ .bytes = "read /alpha", .kind = .text },
        .{ .bytes = jpeg, .kind = .{ .image = .{ .assertion = .jpeg } } },
        .{ .bytes = "/beta and /alpha", .kind = .text },
    };
    for (entries) |entry| {
        try input_capture.begin(entry.kind, entry.bytes.len);
        var offset: usize = 0;
        while (offset < entry.bytes.len) {
            var allowance = entry.bytes.len - offset;
            offset += try input_capture.append(entry.bytes[offset..], &allowance, false);
        }
        try input_capture.end();
    }
    const loan = try input_capture.seal();
    const Visitor = struct {
        output: std.Io.Writer,
        fn visit(self: *@This(), name: []const u8) !bool {
            try self.output.writeAll(name);
            try self.output.writeByte(' ');
            return true;
        }
    };
    var bytes: [100]u8 = undefined;
    var visitor: Visitor = .{ .output = .fixed(&bytes) };
    try eachReference(std.testing.allocator, std.testing.io, .{ .parts = loan }, &visitor);
    try std.testing.expectEqualStrings("alpha beta alpha ", visitor.output.buffered());
}

const ConfigureStep = union(enum) {
    read: storage.ClientRequest.Read,
    unknown,
    capture: []const u8,
    reload,
    latest,
    save,
};

pub fn configureStep(command: *const wire_request.ConfigureCommand, configuration: *const wire_request.Configuration, result: storage.ClientRequest.Result) ConfigureStep {
    const session = command.session.slice();
    switch (result) {
        .start => if (namesMalformed(session, configuration)) {
            if (command.reload_skills) return .unknown;
        } else if (session.len == 0 or command.reload_skills) return .{ .read = initialRead(command.key.slice(), session, configuration, command.reload_skills) },
        .child, .exists => {
            const workspace = initialWorkspace(result, configuration) orelse return .save;
            if (!command.reload_skills) return .{ .capture = workspace };
            if (session.len == 0) return .unknown;
            return .{ .read = .{ .skills = session } };
        },
        .skills => return .reload,
        .latest => return .latest,
        else => unreachable,
    }
    return .save;
}

fn namesMalformed(session: []const u8, config: ?*const wire_request.Configuration) bool {
    if (session.len != 0) return !session_id.valid(session);
    const settings = config orelse return false;
    return settings.parent.state == .value and !session_id.valid(settings.parent.value.slice());
}

fn initialRead(key: []const u8, session: []const u8, config: ?*const wire_request.Configuration, reload: bool) storage.ClientRequest.Read {
    const settings = config orelse return .{ .preflight = .{ .key = key, .session = session } };
    if (!reload and session.len == 0 and settings.parent.state == .value) return .{ .child = .{ .key = key, .session = settings.parent.value.slice() } };
    return .{ .exists = .{ .key = key, .session = session } };
}

fn initialWorkspace(result: storage.ClientRequest.Result, config: *const wire_request.Configuration) ?[]const u8 {
    return switch (result) {
        .child => result.child,
        .exists => if (result.exists) null else rootWorkspace(config),
        else => unreachable,
    };
}

fn messageText(command: *const wire_request.MessageCommand, parts: ?@import("InputCapture.zig").Loan) !Text {
    if ((command.text.state == .value) == (parts != null)) return error.InvalidMessage;
    return if (parts) |loan| .{ .parts = loan } else .{ .field = &command.text };
}

pub const MessagePreparation = struct {
    scan: agents_md_chain.Unshown,
    candidates: []const storage.AgentsMdCandidate = &.{},

    pub fn init(allocator: std.mem.Allocator) MessagePreparation {
        return .{ .scan = .init(allocator) };
    }

    pub fn deinit(self: *MessagePreparation) void {
        self.scan.deinit();
    }

    fn submit(request: *storage.ClientRequest, read: storage.ClientRequest.Read) !?PreparedMessage {
        try request.submitRead(read);
        return null;
    }

    pub fn advance(self: *MessagePreparation, request: *storage.ClientRequest, scratch: std.mem.Allocator, io: std.Io, home: ?[]const u8, command: *wire_request.MessageCommand, parts: ?@import("InputCapture.zig").Loan, result: storage.ClientRequest.Result) !?PreparedMessage {
        const alloc = request.arena();
        const session = command.session.slice();
        const text = try messageText(command, parts);
        if (host == null) return PreparedMessage{};
        var input: PreparedMessage = .{};
        switch (result) {
            .start => {
                if (namesMalformed(session, if (command.configuration) |*conf| conf else null)) return input;
                return submit(request, initialRead(command.key.slice(), session, if (command.configuration) |*conf| conf else null, false));
            },
            .child, .exists => if (initialWorkspace(result, &command.configuration.?)) |workspace| {
                input = try prepareCreation(alloc, scratch, io, workspace, home, text);
            },
            .preflight, .agents => {
                if (result == .preflight) {
                    const workspace = result.preflight orelse return input;
                    _ = try self.scan.prepare(io, &.{workspace}, .{});
                }
                switch (try self.scan.next()) {
                    .query => |query| return submit(request, .{ .agents = .{ .session = session, .query = query } }),
                    .files => |files| self.candidates = files,
                }
                if (try hasReferences(alloc, io, text)) return submit(request, .{ .skills = session });
                input.captured = with(null, self.candidates);
            },
            .skills => input.captured = with(try bind(alloc, io, text, result.skills.catalog), self.candidates),
            else => unreachable,
        }
        return input;
    }
};
