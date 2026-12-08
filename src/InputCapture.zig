const std = @import("std");
const InputCapture = @This();
const ScratchBudget = @import("ScratchBudget.zig");
const content_string = @import("content_string.zig");
const custody = @import("content_custody.zig");
const parts = @import("input_parts.zig");
const media = @import("input_media.zig");
const Utf8 = @import("utf8_validation.zig").State;

io: std.Io,
resources: ?struct { spool: std.Io.File, index: std.Io.File, budget: ScratchBudget, charged: u64 = 0 },
limits: media.Limits = .{},
length: u64 = 0,
count: u32 = 0,
raw_image_bytes: u64 = 0,
digest: parts.Digest = .init(),
state: State = .building,
pending: ?Pending = null,

pub const window_bytes = 2048;

pub const Incoming = union(enum) {
    text,
    image: struct { assertion: ?media.Format = null, name: ?parts.Name = null },
};

const Pending = struct {
    offset: u64,
    length: u64,
    written: u64 = 0,
    unknown_length: bool = false,
    hash: std.crypto.hash.sha2.Sha256 = content_string.hasher(),
    kind: union(enum) { text: Utf8, image: struct { scanner: media.Scanner, name: ?parts.Name } },
};

/// Where the capture stands. Operations run only while it is `building`: a
/// refused operation fails it, and a successful `seal` settles it.
const State = enum { building, sealed, failed };

const Event = enum { refused, sealed };

/// The one decision table for `state`. A settled capture stays settled.
fn next(state: State, event: Event) State {
    return switch (state) {
        .building => switch (event) {
            .refused => .failed,
            .sealed => .sealed,
        },
        .sealed, .failed => state,
    };
}

fn apply(self: *InputCapture, event: Event) void {
    self.state = next(self.state, event);
}

pub fn init(self: *InputCapture, io: std.Io, spool: std.Io.File, index: std.Io.File, budget: ScratchBudget) void {
    self.* = .{ .io = io, .resources = .{ .spool = spool, .index = index, .budget = budget } };
}

pub fn close(self: *InputCapture) void {
    const resources = self.resources orelse return;
    resources.spool.close(self.io);
    resources.index.close(self.io);
    resources.budget.release(resources.charged);
    self.resources = null;
}

/// How a door answers a fault of its capture: the input the caller sent is at fault for these, so
/// the door hands the error to the Host's request-failure owner (`server.zig`'s `Exchange.fail`)
/// under this name, exactly as a live Message's parts are refused. A full scratch budget takes the
/// door-facing name live parts take, which that owner answers 507. Null means the fault is the
/// Host's own, which a door reports as a failed observation.
pub fn inputRefusal(err: anyerror) ?anyerror {
    switch (err) {
        error.ScratchCapacityExceeded, error.ScratchCapacityExhausted => return error.ScratchCapacityExhausted,
        error.TooManyInputParts, error.ContentTooLarge, error.InvalidUtf8 => return err,
        else => {},
    }
    // An image's rules are `input_media`'s, whatever door read the bytes.
    inline for (@typeInfo(media.Error).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return err;
    }
    return null;
}

pub fn begin(self: *InputCapture, kind: Incoming, length: u64) !void {
    return self.open(kind, length, false);
}

/// Begin a part whose length is not known until EOF. Text uses the same
/// bounded spool and UTF-8 validation as a known-length part. An image's
/// length is bounded by what remains of the image budget, and the caller must
/// validate its declared format with endImage before sealing.
pub fn beginUnknown(self: *InputCapture, kind: Incoming) !void {
    const length = switch (kind) {
        .text => content_string.max_bytes,
        .image => @min(self.limits.max_bytes -| self.raw_image_bytes, content_string.max_bytes),
    };
    return self.open(kind, length, true);
}

fn open(self: *InputCapture, kind: Incoming, length: u64, unknown_length: bool) !void {
    std.debug.assert(self.resources != null and self.state == .building and self.pending == null);
    errdefer self.apply(.refused);
    if (length > content_string.max_bytes) return error.ContentTooLarge;
    if (self.count >= parts.max_parts) return error.TooManyInputParts;
    _ = std.math.add(u64, self.length, length) catch return error.ContentTooLarge;
    const validator: @FieldType(Pending, "kind") = switch (kind) {
        .text => .{ .text = .{} },
        .image => |image| image: {
            const total = std.math.add(u64, self.raw_image_bytes, length) catch return error.ImageResourceLimit;
            if (total > self.limits.max_bytes) return error.ImageResourceLimit;
            break :image .{ .image = .{ .scanner = try .init(length, image.assertion, self.limits), .name = image.name } };
        },
    };
    self.pending = .{ .offset = self.length, .length = length, .unknown_length = unknown_length, .kind = validator };
}

pub fn append(self: *InputCapture, bytes: []const u8, allowance: *usize, cancelled: bool) !usize {
    std.debug.assert(self.resources != null and self.state == .building);
    errdefer self.apply(.refused);
    if (cancelled) return error.Canceled;
    try self.io.checkCancel();
    const pending = if (self.pending) |*pending| pending else return error.NoInputPart;
    const count = @min(bytes.len, allowance.*, window_bytes);
    if (count > pending.length - pending.written) {
        if (pending.unknown_length) return if (pending.kind == .image) error.ImageResourceLimit else error.ContentTooLarge;
        return error.ContentChanged;
    }
    if (count == 0) return 0;
    const selected = bytes[0..count];
    switch (pending.kind) {
        .text => |*text| try text.feed(selected),
        .image => |*image| {
            var scanner_allowance: usize = count;
            const read = try image.scanner.advance(selected, &scanner_allowance);
            std.debug.assert(read == count);
        },
    }
    const resources = &self.resources.?;
    if (!resources.budget.allocate(count)) return error.ScratchCapacityExceeded;
    resources.charged += count;
    try resources.spool.writePositionalAll(self.io, selected, pending.offset + pending.written);
    pending.hash.update(selected);
    pending.written += count;
    self.length += count;
    allowance.* -= count;
    return count;
}

pub fn end(self: *InputCapture) !void {
    return self.finishPart(null);
}

pub fn endImage(self: *InputCapture, assertion: media.Format) !void {
    errdefer self.apply(.refused);
    const pending = self.pending orelse return error.NoInputPart;
    if (pending.kind != .image) return error.InvalidInputPart;
    return self.finishPart(assertion);
}

fn finishPart(self: *InputCapture, assertion: ?media.Format) !void {
    std.debug.assert(self.resources != null and self.state == .building);
    errdefer self.apply(.refused);
    const pending = if (self.pending) |*pending| pending else return error.NoInputPart;
    if (pending.unknown_length and pending.kind == .image and assertion == null) return error.InvalidInputPart;
    if (pending.unknown_length) {
        pending.length = pending.written;
        if (pending.kind == .image) pending.kind.image.scanner.length = pending.written;
    } else if (pending.written != pending.length) return error.ContentChanged;
    const kind: parts.Kind = switch (pending.kind) {
        .text => |*text| if (text.complete()) .text else return error.InvalidUtf8,
        .image => |*image| image: {
            const metadata = try image.scanner.finish();
            if (assertion) |expected| if (metadata.format != expected) return error.ImageMimeMismatch;
            break :image .{ .image = .{ .media = metadata, .name = image.name } };
        },
    };
    const record: parts.Record = .{ .offset = pending.offset, .identity = .{ .length = pending.length, .digest = pending.hash.finalResult(), .kind = kind } };
    var bytes: [parts.Record.byte_length]u8 = undefined;
    record.encode(&bytes);
    const resources = &self.resources.?;
    if (!resources.budget.allocate(bytes.len)) return error.ScratchCapacityExceeded;
    resources.charged += bytes.len;
    try resources.index.writePositionalAll(self.io, &bytes, @as(u64, self.count) * parts.Record.byte_length);
    try self.digest.append(&record.identity);
    self.count += 1;
    if (kind == .image) self.raw_image_bytes += pending.length;
    self.pending = null;
}

pub fn seal(self: *InputCapture) !Loan {
    std.debug.assert(self.resources != null and self.state == .building);
    errdefer self.apply(.refused);
    if (self.pending != null) return error.IncompleteInput;
    if (self.count == 0) return error.EmptyInput;
    if (try self.resources.?.spool.length(self.io) != self.length or
        try self.resources.?.index.length(self.io) != @as(u64, self.count) * parts.Record.byte_length) return error.ContentChanged;
    const digest = try self.digest.finish();
    var single_text: ?Loan.TextIdentity = null;
    if (self.count == 1) {
        var bytes: [parts.Record.byte_length]u8 = undefined;
        if (try self.resources.?.index.readPositionalAll(self.io, &bytes, 0) != bytes.len) return error.ContentChanged;
        const record = try parts.Record.decode(&bytes);
        var identity = parts.Digest.init();
        try identity.append(&record.identity);
        if (!std.mem.eql(u8, &try identity.finish(), &digest)) return error.ContentChanged;
        if (record.identity.kind == .text) single_text = .{ .length = record.identity.length, .digest = record.identity.digest };
    }
    self.apply(.sealed);
    return .{ .capture = self, .digest = digest, .count = self.count, .single_text = single_text };
}

pub const Loan = struct {
    capture: *InputCapture,
    digest: [32]u8,
    count: u32,
    single_text: ?TextIdentity,

    pub const TextIdentity = struct { length: u64, digest: [32]u8 };

    pub fn cursor(self: Loan) Cursor {
        std.debug.assert(self.capture.resources != null and self.capture.state == .sealed);
        return .{ .loan = self };
    }
};

pub const Part = struct {
    range: custody.Range,
    kind: parts.Kind,
};

pub const Cursor = struct {
    loan: Loan,
    ordinal: u32 = 0,
    offset: u64 = 0,
    digest: parts.Digest = .init(),
    failed: bool = false,

    pub fn next(self: *Cursor) !?Part {
        if (self.failed) return error.ContentChanged;
        errdefer self.failed = true;
        const capture = self.loan.capture;
        std.debug.assert(capture.resources != null and capture.state == .sealed);
        if (self.loan.count != capture.count or self.loan.count == 0) return error.ContentChanged;
        if (self.ordinal == self.loan.count) return null;
        var bytes: [parts.Record.byte_length]u8 = undefined;
        const count = try capture.resources.?.index.readPositionalAll(capture.io, &bytes, @as(u64, self.ordinal) * parts.Record.byte_length);
        if (count != bytes.len) return error.ContentChanged;
        const record = try parts.Record.decode(&bytes);
        if (record.offset != self.offset) return error.ContentChanged;
        self.offset = std.math.add(u64, self.offset, record.identity.length) catch return error.ContentChanged;
        if (self.offset > capture.length) return error.ContentChanged;
        try self.digest.append(&record.identity);
        self.ordinal += 1;
        if (self.ordinal == self.loan.count) {
            if (self.offset != capture.length or !std.mem.eql(u8, &try self.digest.finish(), &self.loan.digest)) return error.ContentChanged;
            if (try capture.resources.?.spool.length(capture.io) != capture.length or
                try capture.resources.?.index.length(capture.io) != @as(u64, self.loan.count) * parts.Record.byte_length) return error.ContentChanged;
            if (self.loan.count == 1 and record.identity.kind == .text) {
                const text = self.loan.single_text orelse return error.ContentChanged;
                if (text.length != record.identity.length or !std.mem.eql(u8, &text.digest, &record.identity.digest)) return error.ContentChanged;
            } else if (self.loan.single_text != null) return error.ContentChanged;
        }
        return .{ .range = .{
            .file = capture.resources.?.spool,
            .offset = record.offset,
            .length = record.identity.length,
            .digest = record.identity.digest,
            .sealed_length = capture.length,
        }, .kind = record.identity.kind };
    }
};

fn testCapture(capture: *InputCapture, dir: std.Io.Dir, budget: ScratchBudget) !void {
    const spool = try dir.createFile(std.testing.io, "spool", .{ .read = true });
    errdefer spool.close(std.testing.io);
    try dir.deleteFile(std.testing.io, "spool");
    const index = try dir.createFile(std.testing.io, "index", .{ .read = true });
    errdefer index.close(std.testing.io);
    try dir.deleteFile(std.testing.io, "index");
    capture.init(std.testing.io, spool, index, budget);
}

test "input capture retains exact ordered ranges with one shared charge owner" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(17);
    var capture: InputCapture = undefined;
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 4096 });
    defer capture.close();
    for ([_][]const u8{ "before", "", "after\xc3\xa9" }) |text| {
        try capture.begin(.text, text.len);
        var at: usize = 0;
        while (at < text.len) {
            var allowance: usize = 1;
            at += try capture.append(text[at..], &allowance, false);
        }
        try capture.end();
    }
    var cursor = (try capture.seal()).cursor();
    for ([_][]const u8{ "before", "", "after\xc3\xa9" }) |expected| {
        const part = (try cursor.next()).?;
        try std.testing.expect(part.kind == .text);
        try std.testing.expectEqual(@as(u64, expected.len), part.range.length);
        var bytes: [32]u8 = undefined;
        const count = try part.range.file.readPositionalAll(std.testing.io, bytes[0..expected.len], part.range.offset);
        try std.testing.expectEqualSlices(u8, expected, bytes[0..count]);
        try std.testing.expectEqual(content_string.digest(expected), part.range.digest);
    }
    try std.testing.expect((try cursor.next()) == null);
    try std.testing.expectEqual(@as(u64, 17 + 13 + 3 * parts.Record.byte_length), used.load(.acquire));
    capture.close();
    capture.close();
    try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
}

test "input capture cancellation and metadata capacity failure release exact charges" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..4) |cut| {
        var used = std.atomic.Value(u64).init(23);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 26 });
        defer capture.close();
        try capture.begin(.text, 3);
        var allowance = cut;
        _ = try capture.append("abc", &allowance, false);
        if (cut != 3) {
            allowance = 1;
            try std.testing.expectError(error.Canceled, capture.append("x", &allowance, true));
        } else try std.testing.expectError(error.ScratchCapacityExceeded, capture.end());
        capture.close();
        try std.testing.expectEqual(@as(u64, 23), used.load(.acquire));
    }
}

test "input capture rejects incomplete text and empty sequences without leaking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(0);
    var capture: InputCapture = undefined;
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 4096 });
    try std.testing.expectError(error.EmptyInput, capture.seal());
    capture.close();
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 4096 });
    defer capture.close();
    try capture.begin(.text, 1);
    var allowance: usize = 1;
    _ = try capture.append("\xc3", &allowance, false);
    try std.testing.expectError(error.InvalidUtf8, capture.end());
    capture.close();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "input capture write failure retains the full charge until close" {
    const Probe = struct {
        fn write(_: ?*anyopaque, _: std.Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) std.Io.File.WritePositionalError!usize {
            return error.NoSpaceLeft;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(41);
    var capture: InputCapture = undefined;
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 512 });
    defer capture.close();
    var vtable = std.testing.io.vtable.*;
    vtable.fileWritePositional = Probe.write;
    capture.io.vtable = &vtable;
    try capture.begin(.text, 3);
    var allowance: usize = 3;
    try std.testing.expectError(error.NoSpaceLeft, capture.append("abc", &allowance, false));
    try std.testing.expectEqual(@as(u64, 44), used.load(.acquire));
    capture.close();
    try std.testing.expectEqual(@as(u64, 41), used.load(.acquire));
}

test "input capture metadata grows on disk rather than in per-part arrays" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(0);
    var capture: InputCapture = undefined;
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = parts.max_parts * parts.Record.byte_length });
    defer capture.close();
    for (0..parts.max_parts) |_| {
        try capture.begin(.text, 0);
        try capture.end();
    }
    var cursor = (try capture.seal()).cursor();
    var count: usize = 0;
    while (try cursor.next()) |part| {
        try std.testing.expectEqual(@as(u64, 0), part.range.length);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, parts.max_parts), count);
    try std.testing.expectEqual(@as(u64, parts.max_parts * parts.Record.byte_length), used.load(.acquire));
    capture.close();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "input capture preserves image only repeated and interleaved original bytes" {
    const first = @embedFile("testing/fixtures/input-baseline.jpg");
    const second = @embedFile("testing/fixtures/input-progressive.jpg");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_][]const []const u8{
        &.{first},
        &.{ first, first },
        &.{ "before", first, "", second, "after" },
    };
    for (cases) |inputs| {
        var used = std.atomic.Value(u64).init(0);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 8192 });
        defer capture.close();
        for (inputs) |input| {
            const image = input.len != 0 and input[0] == 0xff;
            try capture.begin(if (image) .{ .image = .{ .assertion = .jpeg, .name = try parts.displayName("unsafe<name>\n.jpg") } } else .text, input.len);
            var at: usize = 0;
            while (at < input.len) {
                var allowance: usize = 7;
                at += try capture.append(input[at..], &allowance, false);
            }
            try capture.end();
        }
        var cursor = (try capture.seal()).cursor();
        for (inputs) |expected| {
            const part = (try cursor.next()).?;
            var actual: [first.len]u8 = undefined;
            const count = try part.range.file.readPositionalAll(std.testing.io, actual[0..expected.len], part.range.offset);
            try std.testing.expectEqualSlices(u8, expected, actual[0..count]);
            if (expected.len != 0 and expected[0] == 0xff) {
                try std.testing.expect(part.kind == .image);
                try std.testing.expectEqual(media.Metadata{ .format = .jpeg, .width = 3, .height = 2 }, part.kind.image.media);
            } else try std.testing.expect(part.kind == .text);
        }
        try std.testing.expect((try cursor.next()) == null);
        capture.close();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    }
}

test "input capture resource rejection cannot seal a partial sequence" {
    const fixture = @embedFile("testing/fixtures/input-baseline.jpg");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(0);
    var capture: InputCapture = undefined;
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 8192 });
    defer capture.close();
    capture.limits.max_bytes = fixture.len * 2 - 1;
    try capture.begin(.{ .image = .{} }, fixture.len);
    var allowance: usize = fixture.len;
    _ = try capture.append(fixture, &allowance, false);
    try capture.end();
    try std.testing.expectError(error.ImageResourceLimit, capture.begin(.{ .image = .{} }, fixture.len));
    try std.testing.expectEqual(.failed, capture.state);
    capture.close();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "one captured Text retains exact legacy Content identity including empty bytes" {
    const cases = [_]struct { text: []const u8, digest: []const u8 }{
        .{ .text = "", .digest = "11fba2ec1cfcbd2a4453bc49eb07258f9742a754a795c7c3dba4fd05416f4528" },
        .{ .text = "word\n\x00é", .digest = "495d81e325c75724883b998045cec39f71d4857d852e101a59486ad08fe830bc" },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        var used = std.atomic.Value(u64).init(0);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 1024 });
        defer capture.close();
        try capture.begin(.text, case.text.len);
        var allowance: usize = case.text.len;
        _ = try capture.append(case.text, &allowance, false);
        try capture.end();
        const loan = try capture.seal();
        try std.testing.expectEqual(@as(u32, 1), loan.count);
        try std.testing.expectEqual(@as(u64, case.text.len), loan.single_text.?.length);
        var digest: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&digest, case.digest);
        try std.testing.expectEqual(digest, loan.single_text.?.digest);
        capture.close();
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    }
}

test "input cursor verifies its whole certificate before returning the last part" {
    const first = @embedFile("testing/fixtures/input-baseline.jpg");
    const second = @embedFile("testing/fixtures/input-progressive.jpg");
    const Damage = enum { semantic_metadata, short_range, wrong_offset, fewer_parts, more_parts, extra_record, truncated_record, sequence_digest, forged_text_identity };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (std.enums.values(Damage)) |damage| {
        var used = std.atomic.Value(u64).init(53);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 8192 });
        defer capture.close();
        for ([_][]const u8{ first, second }) |image| {
            try capture.begin(.{ .image = .{ .assertion = .jpeg } }, image.len);
            var allowance: usize = image.len;
            _ = try capture.append(image, &allowance, false);
            try capture.end();
        }
        var loan = try capture.seal();
        const index = capture.resources.?.index;
        var bytes: [parts.Record.byte_length]u8 = undefined;
        try std.testing.expectEqual(bytes.len, try index.readPositionalAll(std.testing.io, &bytes, parts.Record.byte_length));
        var record = try parts.Record.decode(&bytes);
        switch (damage) {
            .semantic_metadata, .short_range, .wrong_offset => {
                switch (damage) {
                    .semantic_metadata => record.identity.kind.image.media.width += 1,
                    .short_range => record.identity.length -= 1,
                    .wrong_offset => record.offset += 1,
                    else => unreachable,
                }
                record.encode(&bytes);
                try index.writePositionalAll(std.testing.io, &bytes, parts.Record.byte_length);
            },
            .fewer_parts => loan.count -= 1,
            .more_parts => loan.count += 1,
            .extra_record => try index.writePositionalAll(std.testing.io, &bytes, 2 * parts.Record.byte_length),
            .truncated_record => try index.setLength(std.testing.io, 2 * parts.Record.byte_length - 1),
            .sequence_digest => loan.digest[0] ^= 1,
            .forged_text_identity => loan.single_text = .{ .length = first.len + second.len, .digest = loan.digest },
        }
        var cursor = loan.cursor();
        if (damage != .fewer_parts and damage != .more_parts) {
            try std.testing.expect((try cursor.next()) != null);
        }
        try std.testing.expectError(error.ContentChanged, cursor.next());
        try std.testing.expectError(error.ContentChanged, cursor.next());
        capture.close();
        capture.close();
        try std.testing.expectEqual(@as(u64, 53), used.load(.acquire));
    }
}

test "input capture refuses a part beyond the maximum at begin" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(0);
    var capture: InputCapture = undefined;
    try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = (parts.max_parts + 1) * parts.Record.byte_length });
    defer capture.close();
    for (0..parts.max_parts) |_| {
        try capture.begin(.text, 0);
        try capture.end();
    }
    const charged = used.load(.monotonic);
    try std.testing.expectError(error.TooManyInputParts, capture.begin(.text, 0));
    try std.testing.expectEqual(charged, used.load(.monotonic));
    try std.testing.expectEqual(@as(u32, parts.max_parts), capture.count);
}

fn appendAll(capture: *InputCapture, bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        var allowance: usize = 7;
        at += try capture.append(bytes[at..], &allowance, false);
    }
}

fn runBeginKnown(capture: *InputCapture) anyerror!void {
    try capture.begin(.text, 0);
}

fn runBeginUnknownText(capture: *InputCapture) anyerror!void {
    try capture.beginUnknown(.text);
}

fn runBeginTooLarge(capture: *InputCapture) anyerror!void {
    try capture.begin(.text, content_string.max_bytes + 1);
}

fn runAppendCanceled(capture: *InputCapture) anyerror!void {
    try capture.begin(.text, 1);
    var allowance: usize = 1;
    _ = try capture.append("x", &allowance, true);
}

fn runEndInvalidUtf8(capture: *InputCapture) anyerror!void {
    try capture.begin(.text, 1);
    var allowance: usize = 1;
    _ = try capture.append("\xc3", &allowance, false);
    try capture.end();
}

fn runEndKnownEmptyText(capture: *InputCapture) anyerror!void {
    try capture.begin(.text, 0);
    try capture.end();
    _ = try capture.seal();
}

fn runEndUnknownImageNoMime(capture: *InputCapture) anyerror!void {
    try capture.beginUnknown(.{ .image = .{} });
    try appendAll(capture, @embedFile("testing/fixtures/input-baseline.jpg"));
    try capture.end();
}

fn runEndImageWrongMime(capture: *InputCapture) anyerror!void {
    try capture.beginUnknown(.{ .image = .{} });
    try appendAll(capture, @embedFile("testing/fixtures/input-baseline.jpg"));
    try capture.endImage(.png);
}

fn runEndImageAccepted(capture: *InputCapture) anyerror!void {
    try capture.beginUnknown(.{ .image = .{} });
    try appendAll(capture, @embedFile("testing/fixtures/input-baseline.jpg"));
    try capture.endImage(.jpeg);
    _ = try capture.seal();
}

fn runSealEmpty(capture: *InputCapture) anyerror!void {
    _ = try capture.seal();
}

fn runSealIncomplete(capture: *InputCapture) anyerror!void {
    try capture.begin(.text, 0);
    _ = try capture.seal();
}

fn runBeginPastPartCount(capture: *InputCapture) anyerror!void {
    for (0..parts.max_parts) |_| {
        try capture.begin(.text, 0);
        try capture.end();
    }
    try capture.begin(.text, 0);
}

fn runBeginPastImageBytes(capture: *InputCapture) anyerror!void {
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    capture.limits.max_bytes = jpeg.len * 2 - 1;
    try capture.begin(.{ .image = .{} }, jpeg.len);
    try appendAll(capture, jpeg);
    try capture.end();
    try capture.begin(.{ .image = .{} }, jpeg.len);
}

fn runAppendPastScratchBudget(capture: *InputCapture) anyerror!void {
    capture.resources.?.budget = capture.resources.?.budget.narrowed(2);
    try capture.begin(.text, 3);
    var allowance: usize = 3;
    _ = try capture.append("abc", &allowance, false);
}

test "ADM-37 capture state settles on the first refused operation or seal, which names what a door answers" {
    const Case = struct {
        name: []const u8,
        run: *const fn (*InputCapture) anyerror!void,
        refusal: ?anyerror,
        state: State,
        /// What a door answers for this refusal (`inputRefusal`): the error itself when the input
        /// the caller sent is at fault, and null when the fault is the Host's own.
        door: ?anyerror = null,
    };
    const cases = [_]Case{
        .{ .name = "known begin", .run = runBeginKnown, .refusal = null, .state = .building },
        .{ .name = "unknown text begin", .run = runBeginUnknownText, .refusal = null, .state = .building },
        .{ .name = "known empty text sealed", .run = runEndKnownEmptyText, .refusal = null, .state = .sealed },
        .{ .name = "unknown image with MIME sealed", .run = runEndImageAccepted, .refusal = null, .state = .sealed },
        .{ .name = "oversized begin", .run = runBeginTooLarge, .refusal = error.ContentTooLarge, .state = .failed, .door = error.ContentTooLarge },
        .{ .name = "canceled append", .run = runAppendCanceled, .refusal = error.Canceled, .state = .failed },
        .{ .name = "invalid UTF-8 end", .run = runEndInvalidUtf8, .refusal = error.InvalidUtf8, .state = .failed, .door = error.InvalidUtf8 },
        .{ .name = "unknown image without MIME", .run = runEndUnknownImageNoMime, .refusal = error.InvalidInputPart, .state = .failed },
        .{ .name = "unknown image wrong MIME", .run = runEndImageWrongMime, .refusal = error.ImageMimeMismatch, .state = .failed, .door = error.ImageMimeMismatch },
        .{ .name = "seal empty", .run = runSealEmpty, .refusal = error.EmptyInput, .state = .failed },
        .{ .name = "seal incomplete", .run = runSealIncomplete, .refusal = error.IncompleteInput, .state = .failed },
        .{ .name = "part count past the maximum", .run = runBeginPastPartCount, .refusal = error.TooManyInputParts, .state = .failed, .door = error.TooManyInputParts },
        .{ .name = "image bytes past the image budget", .run = runBeginPastImageBytes, .refusal = error.ImageResourceLimit, .state = .failed, .door = error.ImageResourceLimit },
        // A full shared budget is the Host's storage, answered under the door-facing name.
        .{ .name = "append past the scratch budget", .run = runAppendPastScratchBudget, .refusal = error.ScratchCapacityExceeded, .state = .failed, .door = error.ScratchCapacityExhausted },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var used: std.atomic.Value(u64) = .init(0);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = (parts.max_parts + 1) * parts.Record.byte_length });
        defer capture.close();
        if (case.refusal) |expected| {
            std.testing.expectError(expected, case.run(&capture)) catch |err| {
                std.debug.print("case {s}\n", .{case.name});
                return err;
            };
            std.testing.expectEqual(case.door, inputRefusal(expected)) catch |err| {
                std.debug.print("case {s}\n", .{case.name});
                return err;
            };
        } else case.run(&capture) catch |err| {
            std.debug.print("case {s}\n", .{case.name});
            return err;
        };
        std.testing.expectEqual(case.state, capture.state) catch |err| {
            std.debug.print("case {s}\n", .{case.name});
            return err;
        };
    }
    // Every image rule is `input_media`'s, so a door refuses the caller for each of them alike.
    inline for (@typeInfo(media.Error).error_set.error_names.?) |name| {
        try std.testing.expectEqual(@field(anyerror, name), inputRefusal(@field(anyerror, name)).?);
    }
}

test "ADM-22 streamed text capture matches known-length capture" {
    const large: [window_bytes + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "text\x00雪\n", &large }) |value| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var used: std.atomic.Value(u64) = .init(0);
        var known: InputCapture = undefined;
        try testCapture(&known, tmp.dir, .{ .used = &used, .limit = 16384 });
        defer known.close();
        try known.begin(.text, value.len);
        var at: usize = 0;
        while (at < value.len) {
            var allowance: usize = window_bytes;
            at += try known.append(value[at..], &allowance, false);
        }
        try known.end();
        const expected = try known.seal();
        var streamed: InputCapture = undefined;
        try testCapture(&streamed, tmp.dir, .{ .used = &used, .limit = 16384 });
        defer streamed.close();
        try streamed.beginUnknown(.text);
        at = 0;
        while (at < value.len) {
            var allowance: usize = 1;
            at += try streamed.append(value[at..], &allowance, false);
        }
        try streamed.end();
        const actual = try streamed.seal();
        try std.testing.expectEqualSlices(u8, &expected.digest, &actual.digest);
        var cursor = actual.cursor();
        const part = (try cursor.next()).?;
        try std.testing.expectEqual(@as(u64, value.len), part.range.length);
        try std.testing.expect((try cursor.next()) == null);
    }
}

test "SH-62 streamed image capture validates actual bytes and late MIME" {
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    for ([_]enum { accepted, wrong_mime, truncated, missing_mime }{ .accepted, .wrong_mime, .truncated, .missing_mime }) |scenario| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var used: std.atomic.Value(u64) = .init(0);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 100000 });
        defer capture.close();
        try capture.beginUnknown(.{ .image = .{} });
        const bytes = if (scenario == .truncated) jpeg[0 .. jpeg.len - 1] else jpeg;
        var at: usize = 0;
        while (at < bytes.len) {
            var allowance: usize = 7;
            at += try capture.append(bytes[at..], &allowance, false);
        }
        switch (scenario) {
            .accepted => {
                try capture.endImage(.jpeg);
                const loan = try capture.seal();
                var cursor = loan.cursor();
                const part = (try cursor.next()).?;
                try std.testing.expectEqual(@as(u64, jpeg.len), part.range.length);
                try std.testing.expectEqual(media.Format.jpeg, part.kind.image.media.format);
                try std.testing.expectEqualSlices(u8, &content_string.digest(jpeg), &part.range.digest);
                try std.testing.expect((try cursor.next()) == null);
            },
            .wrong_mime => try std.testing.expectError(error.ImageMimeMismatch, capture.endImage(.png)),
            .truncated => try std.testing.expectError(error.TruncatedImage, capture.endImage(.jpeg)),
            .missing_mime => try std.testing.expectError(error.InvalidInputPart, capture.end()),
        }
        if (scenario != .accepted) try std.testing.expectEqual(.failed, capture.state);
    }
    for ([_]usize{ jpeg.len - 1, jpeg.len }) |limit| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var used: std.atomic.Value(u64) = .init(0);
        var capture: InputCapture = undefined;
        try testCapture(&capture, tmp.dir, .{ .used = &used, .limit = 100000 });
        defer capture.close();
        capture.limits.max_bytes = limit;
        try capture.beginUnknown(.{ .image = .{} });
        var at: usize = 0;
        while (at < limit) {
            var allowance: usize = @min(window_bytes, limit - at);
            at += try capture.append(jpeg[at..limit], &allowance, false);
        }
        if (limit < jpeg.len) {
            var allowance: usize = 1;
            try std.testing.expectError(error.ImageResourceLimit, capture.append(jpeg[limit..], &allowance, false));
        } else {
            try capture.endImage(.jpeg);
            _ = try capture.seal();
        }
    }
}
