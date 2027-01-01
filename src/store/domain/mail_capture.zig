const std = @import("std");
const transition = @import("../transition.zig");
const mail = @import("mail.zig");
const tree = @import("tree_mail.zig");
const commands = @import("command.zig");
const codec = @import("frozen_creation.zig");
const content = @import("content.zig");
const skills = @import("skills.zig");
const agents = @import("agents_md.zig");
const catalog = @import("../../skills.zig");
const protocol = @import("../session_mail.zig");
const strings = @import("../../content_string.zig");
const Key = @import("../session_mail.zig").Key;

pub fn message(arena: std.mem.Allocator, item: mail.Preview) !commands.MessagePost {
    if (item.value != .small or item.value.small != .bytes) return error.CorruptStore;
    return codec.decode(arena, item.value.small.bytes, commands.MessagePost);
}

const max_payload = 2048;
pub const Window = [max_payload]u8;

pub fn resultLength(handle: content.Field.Present) !usize {
    const meta = handle.metadata;
    if (!meta.private or meta.form != 0 or meta.byte_length == 0 or meta.byte_length > max_payload) return error.CorruptStore;
    return @intCast(meta.byte_length);
}

pub fn result(arena: std.mem.Allocator, handle: content.Field.Present, bytes: []const u8) !commands.Ending {
    if (!std.mem.eql(u8, &strings.digest(bytes), &handle.metadata.digest)) return error.CorruptStore;
    const frame = try codec.decode(arena, bytes, commands.FrozenResult);
    return commands.endingPayload(&frame.facts);
}

pub const Files = ?struct {
    directories: *const fn (std.mem.Allocator, std.Io, []const u8) anyerror![]const []const u8,
    capture: *const fn (std.mem.Allocator, std.Io, []const catalog.Entry, []const []const u8) anyerror!?skills.MessageCapture,
};

pub const Input = struct {
    io: std.Io,
    files: Files,
    source: union(enum) { pair: struct { key: *const Key, scratch: *mail.Scratch }, held: protocol.Birth },
    arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    reading: skills.Reading = undefined,
    row: tree.held_head.Result = null,
    text: ?content.Import = null,
    payload: content.Field.Present = undefined,
    offset: usize = 0,
    window: *Window,
    hash: @TypeOf(strings.hasher()) = strings.hasher(),
    scanner: @import("../../skill_reference.zig").References = .{},
    selection: catalog.Selection = undefined,
    dirs: []const []const u8 = &.{},
    unseen: std.ArrayList([]const u8) = .empty,
    shown: agents.captured.Result = null,
    captured: ?skills.MessageCapture = null,

    pub fn start(self: *Input, session: []const u8) void {
        self.reading = .{ .session = session, .allocator = self.arena.allocator() };
    }

    pub fn deinit(self: *Input) void {
        self.reading.deinit();
        self.arena.deinit();
    }
};

pub const Prepare = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .head = .{.always}, .payload = .{.raw}, .lookup = .{.branch}, .latest = .{.branch}, .window = .{.raw}, .text = .{.raw}, .directory = .{.paged} });
    pub const round_budget = 1;
    pub const begin: ?rounds.At = null;
    pub const commit: transition.Commit = .none;
    pub const Result = void;
    pub const Ordinary = error{OutOfMemory};
    input: *Input,

    pub fn step(self: *Prepare, r: *transition.Round(Prepare), ran: ?rounds.At) !transition.Next(Prepare) {
        const p = self.input;
        const arena = p.arena.allocator();
        const at = ran orelse {
            switch (p.source) {
                .pair => |pair| mail.queuePreview(r, pair.key[0..1], pair.scratch),
                .held => |*target| r.read(tree.held_head, .{ .target = &target.ref, .birth = target.id }, &p.row),
            }
            return .{ .round = .head };
        };
        if (at == .head) {
            switch (p.source) {
                .pair => |pair| {
                    var out = [_]?mail.Preview{null};
                    try mail.finishPreview(pair.key[0..1], pair.scratch, &out);
                    const item = out[0] orelse return .{ .done = {} };
                    if (!item.fresh) return .{ .done = {} };
                    switch (item.kind) {
                        .message => {
                            const req = try message(arena, item);
                            p.text = .{ .length = req.length, .digest = req.digest, .private = false };
                            content.lookupRetained(r, &p.text.?, req.content_id);
                            return .{ .round = .lookup };
                        },
                        .ending, .input => {
                            if (item.value != .retained) return error.CorruptStore;
                            p.payload = item.value.retained;
                        },
                        else => return .{ .done = {} },
                    }
                },
                .held => {
                    const row = p.row orelse return .{ .done = {} };
                    const field = try content.Field.maybe(row, "c") orelse return error.CorruptStore;
                    if (field != .present) return error.CorruptStore;
                    p.payload = field.present;
                },
            }
            try r.readRaw(p.payload.content_id, 0, p.window[0..try resultLength(p.payload)]);
            return .{ .round = .payload };
        }
        if (at == .payload) {
            const bytes = p.window[0..p.payload.metadata.byte_length];
            const payload = try result(arena, p.payload, bytes);
            if (!payload.wakes) return .{ .done = {} };
            if (payload.answer) |answer| {
                p.text = .{ .length = answer.length, .digest = answer.digest, .private = false };
                content.lookupRetained(r, &p.text.?, payload.content_id.?);
                return .{ .round = .lookup };
            }
        }
        if (p.files != null and at != .text and at != .directory) {
            if (at == .latest and !p.reading.found.get()) return .{ .done = {} };
            switch (try p.reading.step(r, switch (at) {
                .latest => .latest,
                .window => .window,
                else => null,
            })) {
                .round => |next| return .{ .round = if (next == .latest) .latest else .window },
                .read => |found| p.selection = .{ .allocator = arena, .found = found },
            }
        }
        if (at != .directory) {
            if (p.text) |text| if (text.found) |saved| {
                if (at == .text) {
                    const size = @min(p.window.len, text.length - p.offset);
                    p.hash.update(p.window[0..size]);
                    if (p.files != null) for (p.window[0..size]) |byte| if (p.scanner.feed(byte)) |name| {
                        _ = try p.selection.visit(name);
                    };
                    p.offset += size;
                }
                if (p.offset < text.length) {
                    try r.readRaw(saved.content_id.get(), p.offset, p.window[0..@min(p.window.len, text.length - p.offset)]);
                    return .{ .round = .text };
                }
                if (!std.mem.eql(u8, &p.hash.finalResult(), &text.digest)) return error.CorruptStore;
            };
            const files = p.files orelse return .{ .done = {} };
            if (p.scanner.finish()) |name| _ = try p.selection.visit(name);
            p.dirs = try files.directories(arena, p.io, p.reading.workspacePath());
        } else {
            if (p.shown == null) try p.unseen.append(arena, p.dirs[0]);
            p.dirs = p.dirs[1..];
        }
        if (p.dirs.len != 0) {
            r.read(agents.captured, .{ .session = p.reading.session, .directory_digest = agents.directoryDigest(p.dirs[0]) }, &p.shown);
            return .{ .round = .directory };
        }
        p.captured = try p.files.?.capture(arena, p.io, p.selection.selected.items, p.unseen.items);
        return .{ .done = {} };
    }
};
