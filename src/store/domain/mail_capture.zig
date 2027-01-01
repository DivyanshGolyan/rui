const std = @import("std");
const transition = @import("../transition.zig");
const mail = @import("mail.zig");
const tree = @import("tree_mail.zig");
const commands = @import("command.zig");
const codec = @import("frozen_creation.zig");
const content = @import("content.zig");
const protocol = @import("../session_mail.zig");
const strings = @import("../../content_string.zig");

pub const Prepare = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .head = .{.always}, .payload = .{.raw}, .lookup = .{.branch}, .text = .{.raw} });
    pub const round_budget = 1;
    pub const begin: ?rounds.At = null;
    pub const commit: transition.Commit = .none;
    pub const Window = [2048]u8;
    pub const Source = union(enum) {
        pair: struct { key: *const protocol.Key, scratch: *mail.Scratch },
        held: protocol.Birth,
    };
    pub const Input = struct { source: Source, window: *Window };
    pub const Result = void;
    pub const Ordinary = error{};

    input: Input,
    row: tree.held_head.Result = null,
    text: content.Import = undefined,
    payload: content.Field.Present = undefined,
    offset: usize = 0,
    hash: @TypeOf(strings.hasher()) = strings.hasher(),

    pub fn step(p: *Prepare, r: *transition.Round(Prepare), ran: ?rounds.At) !transition.Next(Prepare) {
        const at = ran orelse {
            switch (p.input.source) {
                .pair => |pair| mail.queuePreview(r, pair.key[0..1], pair.scratch),
                .held => |*target| r.read(tree.held_head, .{ .target = &target.ref, .birth = target.id }, &p.row),
            }
            return .{ .round = .head };
        };
        const buffer = p.input.window;
        var arena = std.heap.FixedBufferAllocator.init(&.{});
        if (at == .head) {
            switch (p.input.source) {
                .pair => |pair| {
                    var out = [_]?mail.Preview{null};
                    try mail.finishPreview(pair.key[0..1], pair.scratch, &out);
                    const item = out[0] orelse return .{ .done = {} };
                    if (!item.fresh) return .{ .done = {} };
                    switch (item.kind) {
                        .message => {
                            if (item.value != .small or item.value.small != .bytes) return error.CorruptStore;
                            const req = try codec.decode(arena.allocator(), item.value.small.bytes, commands.MessagePost);
                            p.text = .{ .length = req.length, .digest = req.digest, .private = false };
                            content.lookupRetained(r, &p.text, req.content_id);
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
            const meta = p.payload.metadata;
            if (!meta.private or meta.form != 0 or meta.byte_length == 0 or meta.byte_length > buffer.len) return error.CorruptStore;
            try r.readRaw(p.payload.content_id, 0, buffer[0..meta.byte_length]);
            return .{ .round = .payload };
        }
        if (at == .payload) {
            const meta = p.payload.metadata;
            const bytes = buffer[0..meta.byte_length];
            if (!std.mem.eql(u8, &strings.digest(bytes), &meta.digest)) return error.CorruptStore;
            const frame = try codec.decode(arena.allocator(), bytes, commands.FrozenResult);
            const payload = try commands.endingPayload(&frame.facts);
            const answer = payload.answer orelse return .{ .done = {} };
            p.text = .{ .length = answer.length, .digest = answer.digest, .private = false };
            content.lookupRetained(r, &p.text, payload.content_id.?);
            return .{ .round = .lookup };
        }
        const saved = p.text.found orelse return .{ .done = {} };
        if (at == .text) {
            const size = @min(buffer.len, p.text.length - p.offset);
            p.hash.update(buffer[0..size]);
            p.offset += size;
        }
        if (p.offset < p.text.length) {
            try r.readRaw(saved.content_id.get(), p.offset, buffer[0..@min(buffer.len, p.text.length - p.offset)]);
            return .{ .round = .text };
        }
        if (!std.mem.eql(u8, &p.hash.finalResult(), &p.text.digest)) return error.CorruptStore;
        return .{ .done = {} };
    }
};
