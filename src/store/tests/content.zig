const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const content_domain = @import("../domain/content.zig");
const store_testing = @import("../testing.zig");
const ContentReader = content_domain.ContentReader;
const ContentReference = content_domain.ContentReference;
const TestingReader = store_testing.TestingReader;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const testingContent = shared_fixtures.testingContent;

test "content reader owns the bounded result-delivery window" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(@as(usize, 4096), protocol.content_window_bytes);
            try std.testing.expectEqual(
                @as(usize, 64 * 1024),
                ContentReader.content_window_bytes,
            );

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const session = try configureTestSession(&storage, "configure-window");
            var text: [ContentReader.content_window_bytes + 17]u8 = undefined;
            for (&text, 0..) |*byte, index| byte.* = @intCast(index % 251);
            try submitTestMessage(
                &storage,
                &tmp,
                "window-message-source",
                "window-message",
                session.slice(),
                &text,
            );
            const reference = (try store_testing.observeCommandForTesting(&storage, "window-message")).kind.message.?.content.value.text;
            var reader: ContentReader = undefined;
            reader.open(try storage.openContent(storage.bind(), reference));
            defer reader.close();

            var window: [ContentReader.content_window_bytes]u8 = undefined;
            try std.testing.expectEqual(window.len, try reader.read(0, &window));
            try std.testing.expectEqualSlices(u8, text[0..window.len], &window);
            try std.testing.expectEqual(
                @as(usize, 17),
                try reader.read(window.len, &window),
            );
            try std.testing.expectEqualSlices(u8, text[window.len..], window[0..17]);
            try std.testing.expectEqual(@as(usize, 0), try reader.read(text.len, &window));
            try std.testing.expectError(
                error.RangeOutOfBounds,
                reader.read(text.len + 1, &window),
            );
            try std.testing.expectError(error.WindowTooLarge, reader.read(0, &text));
        }
    }.run);
}

test "external content import follows sealed descriptor custody" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const captured = "captured instructions";
            const replacement = "pathname replacement";
            const file = try tmp.dir.createFile(std.testing.io, "ingress", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, captured);
            try file.sync(std.testing.io);
            try tmp.dir.deleteFile(std.testing.io, "ingress");
            var replacement_file = try tmp.dir.createFile(std.testing.io, "ingress", .{});
            try replacement_file.writeStreamingAll(std.testing.io, replacement);
            replacement_file.close(std.testing.io);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var command = try completeConfiguration("sealed", "", workspace, "model-a");
            command.configuration.instructions = .{
                .state = .value,
                .file = file,
                .length = captured.len,
                .digest = protocol.contentDigest(captured),
            };
            defer command.removeTemporaryContent(std.testing.io) catch unreachable;
            const created_session_0_reply = try storage.configure(&command, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;

            const observation = try storage.inspectSessionForTesting(created_session_0.slice());
            var reader: ContentReader = undefined;
            reader.open(try storage.openContent(storage.bind(), observation.instructions));
            defer reader.close();
            var bytes: [captured.len]u8 = undefined;
            try std.testing.expectEqual(captured.len, try reader.read(0, &bytes));
            try std.testing.expectEqualStrings(captured, &bytes);
        }
    }.run);
}

test "external content identity is verified before canonical commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const captured = "captured instructions";
            const file = try tmp.dir.createFile(std.testing.io, "changed", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, captured);
            try file.sync(std.testing.io);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var command = try completeConfiguration("changed", "", workspace, "model-a");
            command.configuration.instructions = .{
                .state = .value,
                .file = file,
                .length = captured.len,
                .digest = protocol.contentDigest("different bytes"),
            };
            defer command.removeTemporaryContent(std.testing.io) catch unreachable;

            try std.testing.expect(try storage.configure(&command, .{}) == .infrastructure_failure);
            try std.testing.expectError(error.MultiLaneDispatchUnavailable, store_testing.observeCommandForTesting(&storage, "changed"));
        }
    }.run);
}

test "content verification failure rolls back new imports and deduplicated inputs" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            const Case = enum { digest, short, long, empty_digest, read_failure };
            inline for (.{ false, true }) |deduplicated| {
                inline for (std.meta.tags(Case)) |case| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                    const length: usize = if (case == .empty_digest) 0 else protocol.content_window_bytes * 2 + 17;

                    var initial = try completeConfiguration("initial", "", workspace, "model-a");
                    initial.configuration.instructions = try testingContent(&tmp, "original", 'a', length);
                    defer initial.removeTemporaryContent(std.testing.io) catch unreachable;
                    var session: protocol.Bounded(protocol.max_session_bytes) = .{};
                    if (deduplicated) {
                        const configured = try storage.configure(&initial, .{});
                        try std.testing.expect(configured == .accepted);
                        session = configured.accepted.session;
                    }
                    const content_count = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                    const command_count = try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{});
                    const revision_count = try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{});

                    var command = try completeConfiguration("invalid", session.slice(), workspace, "model-a");
                    command.configuration.instructions = try testingContent(&tmp, "invalid", 'b', length);
                    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
                    const content = &command.configuration.instructions;
                    switch (case) {
                        .digest => {
                            content.digest = initial.configuration.instructions.digest;
                        },
                        .short => content.length += 1,
                        .long => content.length -= 1,
                        .empty_digest => content.digest[0] ^= 1,
                        .read_failure => {
                            if (deduplicated) content.digest = initial.configuration.instructions.digest;
                        },
                    }
                    try std.testing.expect(try storage.configure(&command, .{ .content_read = case == .read_failure }) == .infrastructure_failure);
                    try std.testing.expectError(error.MultiLaneDispatchUnavailable, store_testing.observeCommandForTesting(&storage, "invalid"));
                    try std.testing.expectEqual(content_count, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                    try std.testing.expectEqual(command_count, try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{}));
                    try std.testing.expectEqual(revision_count, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
                    try std.testing.expectEqual(@as(u64, if (deduplicated) 1 else 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                }
            }
        }
    }.run);
}

test "a client's write that fails answers infrastructure_failure for every command and fault, and fences the Store" {
    try store_testing.forEachEngine(struct {
        const Request = @import("../client_request.zig");
        const Unit = @import("../lane_unit.zig").Unit;
        const Command = enum { configure, instructions, message, session_pin };

        fn notify(_: *anyopaque) void {}

        fn receive(request: *Request, units: []Unit) !Request.Result {
            while (request.state() == .waiting) {
                var moved = false;
                for (units) |*unit| {
                    if (!unit.receive(false)) continue;
                    unit.settleForTesting();
                    moved = true;
                }
                if (!moved) return error.TestUnexpectedResult;
            }
            return request.collect();
        }

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            for (std.enums.values(Command)) |kind| for ([_]store_core.Faults{ .{ .content_read = true }, .{ .content_import = true }, .{ .before_commit = true } }) |faults| {
                if (kind == .session_pin and !faults.before_commit) continue;
                if (kind == .configure and !faults.before_commit) continue;
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var cwd: [std.fs.max_path_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &cwd);
                const session = try configureTestSession(&storage, "faulted");
                var wake = try @import("../../DispatchWake.zig").init();
                defer wake.deinit();
                const units = try std.testing.allocator.alloc(Unit, storage.lanes().len);
                defer std.testing.allocator.free(units);
                for (storage.lanes(), units) |*lane, *unit| {
                    unit.* = .{ .lane = lane };
                    unit.attach(wake.sender());
                }
                defer for (units) |*unit| {
                    unit.stop();
                    unit.detach();
                };
                var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
                defer request.deinit();

                var configure = try completeConfiguration("write", "", workspace, "model-a");
                if (kind == .instructions) configure.configuration.instructions = try testingContent(&tmp, "instructions", 'b', 64);
                defer configure.removeTemporaryContent(std.testing.io) catch unreachable;
                const file = try tmp.dir.createFile(std.testing.io, "text", .{ .read = true });
                try file.writeStreamingAll(std.testing.io, "faulted text");
                var message = try store_testing.completeMessage("write", session.slice(), file, "faulted text");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                var pin: @import("../../command_input.zig").SessionPinCommand = .{};
                try pin.key.set("write");
                try pin.session.set(session.slice());

                switch (kind) {
                    .configure, .instructions => try request.write(.configure, &configure, .{ .committed = null, .initial = null, .reload = null, .preset = null, .receipt = null }, faults),
                    .message => try request.write(.message, &message, .{ .initial = null, .captured = null, .committed = null, .receipt = null, .parts = null }, faults),
                    .session_pin => try request.write(.session_pin, &pin, {}, faults),
                }
                switch (try receive(&request, units)) {
                    .configure => |reply| try std.testing.expect(reply == .infrastructure_failure),
                    .message => |reply| try std.testing.expect(reply == .infrastructure_failure),
                    .session_pin => |reply| try std.testing.expect(reply == .infrastructure_failure),
                    else => return error.TestUnexpectedResult,
                }
                try std.testing.expect(storage.isFenced());
            };
        }
    }.run);
}

test "content import reads once and rolls back sources that change during reading" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            const Probe = struct {
                const Change = enum { none, truncate, grow };
                var change: Change = .none;
                var bytes_read: usize = 0;

                fn read(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
                    const count = try std.testing.io.vtable.fileReadPositional(userdata, file, data, offset);
                    bytes_read += count;
                    if (offset == 0) switch (change) {
                        .none => {},
                        .truncate => file.setLength(std.testing.io, count) catch return error.Unexpected,
                        .grow => file.setLength(std.testing.io, protocol.content_window_bytes * 2 + 18) catch return error.Unexpected,
                    };
                    return count;
                }
            };
            for (std.meta.tags(Probe.Change)) |change| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var vtable = std.testing.io.vtable.*;
                vtable.fileReadPositional = Probe.read;
                storage.io.vtable = &vtable;
                Probe.change = change;
                Probe.bytes_read = 0;

                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var command = try completeConfiguration("read-probe", "", workspace, "model-a");
                const length = protocol.content_window_bytes * 2 + 17;
                command.configuration.instructions = try testingContent(&tmp, "source", 'q', length);
                defer command.removeTemporaryContent(std.testing.io) catch unreachable;
                if (change == .none) {
                    const created_session_0_reply = try storage.configure(&command, .{});
                    try std.testing.expect(created_session_0_reply == .accepted);
                    const created_session_0 = created_session_0_reply.accepted.session;
                    try std.testing.expectEqual(length, Probe.bytes_read);
                    Probe.bytes_read = 0;
                    try command.key.set("deduplicated");
                    command.session = created_session_0;
                    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
                    try std.testing.expectEqual(length, Probe.bytes_read);
                } else {
                    try std.testing.expect(try storage.configure(&command, .{}) == .infrastructure_failure);
                    try std.testing.expectError(error.MultiLaneDispatchUnavailable, store_testing.observeCommandForTesting(&storage, "read-probe"));
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id NOT IN (SELECT description_content_id FROM tool_record) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record)", .{}));
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{}));
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                }
            }
        }
    }.run);
}

test "content readers hold no decode window" {
    try std.testing.expect(@sizeOf(ContentReader) <= 512);
    try std.testing.expect(@sizeOf(TestingReader) <= 1024);
}

const ImportRange = struct {
    const transition = @import("../transition.zig");
    const custody = @import("../../content_custody.zig");
    pub const rounds = transition.rounds(.{ .lookup = .{.always}, .copy = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .lookup;
    pub const Input = struct { range: custody.Range, faults: store_core.Faults = .{} };
    pub const Result = u64;
    pub const Ordinary = error{};
    pub const Declined = error{};
    pub const Guards = error{};

    input: Input,
    value: content_domain.Import = undefined,
    id: u64 = 0,

    pub fn step(self: *ImportRange, r: *transition.Round(ImportRange), ran: ?rounds.At) !transition.Next(ImportRange) {
        if (ran == null) {
            self.value = .{ .length = self.input.range.length, .digest = self.input.range.digest, .private = false };
            content_domain.lookup(r, &self.value);
            return .{ .round = .lookup };
        }
        self.id = try content_domain.ContentCopy.savePart(r, std.testing.io, self.input.range, &self.value, self.input.faults) orelse return .{ .round = .copy };
        return .commit;
    }

    pub fn committed(self: *const ImportRange) Result {
        return self.id;
    }
};

test "sealed Content ranges import original binary bytes once without taking capture custody" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Capture = @import("../../InputCapture.zig");
            const jpeg = @embedFile("../../testing/fixtures/input-baseline.jpg");
            const transition = @import("../transition.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var open = true;
            defer if (open) storage.close() catch unreachable;
            var used = std.atomic.Value(u64).init(29);
            var capture: Capture = undefined;
            {
                const spool = try tmp.dir.createFile(std.testing.io, "range-spool", .{ .read = true });
                errdefer spool.close(std.testing.io);
                try tmp.dir.deleteFile(std.testing.io, "range-spool");
                const index = try tmp.dir.createFile(std.testing.io, "range-index", .{ .read = true });
                errdefer index.close(std.testing.io);
                try tmp.dir.deleteFile(std.testing.io, "range-index");
                capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 8192 });
            }
            defer capture.close();
            for ([_][]const u8{ "prefix\x00", jpeg, jpeg, "suffix" }) |bytes| {
                const image = bytes[0] == 0xff;
                try capture.begin(if (image) .{ .image = .{ .assertion = .jpeg } } else .text, bytes.len);
                var allowance: usize = bytes.len;
                try std.testing.expectEqual(bytes.len, try capture.append(bytes, &allowance, false));
                try capture.end();
            }
            var cursor = (try capture.seal()).cursor();
            _ = try cursor.next();
            const first = (try cursor.next()).?;
            const second = (try cursor.next()).?;
            try std.testing.expect(first.range.offset != 0 and first.range.offset != second.range.offset);
            const before = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            const charged = used.load(.acquire);
            const id = try transition.apply(storage.testingLane(), ImportRange, .{ .range = first.range }, .{});
            try std.testing.expectEqual(id, try transition.apply(storage.testingLane(), ImportRange, .{ .range = second.range }, .{}));
            try std.testing.expectEqual(before + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(charged, used.load(.acquire));
            _ = try cursor.next();
            try std.testing.expect((try cursor.next()) == null);
            capture.close();
            try std.testing.expectEqual(@as(u64, 29), used.load(.acquire));
            open = false;
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            open = true;
            var reader: ContentReader = undefined;
            reader.open(try storage.openContent(storage.bind(), .{ .length = jpeg.len, .digest = protocol.contentDigest(jpeg) }));
            defer reader.close();
            var actual: [jpeg.len]u8 = undefined;
            try std.testing.expectEqual(jpeg.len, try reader.read(0, &actual));
            try std.testing.expectEqualSlices(u8, jpeg, &actual);
        }
    }.run);
}

test "sealed Content range failures roll back raw rows and leave descriptor custody with the caller" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const custody = @import("../../content_custody.zig");
            const transition = @import("../transition.zig");
            const Damage = enum { offset, overflow, sealed_length, changed_bytes, read_failure, write_failure };
            for ([_]bool{ false, true }) |existing| {
                for (std.enums.values(Damage)) |damage| {
                    if (existing and damage == .write_failure) continue;
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const original = "prefix\x00raw\xffbytes!suffix";
                    const selected = original[7..17];
                    const file = try tmp.dir.createFile(std.testing.io, "range", .{ .read = true });
                    defer file.close(std.testing.io);
                    try tmp.dir.deleteFile(std.testing.io, "range");
                    try file.writePositionalAll(std.testing.io, original, 0);
                    var range: custody.Range = .{ .file = file, .offset = 7, .length = selected.len, .digest = protocol.contentDigest(selected), .sealed_length = original.len };
                    if (existing) _ = try transition.apply(storage.testingLane(), ImportRange, .{ .range = range }, .{});
                    var faults: store_core.Faults = .{};
                    switch (damage) {
                        .offset => range.offset += 1,
                        .overflow => range.offset = std.math.maxInt(u64),
                        .sealed_length => range.sealed_length -= 1,
                        .changed_bytes => try file.writePositionalAll(std.testing.io, "?", range.offset),
                        .read_failure => faults.content_read = true,
                        .write_failure => faults.content_import = true,
                    }
                    const before = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                    const expected = switch (damage) {
                        .read_failure => error.InjectedContentReadFailure,
                        .write_failure => error.InjectedContentImportFailure,
                        else => error.ContentChanged,
                    };
                    try std.testing.expectError(expected, transition.apply(storage.testingLane(), ImportRange, .{ .range = range, .faults = faults }, .{}));
                    try std.testing.expectEqual(before, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                    try std.testing.expect(storage.isFenced());
                    try std.testing.expectEqual(@as(u64, original.len), try file.length(std.testing.io));
                }
            }
        }
    }.run);
}

const ImportSequence = struct {
    const transition = @import("../transition.zig");
    const capture = @import("../../InputCapture.zig");
    pub const rounds = transition.rounds(.{ .lookup = .{.paged} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .lookup;
    pub const Input = capture.Loan;
    pub const Result = u64;
    pub const Ordinary = error{};
    pub const Declined = error{};
    pub const Guards = error{};

    input: Input,
    cursor: ?capture.Cursor = null,
    part: capture.Part = undefined,
    value: content_domain.Import = undefined,
    imported: u64 = 0,

    pub fn step(self: *ImportSequence, r: *transition.Round(ImportSequence), ran: ?rounds.At) !transition.Next(ImportSequence) {
        if (ran != null) {
            _ = try content_domain.ContentCopy.savePart(r, std.testing.io, self.part.range, &self.value, .{}) orelse return .{ .round = .lookup };
            self.imported += 1;
        } else self.cursor = self.input.cursor();
        self.part = (try self.cursor.?.next()) orelse return .commit;
        self.value = .{ .length = self.part.range.length, .digest = self.part.range.digest, .private = false };
        content_domain.lookup(r, &self.value);
        return .{ .round = .lookup };
    }

    pub fn committed(self: *const ImportSequence) Result {
        return self.imported;
    }
};

test "sequential Content ranges exceed the small import memo and deduplicate within one transaction" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const capture_type = @import("../../InputCapture.zig");
            const transition = @import("../transition.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var used: std.atomic.Value(u64) = .init(0);
            var capture: capture_type = undefined;
            {
                const spool = try tmp.dir.createFile(std.testing.io, "sequence-spool", .{ .read = true });
                errdefer spool.close(std.testing.io);
                const index = try tmp.dir.createFile(std.testing.io, "sequence-index", .{ .read = true });
                errdefer index.close(std.testing.io);
                try tmp.dir.deleteFile(std.testing.io, "sequence-spool");
                try tmp.dir.deleteFile(std.testing.io, "sequence-index");
                capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 8192 });
            }
            defer capture.close();
            const bytes = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 0, 7 };
            for (bytes) |byte| {
                try capture.begin(.text, 1);
                var allowance: usize = 1;
                try std.testing.expectEqual(@as(usize, 1), try capture.append(&.{byte}, &allowance, false));
                try capture.end();
            }
            const loan = try capture.seal();
            const before = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            const charged = used.load(.acquire);
            try std.testing.expectEqual(@as(u64, bytes.len), try transition.apply(storage.testingLane(), ImportSequence, loan, .{}));
            try std.testing.expectEqual(before + 8, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(charged, used.load(.acquire));
            capture.close();
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            for (0..8) |index| {
                const expected = [_]u8{@intCast(index)};
                var reader: ContentReader = undefined;
                reader.open(try storage.openContent(storage.bind(), .{ .length = 1, .digest = protocol.contentDigest(&expected) }));
                defer reader.close();
                var actual: [1]u8 = undefined;
                try std.testing.expectEqual(@as(usize, 1), try reader.read(0, &actual));
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            }
        }
    }.run);
}

const CompoundSave = struct {
    const transition = @import("../transition.zig");
    const compound = @import("../domain/content_parts.zig");
    pub const rounds = transition.rounds(.{ .input = .{.paged} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .input;
    pub const Input = struct { source: compound.Source, saving: *compound.Saving };
    pub const Result = compound.Saved;
    pub const Ordinary = error{};
    pub const Declined = error{};
    pub const Guards = error{};
    input: Input,
    saved: Result = undefined,

    pub fn step(self: *CompoundSave, r: *transition.Round(CompoundSave), ran: ?rounds.At) !transition.Next(CompoundSave) {
        if (ran == null) self.input.saving.* = try .init(self.input.source);
        return switch (try self.input.saving.step(r, std.testing.io, r.faults())) {
            .round => .{ .round = .input },
            .saved => |saved| result: {
                self.saved = saved;
                break :result .commit;
            },
        };
    }

    pub fn committed(self: *const CompoundSave) Result {
        return self.saved;
    }
};

fn checkCompoundCorruption(case: *store_testing.Case, wrong_form: bool) !void {
    const capture_type = @import("../../InputCapture.zig");
    const compound = @import("../domain/content_parts.zig");
    const transition = @import("../transition.zig");
    const store_access = @import("../access.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var used: std.atomic.Value(u64) = .init(0);
    var captured: capture_type = undefined;
    const spool = try tmp.dir.createFile(std.testing.io, "compound-spool", .{ .read = true });
    const index = try tmp.dir.createFile(std.testing.io, "compound-index", .{ .read = true });
    try tmp.dir.deleteFile(std.testing.io, "compound-spool");
    try tmp.dir.deleteFile(std.testing.io, "compound-index");
    captured.init(std.testing.io, spool, index, .{ .used = &used, .limit = 8192 });
    defer captured.close();
    for ([_][]const u8{ "one", "two" }) |bytes| {
        try captured.begin(.text, bytes.len);
        var allowance = bytes.len;
        _ = try captured.append(bytes, &allowance, false);
        try captured.end();
    }
    const loan = try captured.seal();
    var saving: compound.Saving = undefined;
    const saved = try transition.apply(storage.testingLane(), CompoundSave, .{ .source = .{ .captured = loan }, .saving = &saving }, .{});
    try std.testing.expect(saved.reference == .parts);
    const again = try transition.apply(storage.testingLane(), CompoundSave, .{ .source = .{ .captured = loan }, .saving = &saving }, .{});
    try std.testing.expectEqual(saved.content_id, again.content_id);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1 AND form=1", .{saved.content_id}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM content_part WHERE content_id=?1", .{saved.content_id}));
    {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var a: store_access.Access(.read, error{}) = .open(&entry);
        defer a.deinit();
        var cursor: compound.Cursor = undefined;
        cursor.init(.{ .content_id = saved.content_id, .reference = saved.reference });
        try std.testing.expectEqual(@as(u32, 0), (try entry.finish(error{}, cursor.next(&a))).?.ordinal);
        try std.testing.expectEqual(@as(u32, 1), (try entry.finish(error{}, cursor.next(&a))).?.ordinal);
        try std.testing.expect((try entry.finish(error{}, cursor.next(&a))) == null);
    }
    if (wrong_form) {
        try store_testing.exec(&storage, "UPDATE content SET form=0 WHERE content_id=?1", .{saved.content_id});
        var reader: ContentReader = undefined;
        reader.open(try storage.openContent(storage.bind(), saved.reference.parts));
        defer reader.close();
        var buffer: [128]u8 = undefined;
        try std.testing.expectError(error.CorruptStore, reader.read(0, &buffer));
    } else {
        try store_testing.exec(&storage, "DELETE FROM content_part WHERE content_id=?1 AND ordinal=1", .{saved.content_id});
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var a: store_access.Access(.read, error{}) = .open(&entry);
        defer a.deinit();
        var cursor: compound.Cursor = undefined;
        cursor.init(.{ .content_id = saved.content_id, .reference = saved.reference });
        try std.testing.expectError(error.CorruptStore, entry.finish(error{}, cursor.next(&a)));
    }
    try std.testing.expect(storage.isFenced());
}

test "compound Content saves once and fences a deleted index row" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try checkCompoundCorruption(case, false);
        }
    }.run);
}

test "reading a manifest under bytes form fences" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try checkCompoundCorruption(case, true);
        }
    }.run);
}

const Payload = enum { message, captured, action, record };

fn expectPagedPayload(kind: Payload) !void {
    const chunk: usize = @import("../schema.zig").content_chunk_bytes;
    const queue = @import("../pass_plan.zig").capacity(.write) * chunk;
    const packet = @import("../wire/mysql_connection.zig").batch_bytes / 2;
    const bytes = try std.testing.allocator.alloc(u8, packet + 1);
    defer std.testing.allocator.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @intCast('a' + i % 26);
    for ([_]usize{ packet, queue - 1, queue + 1, packet - 4096, packet + 1, 2 * chunk - 1024, 2 * chunk + 1024, chunk / 2 }) |length| {
        if (length == chunk / 2 and kind != .record) continue;
        if (kind == .captured and length != packet and length != queue + 1) continue;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try @import("../mysql_testing.zig").openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        errdefer std.debug.print("{s} failed with {d} bytes\n", .{ @tagName(kind), length });
        const text = bytes[0..length];
        const connection = &store_testing.engineOf(storage.testingLane()).mysql.state.connection;
        if (length <= 2 * chunk + 1024) connection.batch_limit = 4 * chunk + 1024;
        if (length == chunk / 2) connection.batch_limit = 2 * chunk;
        switch (kind) {
            .message => {
                const session = try configureTestSession(&storage, "paged");
                try submitTestMessage(&storage, &tmp, "source", "message", session.slice(), text);
            },
            .captured => {
                const session = try configureTestSession(&storage, "paged");
                const inputs = [_]store_testing.MessagePart{ .{ .bytes = text }, .{ .bytes = "tail" } };
                try store_testing.submitTestMessageParts(&storage, &tmp, "message", session.slice(), inputs[0..if (length == packet) @as(usize, 1) else 2]);
            },
            .action => {
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "paged", "bypass");
                _ = try shared_fixtures.proposeBash(&storage, &tmp, session.slice(), "{\"description\":\"Result\",\"cmd\":\"true\"}");
                const binding = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 30_000, .{})).?.permit.binding;
                try std.testing.expect((try storage.settleActionAttempt(binding, .succeeded, text, .{})).outcome == .effect);
            },
            .record => {
                const tools = @import("../../tool_record.zig");
                const schema = try std.testing.allocator.alloc(u8, length);
                defer std.testing.allocator.free(schema);
                @memset(schema, ' ');
                @memcpy(schema[0..2], "{}");
                const record: tools.Record = .{ .owner = .imported, .name = "saved", .description = text, .input_schema = schema };
                const offered: tools.HostToolSet = .{ .records = &.{record}, .digests = &.{tools.recordDigest(&record)} };
                _ = try @import("../opening.zig").saveImportedToolSet(&storage, &offered);
                try expectStoredBytes(&storage, schema);
            },
        }
        try expectStoredBytes(&storage, text);
    }
}

pub fn expectStoredBytes(storage: *Store, text: []const u8) !void {
    const length = text.len;
    var reader: ContentReader = undefined;
    reader.open(try storage.openContent(storage.bind(), .{ .length = length, .digest = protocol.contentDigest(text) }));
    defer reader.close();
    var window: [ContentReader.content_window_bytes]u8 = undefined;
    var offset: usize = 0;
    while (offset < length) {
        const n = try reader.read(offset, &window);
        try std.testing.expect(n > 0);
        try std.testing.expectEqualSlices(u8, text[offset..][0..n], window[0..n]);
        offset += n;
    }
}

test "messages page at MySQL queue and packet boundaries" {
    try expectPagedPayload(.message);
    try expectPagedPayload(.captured);
}

test "settled Action results page at MySQL queue and packet boundaries" {
    try expectPagedPayload(.action);
}

test "imported tool records page at MySQL queue and packet boundaries" {
    try expectPagedPayload(.record);
}

fn laneCopyCount(storage: *Store, digest: [32]u8, length: u64) !u64 {
    return store_testing.queryU64(storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2", .{ store_testing.Blob{ .bytes = &digest }, length });
}

fn laneSlotZeroId(storage: *Store, digest: [32]u8, length: u64) !u64 {
    return store_testing.queryU64(storage, "SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2 AND slot=0", .{ store_testing.Blob{ .bytes = &digest }, length });
}

fn insertForeignLaneCopy(storage: *Store, content_id: u64, digest: [32]u8, length: u64) !void {
    try store_testing.exec(storage, "INSERT INTO content(content_id,digest,byte_length,payload,private,form,slot) VALUES(?1,?2,?3,zeroblob(?3),0,0,1)", .{ content_id, store_testing.Blob{ .bytes = &digest }, length });
}

fn locatedContentId(storage: *Store, reference: ContentReference) !u64 {
    return @intCast((try storage.openContent(storage.bind(), reference)).content_id);
}

test "L1 C1 content interns into its own lane's copy and settlement reads any lane's copy" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const text = "lane copy probe";
            const digest = content_domain.Import.ofBytes(text, false).digest;
            const length: u64 = text.len;
            const foreign_id: u64 = 9000101;
            const foreign_only_text = "lane copy foreign only";
            const foreign_only_digest = content_domain.Import.ofBytes(foreign_only_text, false).digest;
            const foreign_only_length: u64 = foreign_only_text.len;
            const foreign_only_id: u64 = 9000102;

            const session = try configureTestSession(&storage, "configure-lane-copy");
            if (case.engine == .mysql) {
                try insertForeignLaneCopy(&storage, foreign_id, digest, length);
                try insertForeignLaneCopy(&storage, foreign_only_id, foreign_only_digest, foreign_only_length);
            }

            try submitTestMessage(&storage, &tmp, "lane-copy-source", "lane-copy", session.slice(), text);
            const reference = (try store_testing.observeCommandForTesting(&storage, "lane-copy")).kind.message.?.content.value.text;
            const slot_zero = try laneSlotZeroId(&storage, digest, length);
            try std.testing.expectEqual(slot_zero, try locatedContentId(&storage, reference));
            const first_count = try laneCopyCount(&storage, digest, length);
            if (case.engine == .mysql) {
                try std.testing.expectEqual(@as(u64, 2), first_count);
                try std.testing.expect(slot_zero != foreign_id);
                try std.testing.expectEqual(foreign_only_id, try locatedContentId(&storage, .{ .length = foreign_only_length, .digest = foreign_only_digest }));
            } else {
                try std.testing.expectEqual(@as(u64, 1), first_count);
            }

            try submitTestMessage(&storage, &tmp, "lane-copy-again-source", "lane-copy-again", session.slice(), text);
            try std.testing.expectEqual(first_count, try laneCopyCount(&storage, digest, length));
            try std.testing.expectEqual(slot_zero, try locatedContentId(&storage, reference));
        }
    }.run);
}
