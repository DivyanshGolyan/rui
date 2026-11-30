const std = @import("std");

pub const max_image_bytes = 16 * 1024 * 1024;
pub const max_text_bytes = 65_537;

const base64 = std.base64.standard;
const chunk_limit = 4096;
const password_limit = base64.Encoder.calcSize(128);
const header_limit = 512;

pub const Mime = enum {
    png,
    jpeg,
    text,
    tiff,

    pub fn mime(self: Mime) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .text => "text/plain",
            .tiff => "image/tiff",
        };
    }

    fn limit(self: Mime) usize {
        return switch (self) {
            .png, .jpeg => max_image_bytes,
            .text => max_text_bytes,
            .tiff => unreachable,
        };
    }
};

pub const Request = struct {
    buffer: [288]u8 = undefined,
    len: usize = 0,

    pub fn bytes(self: *const Request) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Failure = enum { invalid, unavailable, timed_out, text_too_long, image_too_large };

pub const Effect = union(enum) {
    read: Request,
    text: struct { epoch: u64, bytes: []u8 },
    image: struct { epoch: u64, bytes: []u8, mime: Mime },
    local_image: u64,
    failure: struct { epoch: u64, reason: Failure },
};

pub const Transaction = struct {
    phase: union(enum) {
        idle,
        offer: Offer,
        read: Read,
    } = .idle,
    next_id: u64 = 0,
    require_reply_ids: bool = false,

    const Offer = struct {
        epoch: u64,
        primary: bool,
        password: [password_limit]u8 = undefined,
        password_len: usize = 0,
        listed: bool = false,
        preferred: ?Mime = null,
        discarded: bool = false,

        fn token(self: *const Offer) []const u8 {
            return self.password[0..self.password_len];
        }

        fn open(epoch: u64, frame: Frame) ?Offer {
            if (frame.id != null or frame.status != .OK) return null;
            var offer: Offer = .{ .epoch = epoch, .primary = frame.primary };
            if (!frame.valid) {
                offer.discarded = true;
                return offer;
            }
            if (frame.password) |password| {
                @memcpy(offer.password[0..password.len], password);
                offer.password_len = password.len;
            }
            return offer;
        }
    };

    const Read = struct {
        const Outcome = union(enum) {
            receiving,
            cancelled,
            failure: Failure,

            const Change = union(enum) { cancel, fail: Failure };

            fn next(self: Outcome, event: Change) Outcome {
                return switch (event) {
                    .cancel => .cancelled,
                    .fail => |reason| switch (self) {
                        .receiving => .{ .failure = reason },
                        .cancelled, .failure => self,
                    },
                };
            }
        };

        epoch: u64,
        id: u64,
        mime: Mime,
        content: std.ArrayList(u8) = .empty,
        started: bool = false,
        ignoring_offer: bool = false,
        outcome: Outcome = .receiving,

        fn clearPayload(self: *Read, allocator: std.mem.Allocator) void {
            self.content.deinit(allocator);
            self.content = .empty;
        }

        // Payload is already empty once the outcome leaves .receiving, so clearing on every event is idempotent.
        fn settle(self: *Read, allocator: std.mem.Allocator, event: Outcome.Change) void {
            self.clearPayload(allocator);
            self.outcome = self.outcome.next(event);
        }

        fn cancel(self: *Read, allocator: std.mem.Allocator) void {
            self.settle(allocator, .cancel);
        }

        fn fail(self: *Read, allocator: std.mem.Allocator, reason: Failure) void {
            self.settle(allocator, .{ .fail = reason });
        }

        fn finish(self: *Read, allocator: std.mem.Allocator) ?Effect {
            defer self.clearPayload(allocator);
            switch (self.outcome) {
                .cancelled => return null,
                .failure => |reason| return self.refusal(reason),
                .receiving => {},
            }
            if (!self.started or self.content.items.len == 0) return null;
            if (self.mime == .text and !std.unicode.utf8ValidateSlice(self.content.items)) return self.refusal(.invalid);
            const bytes = self.content.toOwnedSlice(allocator) catch return self.refusal(.unavailable);
            return if (self.mime == .text)
                .{ .text = .{ .epoch = self.epoch, .bytes = bytes } }
            else
                .{ .image = .{ .epoch = self.epoch, .bytes = bytes, .mime = self.mime } };
        }

        fn refusal(self: *const Read, reason: Failure) Effect {
            return .{ .failure = .{ .epoch = self.epoch, .reason = reason } };
        }

        fn ignoreOffer(self: *Read, frame: Frame) bool {
            if (self.ignoring_offer) {
                if (frame.status == .DONE) self.ignoring_offer = false;
                return true;
            }
            if (frame.valid and frame.status == .OK and frame.password != null) {
                self.ignoring_offer = true;
                return true;
            }
            return false;
        }

        fn append(self: *Read, allocator: std.mem.Allocator, frame: Frame) ?Failure {
            var mime_encoded: [base64.Encoder.calcSize("text/plain".len)]u8 = undefined;
            const expected = base64.Encoder.encode(&mime_encoded, self.mime.mime());
            if (!eql(frame.mime orelse return .invalid, expected)) return .invalid;
            const size = decodedSize(frame.payload, chunk_limit) orelse return .invalid;
            const old_len = self.content.items.len;
            const needed = old_len + size;
            const limit = self.mime.limit();
            if (needed > limit) return if (self.mime == .text) .text_too_long else .image_too_large;
            if (needed > self.content.capacity) {
                const capacity = @min(limit, @max(needed, @max(chunk_limit, self.content.capacity * 2)));
                self.content.ensureTotalCapacityPrecise(allocator, capacity) catch return .unavailable;
            }
            const dest = self.content.addManyAsSliceAssumeCapacity(size);
            base64.Decoder.decode(dest, frame.payload) catch return .invalid;
            return null;
        }
    };

    pub fn pending(self: *const Transaction) bool {
        return self.phase != .idle;
    }

    const Event = union(enum) {
        offer_started: struct { epoch: u64, frame: Frame },
        offer_ok: struct { epoch: u64, frame: Frame },
        offer_done,
        offer_ended,
        read_done,
        read_refused: Frame,
        invalid_frame,
        aborted,
        expired: u64,
        closed,
    };

    pub fn abort(self: *Transaction, allocator: std.mem.Allocator) void {
        _ = self.step(allocator, .aborted);
    }

    pub fn deinit(self: *Transaction, allocator: std.mem.Allocator) void {
        _ = self.step(allocator, .closed);
    }

    pub fn invalidFrame(self: *Transaction, allocator: std.mem.Allocator) void {
        _ = self.step(allocator, .invalid_frame);
    }

    pub fn expire(self: *Transaction, allocator: std.mem.Allocator, epoch: u64) ?Effect {
        return self.step(allocator, .{ .expired = epoch });
    }

    pub fn receive(self: *Transaction, allocator: std.mem.Allocator, payload: []const u8, epoch: u64) ?Effect {
        const frame = Frame.parse(payload);
        if (!frame.is_read) return null;
        return switch (self.phase) {
            .idle => self.step(allocator, .{ .offer_started = .{ .epoch = epoch, .frame = frame } }),
            .offer => self.receiveOffer(allocator, frame, epoch),
            .read => self.receiveRead(allocator, frame, epoch),
        };
    }

    // The only assignment site for `phase`: every phase change is one arm of this table.
    fn step(self: *Transaction, allocator: std.mem.Allocator, event: Event) ?Effect {
        switch (event) {
            .offer_started => |started| switch (self.phase) {
                .idle => if (Offer.open(started.epoch, started.frame)) |offer| {
                    self.phase = .{ .offer = offer };
                },
                else => unreachable,
            },
            .offer_ok => |ok| switch (self.phase) {
                .offer => |*offer| {
                    if (self.require_reply_ids and offer.password_len == 0 and ok.frame.valid and ok.frame.password != null) {
                        if (Offer.open(ok.epoch, ok.frame)) |reopened| {
                            self.phase = .{ .offer = reopened };
                        }
                    } else offer.discarded = true;
                },
                else => unreachable,
            },
            .offer_done => switch (self.phase) {
                .offer => |completed| {
                    self.phase = .idle;
                    if (completed.discarded) return null;
                    const mime = completed.preferred orelse return null;
                    if (mime == .tiff) return if (completed.primary) null else .{ .local_image = completed.epoch };
                    self.next_id +%= 1;
                    const request = makeRequest(self.next_id, completed.primary, completed.token(), mime);
                    self.phase = .{ .read = .{ .epoch = completed.epoch, .id = self.next_id, .mime = mime } };
                    return .{ .read = request };
                },
                else => unreachable,
            },
            .offer_ended => switch (self.phase) {
                .offer => self.phase = .idle,
                else => unreachable,
            },
            .read_done => switch (self.phase) {
                .read => |*read| {
                    const effect = read.finish(allocator);
                    self.phase = .idle;
                    return effect;
                },
                else => unreachable,
            },
            .read_refused => |frame| switch (self.phase) {
                .read => |*read| {
                    read.fail(allocator, .unavailable);
                    // A valid terminal refusal in place of OK has no DONE.
                    if (!frame.valid or read.started) return null;
                    const effect = read.finish(allocator);
                    self.phase = .idle;
                    return effect;
                },
                else => unreachable,
            },
            .invalid_frame => switch (self.phase) {
                .idle => {},
                .offer => |*offer| offer.discarded = true,
                .read => |*read| read.fail(allocator, .invalid),
            },
            .aborted => switch (self.phase) {
                .idle => {},
                .offer => |*offer| offer.discarded = true,
                .read => |*read| read.cancel(allocator),
            },
            .expired => |epoch| {
                defer _ = self.step(allocator, .closed);
                return switch (self.phase) {
                    .idle => null,
                    .offer => |offer| if (offer.epoch == epoch and !offer.discarded)
                        .{ .failure = .{ .epoch = epoch, .reason = .timed_out } }
                    else
                        null,
                    .read => |*read| blk: {
                        // A late untagged reply cannot be distinguished from the next read.
                        self.require_reply_ids = true;
                        break :blk if (read.epoch == epoch and read.outcome != .cancelled) read.refusal(.timed_out) else null;
                    },
                };
            },
            .closed => {
                switch (self.phase) {
                    .idle, .offer => {},
                    .read => |*read| read.cancel(allocator),
                }
                self.phase = .idle;
            },
        }
        return null;
    }

    fn receiveOffer(self: *Transaction, allocator: std.mem.Allocator, frame: Frame, epoch: u64) ?Effect {
        if (frame.id != null) return null;
        const offer = &self.phase.offer;
        if (!frame.valid or epoch != offer.epoch or
            (frame.password != null and !eql(frame.password.?, offer.token()))) offer.discarded = true;

        switch (frame.status orelse return null) {
            .OK => return self.step(allocator, .{ .offer_ok = .{ .epoch = epoch, .frame = frame } }),
            .DATA => {
                if (offer.discarded) return null;
                if (offer.listed or !eql(frame.mime orelse "", "Lg==")) {
                    offer.discarded = true;
                    return null;
                }
                offer.listed = true;
                var decoded: [chunk_limit]u8 = undefined;
                const list = decodeChunk(&decoded, frame.payload) orelse {
                    offer.discarded = true;
                    return null;
                };
                for (list) |byte| if (!std.ascii.isPrint(byte) and !std.ascii.isWhitespace(byte)) {
                    offer.discarded = true;
                    return null;
                };
                offer.preferred = preferredMime(list);
            },
            .DONE => return self.step(allocator, .offer_done),
            else => return self.step(allocator, .offer_ended),
        }
        return null;
    }

    fn receiveRead(self: *Transaction, allocator: std.mem.Allocator, frame: Frame, epoch: u64) ?Effect {
        const read = &self.phase.read;
        if (epoch != read.epoch) read.cancel(allocator);
        if (frame.id) |id| {
            var expected: [20]u8 = undefined;
            if (!eql(id, std.fmt.bufPrint(&expected, "{d}", .{read.id}) catch unreachable)) return null;
        } else if (read.ignoreOffer(frame) or self.require_reply_ids) return null;

        if (!frame.valid or frame.password != null) read.fail(allocator, .invalid);
        switch (frame.status orelse return null) {
            .OK => {
                if (read.started) read.fail(allocator, .invalid);
                read.started = true;
            },
            .DATA => {
                if (read.outcome != .receiving) return null;
                const failure = if (!read.started) .invalid else read.append(allocator, frame);
                if (failure) |reason| read.fail(allocator, reason);
            },
            .DONE => return self.step(allocator, .read_done),
            else => return self.step(allocator, .{ .read_refused = frame }),
        }
        return null;
    }
};

const Status = enum { OK, DATA, DONE, ENOSYS, EPERM, EBUSY, EIO, EINVAL, EFBIG };
const Field = enum { type, status, id, pw, mime, loc };

const Frame = struct {
    is_read: bool = false,
    status: ?Status = null,
    id: ?[]const u8 = null,
    password: ?[]const u8 = null,
    mime: ?[]const u8 = null,
    payload: []const u8 = "",
    primary: bool = false,
    valid: bool = true,

    fn parse(bytes: []const u8) Frame {
        var result: Frame = .{};
        const first = bytes[0..@min(bytes.len, header_limit + 1)];
        const sep = std.mem.indexOfScalar(u8, first, ';');
        const metadata = if (sep) |i| first[0..i] else first;
        if (sep) |i| result.payload = bytes[i + 1 ..];
        result.valid = metadata.len <= header_limit;
        var fields = std.mem.splitScalar(u8, metadata, ':');
        var seen: std.EnumSet(Field) = .{};
        while (fields.next()) |entry| {
            const i = std.mem.indexOfScalar(u8, entry, '=') orelse {
                result.valid = false;
                continue;
            };
            const key = entry[0..i];
            const value = entry[i + 1 ..];
            if (key.len == 0 or !metadataValue(key) or !metadataValue(value)) result.valid = false;
            const field = std.meta.stringToEnum(Field, key) orelse continue;
            if (seen.contains(field)) {
                result.valid = false;
                continue;
            }
            seen.insert(field);
            switch (field) {
                .type => result.is_read = eql(value, "read"),
                .status => result.status = std.meta.stringToEnum(Status, value),
                .id => result.id = value,
                .pw => {
                    result.password = value;
                    if (!validPassword(value)) result.valid = false;
                },
                .mime => result.mime = value,
                .loc => {
                    result.primary = eql(value, "primary");
                    if (!result.primary) result.valid = false;
                },
            }
        }
        const data = result.status == .DATA;
        if (result.status == null or data != (result.mime != null) or (!data and result.payload.len != 0)) {
            result.valid = false;
        }
        return result;
    }
};

fn metadataValue(bytes: []const u8) bool {
    for (bytes) |byte| if (byte < '!' or byte > '~') return false;
    return true;
}

fn validPassword(encoded: []const u8) bool {
    if (encoded.len == 0 or encoded.len > password_limit) return false;
    var decoded: [128]u8 = undefined;
    const bytes = decodeChunk(&decoded, encoded) orelse return false;
    return std.unicode.utf8ValidateSlice(bytes);
}

fn decodedSize(encoded: []const u8, limit: usize) ?usize {
    if (encoded.len > base64.Encoder.calcSize(limit)) return null;
    const size = base64.Decoder.calcSizeForSlice(encoded) catch return null;
    if (size > limit) return null;
    return size;
}

fn decodeChunk(buffer: []u8, encoded: []const u8) ?[]const u8 {
    const size = decodedSize(encoded, buffer.len) orelse return null;
    const dest = buffer[0..size];
    base64.Decoder.decode(dest, encoded) catch return null;
    return dest;
}

fn preferredMime(bytes: []const u8) ?Mime {
    var best: ?Mime = null;
    var tokens = std.mem.tokenizeAny(u8, bytes, " \t\r\n\x0b\x0c");
    while (tokens.next()) |token| {
        for (std.enums.values(Mime)) |mime| {
            if (best != null and @backingInt(mime) >= @backingInt(best.?)) break;
            if (eql(token, mime.mime())) {
                best = mime;
                break;
            }
        }
    }
    return best;
}

fn makeRequest(id: u64, primary: bool, password: []const u8, mime: Mime) Request {
    var request: Request = .{};
    var writer = std.Io.Writer.fixed(&request.buffer);
    writer.print("\x1b]5522;type=read:id={d}", .{id}) catch unreachable;
    if (primary) writer.writeAll(":loc=primary") catch unreachable;
    if (password.len != 0) writer.print(":pw={s}:name=UGFzdGUgZXZlbnQ=", .{password}) catch unreachable;
    var encoded: [base64.Encoder.calcSize("text/plain".len)]u8 = undefined;
    writer.print(";{s}\x1b\\", .{base64.Encoder.encode(&encoded, mime.mime())}) catch unreachable;
    request.len = writer.end;
    return request;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

fn testInput(transaction: *Transaction, epoch: u64, payload: []const u8) !void {
    try testing.expectEqual(null, transaction.receive(testing.allocator, payload, epoch));
}

fn testOffer(transaction: *Transaction, epoch: u64, list: []const u8) !?Effect {
    try testInput(transaction, epoch, "type=read:status=OK");
    try testChunk(transaction, epoch, "type=read:status=DATA:mime=Lg==;", list);
    return transaction.receive(testing.allocator, "type=read:status=DONE", epoch);
}

fn testChunk(transaction: *Transaction, epoch: u64, header: []const u8, data: []const u8) !void {
    var packet: [header_limit + 1 + base64.Encoder.calcSize(chunk_limit + 1)]u8 = undefined;
    @memcpy(packet[0..header.len], header);
    const body = base64.Encoder.encode(packet[header.len..], data);
    try testInput(transaction, epoch, packet[0 .. header.len + body.len]);
}

test "SUI-122 clipboard offers request only a supported representation" {
    {
        const cases = [_]struct { list: []const u8, type_payload: ?[]const u8 = null, local: bool = false }{
            .{ .list = "text/plain image/jpeg image/tiff image/png\n", .type_payload = "aW1hZ2UvcG5n" },
            .{ .list = "image/png\timage/jpeg", .type_payload = "aW1hZ2UvcG5n" },
            .{ .list = "image/tiff text/plain image/jpeg\r\n", .type_payload = "aW1hZ2UvanBlZw==" },
            .{ .list = "image/tiff text/plain blah\n", .type_payload = "dGV4dC9wbGFpbg==" },
            .{ .list = "text/html image/tiff", .local = true },
            .{ .list = "text/uri-list text/html text/plain-extra" },
            .{ .list = "" },
        };
        for (cases) |case| {
            var transaction: Transaction = .{};
            defer transaction.deinit(testing.allocator);
            const result = try testOffer(&transaction, 17, case.list);
            if (case.type_payload) |encoded| {
                var output: [128]u8 = undefined;
                const expected = try std.fmt.bufPrint(&output, "\x1b]5522;type=read:id=1;{s}\x1b\\", .{encoded});
                try testing.expectEqualStrings(expected, result.?.read.bytes());
            } else if (case.local) {
                try testing.expectEqual(@as(u64, 17), result.?.local_image);
            } else {
                try testing.expectEqual(null, result);
            }
        }
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 41, "type=read:status=OK:loc=primary:pw=c2VjcmV0NDU2");
        try testChunk(&transaction, 41, "type=read:status=DATA:mime=Lg==:pw=c2VjcmV0NDU2;", "text/html text/plain\n");
        const read = transaction.receive(testing.allocator, "type=read:status=DONE:pw=c2VjcmV0NDU2", 41).?.read;
        try testing.expectEqualStrings("\x1b]5522;type=read:id=1:loc=primary:pw=c2VjcmV0NDU2:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\", read.bytes());
        try testInput(&transaction, 41, "type=read:status=OK:loc=primary");
        try testInput(&transaction, 41, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;SGVsbG8sIA==");
        try testInput(&transaction, 41, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;d29ybGQh");
        const text = transaction.receive(testing.allocator, "type=read:status=DONE", 41).?.text;
        defer testing.allocator.free(text.bytes);
        try testing.expectEqual(@as(u64, 41), text.epoch);
        try testing.expectEqualStrings("Hello, world!", text.bytes);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "text/plain");
        try testInput(&transaction, 1, "type=read:status=DONE");
        for ([_][]const u8{
            "type=read:status=OK:pw=YWJj\x1b\\",
            "type=read:status=OK:pw=YWJj:pw=YWJj",
            "type=read:status=OK:pw=/w==",
            "type=read:status=OK:pw=YR==",
            "type=read:status=OK:loc=invalid",
            "type=read:status=OK:pw=b3RoZXI=",
        }) |frame| {
            try testInput(&transaction, 1, frame);
            try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==:pw=YWJj;", "text/plain");
            try testInput(&transaction, 1, "type=read:status=DONE");
        }
        try testInput(&transaction, 2, "type=read:status=OK");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=Lg==;", "text/plain");
        try testInput(&transaction, 3, "type=read:status=DONE");
        try testing.expect((try testOffer(&transaction, 3, "text/plain")) != null);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK:loc=primary");
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "image/tiff");
        try testInput(&transaction, 1, "type=read:status=DONE");
        try testInput(&transaction, 1, "type=read:status=OK");
        transaction.abort(testing.allocator);
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "image/tiff");
        try testInput(&transaction, 1, "type=read:status=DONE");
    }
    {
        var transaction: Transaction = .{ .next_id = std.math.maxInt(u64) - 1 };
        defer transaction.deinit(testing.allocator);
        const password: [128]u8 = @splat('p');
        var encoded: [password_limit]u8 = undefined;
        const token = base64.Encoder.encode(&encoded, &password);
        var ok_frame: [header_limit]u8 = undefined;
        try testInput(&transaction, 7, try std.fmt.bufPrint(&ok_frame, "type=read:status=OK:loc=primary:pw={s}", .{token}));
        try testChunk(&transaction, 7, "type=read:status=DATA:mime=Lg==;", "text/plain");
        const request = transaction.receive(testing.allocator, "type=read:status=DONE", 7).?.read;
        try testing.expect(std.mem.startsWith(u8, request.bytes(), "\x1b]5522;type=read:id=18446744073709551615:loc=primary:pw="));
        try testing.expect(std.mem.endsWith(u8, request.bytes(), ":name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\"));
    }
}

test "SUI-117 clipboard reads settle only the live transaction" {
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 6, "image/jpeg")).?.read;
        try testInput(&transaction, 6, "type=read:status=OK:id=99");
        try testInput(&transaction, 6, "type=read:status=DATA:id=99:mime=aW1hZ2UvanBlZw==;broken");
        try testInput(&transaction, 6, "type=read:status=DONE:id=99");
        try testInput(&transaction, 6, "type=read:status=OK:id=1");
        try testInput(&transaction, 6, "type=read:status=OK:pw=c2VjcmV0");
        try testChunk(&transaction, 6, "type=read:status=DATA:mime=Lg==;", "text/plain\n");
        try testInput(&transaction, 6, "type=read:status=DONE");
        try testInput(&transaction, 6, "type=read:status=DATA:id=1:mime=aW1hZ2UvanBlZw==;/9j/2Q==");
        const image = transaction.receive(testing.allocator, "type=read:status=DONE:id=1", 6).?.image;
        defer testing.allocator.free(image.bytes);
        try testing.expectEqual(@as(u64, 6), image.epoch);
        try testing.expectEqual(.jpeg, image.mime);
        try testing.expectEqualSlices(u8, &.{ 0xff, 0xd8, 0xff, 0xd9 }, image.bytes);
        const request = (try testOffer(&transaction, 7, "image/png")).?.read;
        try testing.expectEqualStrings("\x1b]5522;type=read:id=2;aW1hZ2UvcG5n\x1b\\", request.bytes());
    }
    {
        const cases = [_]enum { focus, abort, missing_ok, bad_data, bad_mime, bad_utf8, bad_done, unexpected_offer }{
            .focus, .abort, .missing_ok, .bad_data, .bad_mime, .bad_utf8, .bad_done, .unexpected_offer,
        };
        for (cases) |case| {
            var transaction: Transaction = .{};
            defer transaction.deinit(testing.allocator);
            _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
            if (case != .missing_ok) try testInput(&transaction, 1, "type=read:status=OK:id=1");
            switch (case) {
                .abort => {
                    try testChunk(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "discarded bytes");
                    transaction.abort(testing.allocator);
                },
                .bad_data => try testInput(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;e!=="),
                .bad_mime => try testInput(&transaction, 1, "type=read:status=DATA:id=1:mime=aW1hZ2UvcG5n;eA=="),
                .bad_utf8 => try testChunk(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "\xff"),
                .unexpected_offer => try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "text/plain"),
                else => {},
            }
            try testChunk(&transaction, if (case == .focus) 2 else 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "tail");
            try testInput(&transaction, 1, "type=read:status=DONE:id=99");
            const done = transaction.receive(testing.allocator, if (case == .bad_done) "type=read:status=DONE:id=1;bad" else "type=read:status=DONE:id=1", 1);
            if (case == .focus or case == .abort) {
                try testing.expectEqual(null, done);
            } else {
                try testing.expectEqual(Failure.invalid, done.?.failure.reason);
                try testing.expectEqual(@as(u64, 1), done.?.failure.epoch);
            }
            const request = (try testOffer(&transaction, 2, "text/plain")).?.read;
            try testing.expectEqualStrings("\x1b]5522;type=read:id=2;dGV4dC9wbGFpbg==\x1b\\", request.bytes());
        }
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
        try testing.expectEqual(Failure.unavailable, transaction.receive(testing.allocator, "type=read:status=EPERM:id=1", 1).?.failure.reason);
        try testing.expect((try testOffer(&transaction, 1, "text/plain")) != null);
    }
    for ([_]bool{ false, true }) |cancelled| {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
        try testInput(&transaction, 1, "type=read:status=OK:id=1");
        try testChunk(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "timed out");
        if (cancelled) transaction.abort(testing.allocator);
        const expired = transaction.expire(testing.allocator, 1);
        if (cancelled) {
            try testing.expectEqual(null, expired);
        } else {
            try testing.expectEqual(Failure.timed_out, expired.?.failure.reason);
            try testing.expectEqual(@as(u64, 1), expired.?.failure.epoch);
        }
        try testing.expect(!transaction.pending());
        try testInput(&transaction, 2, "type=read:status=OK");
        try testInput(&transaction, 2, "type=read:status=OK:pw=dG9rZW4=");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=Lg==;", "text/plain");
        const next = transaction.receive(testing.allocator, "type=read:status=DONE", 2).?.read;
        try testing.expect(std.mem.indexOf(u8, next.bytes(), "id=2:") != null);
        try testInput(&transaction, 2, "type=read:status=OK:id=2");
        try testInput(&transaction, 2, "type=read:status=DONE:id=1");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;", "stale");
        try testInput(&transaction, 2, "type=read:status=DONE");
        try testChunk(&transaction, 2, "type=read:status=DATA:id=2:mime=dGV4dC9wbGFpbg==;", "next");
        const pasted = transaction.receive(testing.allocator, "type=read:status=DONE:id=2", 2).?.text;
        defer testing.allocator.free(pasted.bytes);
        try testing.expectEqualStrings("next", pasted.bytes);
        try testing.expectEqual(@as(u64, 2), pasted.epoch);
    }
}

test "SUI-118 clipboard reads keep data within their byte bounds" {
    {
        const cases = [_]struct { mime: []const u8, wire: []const u8, limit: usize }{
            .{ .mime = "text/plain", .wire = "dGV4dC9wbGFpbg==", .limit = 65_537 },
            .{ .mime = "image/png", .wire = "aW1hZ2UvcG5n", .limit = 16 * 1024 * 1024 },
        };
        for (cases) |case| for ([_]bool{ false, true }) |overflow| {
            var transaction: Transaction = .{};
            defer transaction.deinit(testing.allocator);
            _ = (try testOffer(&transaction, 4, case.mime)).?.read;
            try testInput(&transaction, 4, "type=read:status=OK");
            var header: [128]u8 = undefined;
            const frame = try std.fmt.bufPrint(&header, "type=read:status=DATA:mime={s};", .{case.wire});
            const chunk: [chunk_limit]u8 = @splat('z');
            for (0..case.limit / chunk_limit) |_| try testChunk(&transaction, 4, frame, &chunk);
            if (case.limit % chunk_limit != 0) try testChunk(&transaction, 4, frame, chunk[0 .. case.limit % chunk_limit]);
            if (overflow) try testChunk(&transaction, 4, frame, "x");
            const result = transaction.receive(testing.allocator, "type=read:status=DONE", 4);
            if (overflow) {
                try testing.expectEqual(if (eql(case.mime, "text/plain")) Failure.text_too_long else Failure.image_too_large, result.?.failure.reason);
            } else {
                const bytes = switch (result.?) {
                    .image => |image| image.bytes,
                    .text => |text| text.bytes,
                    else => return error.UnexpectedEffect,
                };
                defer testing.allocator.free(bytes);
                try testing.expectEqual(case.limit, bytes.len);
                try testing.expectEqual(@as(u8, 'z'), bytes[case.limit - 1]);
            }
            try testing.expect((try testOffer(&transaction, 4, "text/plain")) != null);
        };
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 4, "text/plain")).?.read;
        try testInput(&transaction, 4, "type=read:status=OK");
        const chunk: [chunk_limit + 1]u8 = @splat('z');
        try testChunk(&transaction, 4, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;", &chunk);
        try testing.expectEqual(Failure.invalid, transaction.receive(testing.allocator, "type=read:status=DONE", 4).?.failure.reason);
    }
    for (0..3) |invalid_at| {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 4, "text/plain")).?.read;
        try testInput(&transaction, 4, "type=read:status=OK");
        for (0..3) |index| {
            if (index == invalid_at) transaction.invalidFrame(testing.allocator);
            if (index < 2) try testChunk(&transaction, 4, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;", "partial");
        }
        try testing.expectEqual(Failure.invalid, transaction.receive(testing.allocator, "type=read:status=DONE", 4).?.failure.reason);
    }

    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const allocator = failing.allocator();
        var transaction: Transaction = .{};
        defer transaction.deinit(allocator);
        _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
        try testing.expectEqual(null, transaction.receive(allocator, "type=read:status=OK", 1));
        try testing.expectEqual(null, transaction.receive(allocator, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;eA==", 1));
        try testing.expect(transaction.pending());
        try testing.expectEqual(Failure.unavailable, transaction.receive(allocator, "type=read:status=DONE", 1).?.failure.reason);
        try testing.expect(!transaction.pending());
    }
}

fn expectPhase(transaction: *const Transaction, expected: std.meta.Tag(@TypeOf(transaction.phase))) !void {
    try testing.expectEqual(expected, std.meta.activeTag(transaction.phase));
}

fn startTestRead(transaction: *Transaction) !void {
    const effect = try testOffer(transaction, 1, "text/plain");
    try testing.expectEqual(.read, std.meta.activeTag(effect orelse return error.TestUnexpectedResult));
    try expectPhase(transaction, .read);
}

test "clipboard transaction phase takes only the allowed (state, event) transitions" {
    // idle: an OK reply without a reply id opens an offer; other statuses and reply ids do not
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        try expectPhase(&transaction, .offer);
    }
    for ([_][]const u8{ "type=read:status=DONE", "type=read:id=1:status=OK" }) |payload| {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, payload);
        try expectPhase(&transaction, .idle);
    }
    // idle: invalid_frame, aborted, expired and closed are no-ops
    {
        var transaction: Transaction = .{};
        transaction.invalidFrame(testing.allocator);
        transaction.abort(testing.allocator);
        try testing.expectEqual(null, transaction.expire(testing.allocator, 1));
        transaction.deinit(testing.allocator);
        try expectPhase(&transaction, .idle);
    }
    // offer: a malformed opening reply is discarded, so its DONE yields nothing
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK:pw=!!!");
        try expectPhase(&transaction, .offer);
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:status=DONE", 1));
        try expectPhase(&transaction, .idle);
    }
    // offer: a second OK without a reply password is discarded when no reply ids are required
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        try testInput(&transaction, 1, "type=read:status=OK");
        try expectPhase(&transaction, .offer);
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:status=DONE", 1));
        try expectPhase(&transaction, .idle);
    }
    // offer: once an expired read requires reply ids, an OK with a password reopens the offer
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        const expired = transaction.expire(testing.allocator, 1);
        try testing.expectEqual(.failure, std.meta.activeTag(expired orelse return error.TestUnexpectedResult));
        try expectPhase(&transaction, .idle);
        try testInput(&transaction, 1, "type=read:status=OK");
        try testInput(&transaction, 1, "type=read:status=OK:pw=YWJj");
        try expectPhase(&transaction, .offer);
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "text/plain");
        const effect = transaction.receive(testing.allocator, "type=read:status=DONE", 1);
        try testing.expectEqual(.read, std.meta.activeTag(effect orelse return error.TestUnexpectedResult));
        try expectPhase(&transaction, .read);
    }
    // offer: with reply ids required, an OK without a password discards the offer
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        _ = transaction.expire(testing.allocator, 1);
        try testInput(&transaction, 1, "type=read:status=OK");
        try testInput(&transaction, 1, "type=read:status=OK");
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:status=DONE", 1));
        try expectPhase(&transaction, .idle);
    }
    // offer_done: a preferred tiff is a local image unless the offer is primary
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "image/tiff");
        const effect = transaction.receive(testing.allocator, "type=read:status=DONE", 1);
        try testing.expectEqual(.local_image, std.meta.activeTag(effect orelse return error.TestUnexpectedResult));
        try expectPhase(&transaction, .idle);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK:loc=primary");
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "image/tiff");
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:status=DONE", 1));
        try expectPhase(&transaction, .idle);
    }
    // offer_done: no preferred mime leaves idle without a read
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testing.expectEqual(null, try testOffer(&transaction, 1, "text/x-other"));
        try expectPhase(&transaction, .idle);
    }
    // offer_ended: a status that is neither OK, DATA nor DONE ends the offer
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:status=ENOSYS", 1));
        try expectPhase(&transaction, .idle);
    }
    // offer: invalid_frame and aborted discard the offer but keep it pending until its DONE
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        transaction.invalidFrame(testing.allocator);
        try expectPhase(&transaction, .offer);
        transaction.abort(testing.allocator);
        try expectPhase(&transaction, .offer);
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:status=DONE", 1));
        try expectPhase(&transaction, .idle);
    }
    // offer expired: a live offer of this epoch times out; a discarded offer or another epoch only closes
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        const effect = transaction.expire(testing.allocator, 1);
        try testing.expectEqual(.failure, std.meta.activeTag(effect orelse return error.TestUnexpectedResult));
        try expectPhase(&transaction, .idle);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        transaction.invalidFrame(testing.allocator);
        try testing.expectEqual(null, transaction.expire(testing.allocator, 1));
        try expectPhase(&transaction, .idle);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK");
        try testing.expectEqual(null, transaction.expire(testing.allocator, 2));
        try expectPhase(&transaction, .idle);
    }
    // offer: closed returns to idle
    {
        var transaction: Transaction = .{};
        try testInput(&transaction, 1, "type=read:status=OK");
        transaction.deinit(testing.allocator);
        try expectPhase(&transaction, .idle);
    }
    // read: DONE after data delivers the payload and returns to idle
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        try testInput(&transaction, 1, "type=read:id=1:status=OK");
        try testInput(&transaction, 1, "type=read:id=1:status=DATA:mime=dGV4dC9wbGFpbg==;aGk=");
        const effect = transaction.receive(testing.allocator, "type=read:id=1:status=DONE", 1);
        const result = effect orelse return error.TestUnexpectedResult;
        try testing.expectEqual(.text, std.meta.activeTag(result));
        try testing.expectEqualStrings("hi", result.text.bytes);
        testing.allocator.free(result.text.bytes);
        try expectPhase(&transaction, .idle);
    }
    // read: aborted cancels the read but it stays pending until its DONE
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        transaction.abort(testing.allocator);
        try expectPhase(&transaction, .read);
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:id=1:status=DONE", 1));
        try expectPhase(&transaction, .idle);
    }
    // read: a valid refusal before OK is terminal
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        const effect = transaction.receive(testing.allocator, "type=read:id=1:status=EIO", 1);
        const result = effect orelse return error.TestUnexpectedResult;
        try testing.expectEqual(.failure, std.meta.activeTag(result));
        try testing.expectEqual(Failure.unavailable, result.failure.reason);
        try expectPhase(&transaction, .idle);
    }
    // read: a refusal after OK is not terminal, and the first failure is kept
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        try testInput(&transaction, 1, "type=read:id=1:status=OK");
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:id=1:status=EIO", 1));
        try expectPhase(&transaction, .read);
        const effect = transaction.receive(testing.allocator, "type=read:id=1:status=DONE", 1);
        const result = effect orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Failure.unavailable, result.failure.reason);
        try expectPhase(&transaction, .idle);
    }
    // read: an invalid refusal fails the read first, so it is not terminal and reports invalid
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        try testing.expectEqual(null, transaction.receive(testing.allocator, "type=read:id=1:status=EIO:bogus", 1));
        try expectPhase(&transaction, .read);
        const effect = transaction.receive(testing.allocator, "type=read:id=1:status=DONE", 1);
        const result = effect orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Failure.invalid, result.failure.reason);
        try expectPhase(&transaction, .idle);
    }
    // read: invalid_frame fails the read but it stays pending until its DONE
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        transaction.invalidFrame(testing.allocator);
        try expectPhase(&transaction, .read);
        const effect = transaction.receive(testing.allocator, "type=read:id=1:status=DONE", 1);
        const result = effect orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Failure.invalid, result.failure.reason);
        try expectPhase(&transaction, .idle);
    }
    // read expired: a live read of this epoch is refused as timed out; a cancelled or other-epoch read only closes
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        const effect = transaction.expire(testing.allocator, 1);
        const result = effect orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Failure.timed_out, result.failure.reason);
        try expectPhase(&transaction, .idle);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        transaction.abort(testing.allocator);
        try testing.expectEqual(null, transaction.expire(testing.allocator, 1));
        try expectPhase(&transaction, .idle);
    }
    {
        var transaction: Transaction = .{};
        defer transaction.deinit(testing.allocator);
        try startTestRead(&transaction);
        try testing.expectEqual(null, transaction.expire(testing.allocator, 2));
        try expectPhase(&transaction, .idle);
    }
    // read: closed cancels and returns to idle
    {
        var transaction: Transaction = .{};
        try startTestRead(&transaction);
        transaction.deinit(testing.allocator);
        try expectPhase(&transaction, .idle);
    }
}

test "clipboard read outcome: cancel wins and the first failure is kept" {
    const Outcome = Transaction.Read.Outcome;
    const receiving: Outcome = .receiving;
    const cancelled: Outcome = .cancelled;
    const failed: Outcome = .{ .failure = .invalid };
    try testing.expectEqualDeep(Outcome.cancelled, receiving.next(.cancel));
    try testing.expectEqualDeep(Outcome{ .failure = .invalid }, receiving.next(.{ .fail = .invalid }));
    try testing.expectEqualDeep(Outcome.cancelled, cancelled.next(.cancel));
    try testing.expectEqualDeep(Outcome.cancelled, cancelled.next(.{ .fail = .invalid }));
    try testing.expectEqualDeep(Outcome.cancelled, failed.next(.cancel));
    try testing.expectEqualDeep(Outcome{ .failure = .invalid }, failed.next(.{ .fail = .timed_out }));
}
