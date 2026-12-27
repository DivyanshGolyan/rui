const std = @import("std");
const history_totals = @import("../../history_totals.zig");
const command_reply = @import("../../command_reply.zig");
const conversation_read = @import("../../conversation_read.zig");
const content_string = @import("../../content_string.zig");
const parts = @import("../../input_parts.zig");
const content_custody = @import("../../content_custody.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_access = @import("../access.zig");
const Access = store_access.Access;
const rsql = @import("../rsql.zig");
const Faults = store_core.Faults;
const Ordinary = store_core.Ordinary;

pub const ContentReference = command_reply.ContentReference;

pub const Value = struct {
    content_id: u64,
    reference: parts.Reference,

    pub fn of(content_id: u64, form: u64, length: u64, digest: [32]u8) error{CorruptStore}!Value {
        const reference: ContentReference = .{ .length = length, .digest = digest };
        return .{ .content_id = content_id, .reference = switch (try parts.Form.decode(form)) {
            .bytes => .{ .bytes = reference },
            .parts => .{ .parts = reference },
        } };
    }
};

pub fn publicIdsOf(comptime digest: []const u8, comptime byte_length: []const u8, comptime slot: []const u8) []const u8 {
    return "(SELECT content_id FROM content WHERE digest=" ++ digest ++ " AND byte_length=" ++ byte_length ++ " AND private=0 AND slot=" ++ slot ++ ")";
}

pub fn entryContentSql(comptime entry: []const u8, comptime item: []const u8) []const u8 {
    return "CASE WHEN " ++ entry ++ ".source_item_ordinal IS NULL THEN " ++ entry ++ ".content_id ELSE " ++ item ++ ".message_content_id END";
}

pub fn emptyPrivateId(comptime digest: []const u8) []const u8 {
    return "(SELECT MIN(content_id) FROM content WHERE digest=" ++ digest ++ " AND byte_length=0 AND private=1 AND form=0)";
}

pub fn IdBatch(comptime count: usize) type {
    @setEvalBranchQuota(100_000);
    var names: [count][]const u8 = undefined;
    var ids: []const u8 = "";
    for (&names, 1..) |*name, i| {
        name.* = std.fmt.comptimePrint("id{d}", .{i});
        ids = ids ++ (if (i == 1) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{i});
    }
    const fields = names;
    const parameters = ids;
    return struct {
        pub const Args = @Struct(.auto, null, &fields, &@as([count]type, @splat(u64)), &@splat(.{}));
        pub const from = " FROM content c WHERE c.content_id IN (" ++ parameters ++ ")";
    };
}

pub const Field = union(enum) {
    present: Present,
    unavailable,

    pub const Present = struct {
        content_id: u64,
        metadata: content_metadata.Row,

        pub fn value(found: Present) error{CorruptStore}!Value {
            return Value.of(found.content_id, found.metadata.form, found.metadata.byte_length, found.metadata.digest);
        }
    };

    pub const join = @import("../content_sql.zig").join;
    pub const joinIdentity = @import("../content_sql.zig").joinIdentity;
    pub const joinStored = @import("../content_sql.zig").joinStored;

    pub fn notPrivate(comptime reference: []const u8) []const u8 {
        return "NOT EXISTS(SELECT 1 FROM content private_check WHERE private_check.content_id=" ++ reference ++ " AND private_check.private=1)";
    }

    pub fn stored(comptime reference: []const u8) []const u8 {
        return "EXISTS(SELECT 1 FROM content present_check WHERE present_check.content_id=" ++ reference ++ ")";
    }

    pub fn isParts(comptime reference: []const u8) []const u8 {
        return "EXISTS(SELECT 1 FROM content parts_check WHERE parts_check.content_id=" ++ reference ++ " AND parts_check.form<>0)";
    }

    pub fn columns(comptime alias: []const u8, comptime reference: []const u8) []const u8 {
        return reference ++ " AS " ++ alias ++ "_ref," ++ alias ++ ".byte_length AS " ++ alias ++ "_length," ++ alias ++ ".digest AS " ++ alias ++ "_digest," ++
            alias ++ ".private AS " ++ alias ++ "_private," ++ alias ++ ".form AS " ++ alias ++ "_form";
    }

    pub fn bytes(comptime alias: []const u8) []const u8 {
        return "@payload(" ++ alias ++ ")";
    }

    pub fn bytesOf(comptime reference: []const u8) []const u8 {
        return "(SELECT @payload(content) FROM content WHERE content_id=" ++ reference ++ ")";
    }

    pub fn head(comptime alias: []const u8, comptime count: usize) []const u8 {
        return "substr(" ++ bytes(alias) ++ ",1," ++ std.fmt.comptimePrint("{d}", .{count}) ++ ")";
    }

    pub fn publicTextHead(comptime alias: []const u8, comptime count: usize) []const u8 {
        return "CASE WHEN " ++ alias ++ ".private=0 AND " ++ alias ++ ".form=0 THEN " ++ head(alias, count) ++ " END";
    }

    pub fn boundedBytes(comptime reference: []const u8, comptime max_bytes: usize, comptime condition: []const u8) []const u8 {
        return "(SELECT @payload(content) FROM content WHERE content_id=" ++ reference ++ " AND byte_length<=" ++
            std.fmt.comptimePrint("{d}", .{max_bytes}) ++ " AND " ++ condition ++ ")";
    }

    pub fn textColumns(comptime alias: []const u8, comptime reference: []const u8) []const u8 {
        return reference ++ " AS " ++ alias ++ "_ref," ++ alias ++ ".byte_length AS " ++ alias ++ "_length," ++ alias ++ ".digest AS " ++ alias ++ "_digest," ++
            alias ++ ".private AS " ++ alias ++ "_private";
    }

    pub fn ofMetadata(content_id: u64, metadata: content_field.Result) Field {
        return if (metadata) |row| .{ .present = .{ .content_id = content_id, .metadata = row } } else .unavailable;
    }

    pub fn of(row: anytype, comptime alias: []const u8) error{CorruptStore}!Field {
        return decode(@field(row, alias ++ "_ref").get(), row, alias);
    }

    pub fn maybe(row: anytype, comptime alias: []const u8) error{CorruptStore}!?Field {
        const reference = @field(row, alias ++ "_ref") orelse return null;
        return try decode(reference.get(), row, alias);
    }

    fn decode(content_id: u64, row: anytype, comptime alias: []const u8) error{CorruptStore}!Field {
        const length = @field(row, alias ++ "_length") orelse return .unavailable;
        const Row = switch (@typeInfo(@TypeOf(row))) {
            .pointer => |pointer| pointer.child,
            else => @TypeOf(row),
        };
        const text = !@hasField(Row, alias ++ "_form");
        return .{ .present = .{ .content_id = content_id, .metadata = .{
            .byte_length = length,
            .digest = @field(row, alias ++ "_digest") orelse return error.CorruptStore,
            .private = @field(row, alias ++ "_private") orelse return error.CorruptStore,
            .form = if (text) @backingInt(parts.Form.bytes) else @field(row, alias ++ "_form") orelse return error.CorruptStore,
        } } };
    }
};

pub const StoredContent = struct {
    content_id: u64,
    reference: ContentReference,
};

pub const ContentLocation = struct {
    lane: *store_core.Lane,
    content_id: i64,
    reference: ContentReference,
};

pub const DigestCheck = struct {
    hash: @TypeOf(content_string.hasher()) = content_string.hasher(),
    position: u64 = 0,
    verdict: enum { pending, verified, corrupt } = .pending,

    pub fn absorb(check: *DigestCheck, reference: ContentReference, start: u64, bytes: []const u8) bool {
        if (check.verdict != .pending) return check.verdict == .verified;
        if (start > check.position or start + bytes.len < check.position) return true;
        check.hash.update(bytes[@intCast(check.position - start)..]);
        check.position = start + bytes.len;
        if (check.position != reference.length) return true;
        const valid = std.mem.eql(u8, &check.hash.finalResult(), &reference.digest);
        check.verdict = if (valid) .verified else .corrupt;
        return valid;
    }
};

pub const verified_window_bytes = 2048;

pub noinline fn streamVerified(a: anytype, content_id: u64, reference: ContentReference, sink: anytype) !void {
    var buffer: [verified_window_bytes]u8 = undefined;
    var windows: Windows = .{ .content_id = content_id, .reference = reference, .buffer = &buffer };
    while (try windows.next(a)) try sink.write(try windows.window());
}

pub const Windows = struct {
    pub const max_bytes = 64 * 1024;

    content_id: u64,
    reference: ContentReference,
    buffer: []u8,
    check: DigestCheck = .{},
    offset: u64 = 0,
    length: usize = 0,

    pub fn next(windows: *Windows, a: anytype) !bool {
        return windows.nextWithin(a, windows.buffer.len);
    }

    pub fn nextWithin(windows: *Windows, a: anytype, remaining: usize) !bool {
        windows.offset += windows.length;
        windows.length = 0;
        if (windows.reference.length == 0) _ = try windows.window();
        if (remaining == 0 or windows.offset >= windows.reference.length) return false;
        windows.length = @intCast(@min(remaining, windows.buffer.len, windows.reference.length - windows.offset));
        try windows.repeat(a);
        return true;
    }

    pub fn repeat(windows: *Windows, a: anytype) !void {
        try a.readRaw(windows.content_id, windows.offset, windows.buffer[0..windows.length]);
    }

    pub fn window(windows: *Windows) ![]const u8 {
        const bytes = windows.buffer[0..windows.length];
        if (!windows.check.absorb(windows.reference, windows.offset, bytes)) return error.CorruptStore;
        return bytes;
    }
};

pub const Consumer = enum { host, reply };

pub const ReadIntent = union(enum) { range, stream: ?u64, request };

pub const ContentWindow = struct {
    content_id: i64,
    reference: ContentReference,
    allocator: std.mem.Allocator = std.heap.c_allocator,
    prefetch: ?[]u8 = null,
    prefetch_source: i64 = 0,
    prefetch_start: u64 = 0,
    prefetch_length: usize = 0,
    check: DigestCheck = .{},
    may_prefetch: bool,
    consumer: Consumer = .host,
    inline_bytes: ?[]const u8 = null,

    pub fn of(content_id: i64, reference: ContentReference, intent: ReadIntent) ContentWindow {
        const may_prefetch = switch (intent) {
            .range => false,
            .stream => |encoded| @max(reference.length, encoded orelse 0) > 1024 * 1024,
            .request => true,
        };
        return .{ .content_id = content_id, .reference = reference, .may_prefetch = may_prefetch };
    }

    pub fn prepareRead(self: *ContentWindow, start: u64, wanted: usize) void {
        const left = self.reference.length - start;
        if (self.may_prefetch and self.inline_bytes == null and self.prefetch == null and wanted != 0 and left > wanted) {
            const size: usize = @intCast(@min(content_prefetch_bytes, left));
            // Zig ReleaseSafe: Allocator.alloc writes 0xAA over the whole buffer; rawAlloc does not.
            if (self.allocator.rawAlloc(size, .of(u8), @returnAddress())) |bytes|
                self.prefetch = bytes[0..size];
        }
    }

    pub fn fills(self: *const ContentWindow, start: u64, destination: []u8) !usize {
        if (destination.len > ContentReader.content_window_bytes) return error.WindowTooLarge;
        if (start > self.reference.length) return error.RangeOutOfBounds;
        return @intCast(@min(destination.len, self.reference.length - start));
    }

    pub fn copyInline(self: *const ContentWindow, start: u64, destination: []u8, count: usize) bool {
        const bytes = self.inline_bytes orelse return false;
        @memcpy(destination[0..count], bytes[@intCast(start)..][0..count]);
        return true;
    }

    pub fn readHeld(self: *ContentWindow, a: anytype, start: u64, destination: []u8) !void {
        if (!self.copyInline(start, destination, destination.len)) try readWindow(a, self, start, destination);
        try self.verifyRange(start, destination);
    }

    pub fn finishRead(self: *const ContentWindow, entry: store_core.Entry, comptime HostExpected: type, result: anytype) !void {
        return switch (self.consumer) {
            .host => entry.finish(HostExpected, result),
            .reply => entry.finishSessionRead(Ordinary.none, "content read", result),
        };
    }

    pub fn recordPrefetch(self: *ContentWindow, start: u64, length: usize) void {
        self.prefetch_source = self.content_id;
        self.prefetch_start = start;
        self.prefetch_length = length;
    }

    pub fn verifyRange(self: *ContentWindow, start: u64, destination: []const u8) error{CorruptStore}!void {
        if (!self.check.absorb(self.reference, start, destination)) return error.CorruptStore;
    }

    pub fn release(self: *ContentWindow) void {
        // Zig ReleaseSafe: Allocator.free writes 0xAA over the buffer first; rawFree does not.
        if (self.prefetch) |bytes| self.allocator.rawFree(bytes, .of(u8), @returnAddress());
        self.prefetch = null;
    }
};

pub const ContentReader = struct {
    pub const content_window_bytes = Windows.max_bytes;

    window: ContentWindow,
    lane: *store_core.Lane,
    active: bool = true,

    pub fn open(self: *ContentReader, location: ContentLocation) void {
        self.* = .{ .window = .of(location.content_id, location.reference, .range), .lane = location.lane };
    }

    pub fn openStream(self: *ContentReader, location: ContentLocation) void {
        self.* = .{ .window = .of(location.content_id, location.reference, .{ .stream = null }), .lane = location.lane };
    }

    pub fn openReply(self: *ContentReader, location: ContentLocation, stream: bool) void {
        if (stream) self.openStream(location) else self.open(location);
        self.window.consumer = .reply;
    }

    pub fn absorbKnown(self: *ContentReader, bytes: []const u8) error{CorruptStore}!void {
        if (!self.window.check.absorb(self.window.reference, 0, bytes)) return error.CorruptStore;
    }

    pub fn read(self: *ContentReader, start: u64, destination: []u8) !usize {
        std.debug.assert(self.active);
        const wanted = try self.window.fills(start, destination);
        self.window.prepareRead(start, wanted);
        return readContent(self.lane, &self.window, start, destination[0..wanted], null);
    }

    pub fn readWithAccess(self: *ContentReader, a: anytype, start: u64, destination: []u8) !usize {
        std.debug.assert(self.active and a.lane == self.lane);
        const wanted = try self.window.fills(start, destination);
        try self.window.readHeld(a, start, destination[0..wanted]);
        self.lane.noteContentRead(wanted);
        return wanted;
    }

    pub fn readRange(self: *ContentReader, start: u64, destination: []u8) !usize {
        std.debug.assert(self.active and destination.len > 0);
        std.debug.assert(!self.window.may_prefetch);
        return self.read(start, destination);
    }

    pub fn visitCorpus(access: anytype, visitor: anytype, field: @import("../../session_search.zig").Field, part: ?u32, location: ContentLocation) !void {
        var reader: ContentReader = undefined;
        reader.open(location);
        defer reader.close();
        try visitor.content(field, part, &reader, access, location.reference.length);
    }

    pub fn close(self: *ContentReader) void {
        std.debug.assert(self.active);
        self.window.release();
        self.active = false;
        if (@import("builtin").is_test) _ = self.lane.host.testing_content_work.closes.fetchAdd(1, .monotonic);
    }
};

pub const lookup_content = rsql.Read(.{
    .sql = "SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2 AND private=?3 AND slot=?4",
    .Args = struct { digest: [32]u8, length: u64, private: bool, slot: u8 },
    .Row = struct { content_id: rsql.Positive },
    .cardinality = .optional,
});

pub fn byDigestsSql(comptime digests: []const u8) []const u8 {
    return "SELECT content_id,digest,byte_length,private,form FROM content WHERE digest IN (" ++ digests ++ ")";
}

const insert_content = rsql.Write(.{
    .sql = "INSERT INTO content(content_id,digest,byte_length,payload,private,form,slot) VALUES(?1,?2,?3,zeroblob(?3),?4,?5,?6)",
    .Args = struct { content_id: u64, digest: [32]u8, length: u64, private: bool, form: u8, slot: u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Import = struct {
    digest: [32]u8,
    length: u64,
    private: bool,
    form: parts.Form = .bytes,
    found: lookup_content.Result = null,
    streamed: bool = false,

    pub fn restart(value: *Import) void {
        value.found = null;
        value.streamed = false;
    }

    pub fn sized(self: *const Import) history_totals.Sized {
        return .{ .bytes = self.length, .part = self.form != .bytes };
    }

    pub fn ofBytes(bytes: []const u8, private: bool) Import {
        return .{ .digest = content_string.digest(bytes), .length = bytes.len, .private = private };
    }
};

pub const empty_content: Import = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk .ofBytes("", false);
};

pub noinline fn lookup(a: anytype, value: *Import) void {
    a.read(lookup_content, .{ .digest = value.digest, .length = value.length, .private = value.private, .slot = a.contentSlot() }, &value.found);
}

const lookup_retained = rsql.Read(.{
    .sql = "SELECT content_id FROM content WHERE content_id=?1 AND digest=?2 AND byte_length=?3 AND private=?4",
    .Args = struct { content_id: u64, digest: [32]u8, length: u64, private: bool },
    .Row = lookup_content.Row,
    .cardinality = .optional,
});

pub noinline fn lookupRetained(a: anytype, value: *Import, content_id: u64) void {
    a.read(lookup_retained, .{ .content_id = content_id, .digest = value.digest, .length = value.length, .private = value.private }, &value.found);
}

const lookup_any = rsql.Read(.{
    .sql = "SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2 AND private=?3 ORDER BY slot LIMIT 1",
    .Args = struct { digest: [32]u8, length: u64, private: bool },
    .Row = lookup_content.Row,
    .cardinality = .optional,
});

pub noinline fn lookupAnyLane(a: anytype, value: *Import) void {
    a.read(lookup_any, .{ .digest = value.digest, .length = value.length, .private = value.private }, &value.found);
}

const lookup_pair = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT (SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2 AND private=?3 AND slot=?7) AS first," ++
        "(SELECT content_id FROM content WHERE digest=?4 AND byte_length=?5 AND private=?6 AND slot=?7) AS second",
    .Args = struct { first_digest: [32]u8, first_length: u64, first_private: bool, second_digest: [32]u8, second_length: u64, second_private: bool, slot: u8 },
    .Row = struct { first: ?rsql.Positive, second: ?rsql.Positive },
    .cardinality = .one,
});

pub const Pair = lookup_pair.Result;

pub fn lookupPair(a: anytype, first: *const Import, second: *const Import, rows: *Pair) void {
    a.read(lookup_pair, .{
        .first_digest = first.digest,
        .first_length = first.length,
        .first_private = first.private,
        .second_digest = second.digest,
        .second_length = second.length,
        .second_private = second.private,
        .slot = a.contentSlot(),
    }, rows);
}

pub fn foundPair(rows: *const Pair, first: *Import, second: *Import) void {
    first.found = if (rows.first) |id| .{ .content_id = id } else null;
    second.found = if (rows.second) |id| .{ .content_id = id } else null;
}

const ContentSlot = struct { id: i64, existing: bool };

fn adoptInserted(a: anytype, value: *Import) void {
    if (value.found == null) if (a.insertedContent(&value.digest, value.length, value.private)) |id| {
        value.found = .{ .content_id = .of(id) };
    };
}

pub fn importSlot(a: anytype, value: *Import) !ContentSlot {
    return acquireSlot(a, value, .tracked);
}

const Policy = enum { tracked, sequential };

fn acquireSlot(a: anytype, value: *Import, policy: Policy) !ContentSlot {
    adoptInserted(a, value);
    if (value.found) |row| return .{ .id = @intCast(row.content_id.get()), .existing = true };
    const id = try insertRow(a, value);
    if (policy == .tracked) a.recordInserted(&value.digest, value.length, value.private, id);
    value.found = .{ .content_id = .of(id) };
    return .{ .id = @intCast(id), .existing = false };
}

pub fn insertRow(a: anytype, value: *const Import) !u64 {
    const id = try a.identity(.content_id);
    const row: store_access.ContentRow = .{ .content_id = id, .digest = value.digest, .length = value.length, .private = value.private, .form = @backingInt(value.form), .slot = a.contentSlot() };
    if (!a.pendContentRow(&row)) a.write(insert_content, .{ .content_id = id, .digest = value.digest, .length = value.length, .private = value.private, .form = row.form, .slot = row.slot });
    a.recordContentRow(id);
    return id;
}

pub fn singleChunk(a: anytype, value: *Import, bytes: []const u8) !u64 {
    return checkedChunk(a, value, bytes, .tracked);
}

pub fn uniqueFrame(a: anytype, bytes: []const u8) !u64 {
    var value: Import = .ofBytes(bytes, true);
    return checkedChunk(a, &value, bytes, .sequential);
}

fn checkedChunk(a: anytype, value: *Import, bytes: []const u8, policy: Policy) !u64 {
    if (bytes.len > ContentCopy.chunk) return error.ContentTooLarge;
    return writeBytes(a, value, bytes, policy);
}

pub fn writeTransient(a: anytype, id: u64, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    if (bytes.len > ContentCopy.chunk) return error.ContentTooLarge;
    const sink = try a.contentSink(id, bytes.len);
    defer sink.close();
    try sink.write(bytes, 0);
}

fn writeBytes(a: anytype, value: *Import, bytes: []const u8, policy: Policy) !u64 {
    std.debug.assert(bytes.len == value.length);
    const slot = try acquireSlot(a, value, policy);
    if (!slot.existing) a.writeContent(@intCast(slot.id), bytes);
    return @intCast(slot.id);
}

pub const plan_keys = 32;

pub const PlanLookup = rsql.Read(.{
    .sql = "SELECT k.id,k.slot,c.content_id FROM @rows(?1) k JOIN content c ON c.digest=k.digest AND c.byte_length=k.length AND c.private=k.private AND c.slot=k.content_slot",
    .Args = rsql.RowListOf(struct { id: u64, slot: u64, content_slot: u64, digest: [32]u8, length: u64, private: u64 }, plan_keys),
    .Row = struct { id: u64, slot: u64, content_id: rsql.Positive },
    .cardinality = .{ .at_most = plan_keys },
});

pub fn Interning(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        imports: [capacity]Import = undefined,
        bytes: [capacity][]const u8 = undefined,
        ids: [capacity]u64 = undefined,
        len: usize = 0,

        pub fn add(self: *Self, bytes: []const u8, private: bool) usize {
            self.imports[self.len] = .ofBytes(bytes, private);
            self.bytes[self.len] = bytes;
            self.len += 1;
            return self.len - 1;
        }

        pub fn keys(self: *const Self, id: u64, content_slot: u8, list: *PlanLookup.Args.Buffer) void {
            for (self.imports[0..self.len], 0..) |value, slot| list.add(.{ .id = id, .slot = slot, .content_slot = content_slot, .digest = value.digest, .length = value.length, .private = @intFromBool(value.private) });
        }

        pub fn found(self: *Self, rows: anytype) error{CorruptStore}!void {
            var matching = rows;
            while (matching.next()) |row| {
                if (row.slot >= self.len or self.imports[row.slot].found != null) return error.CorruptStore;
                self.imports[row.slot].found = .{ .content_id = row.content_id };
            }
        }

        pub fn save(self: *Self, a: anytype) !void {
            for (self.imports[0..self.len], self.bytes[0..self.len], self.ids[0..self.len]) |*value, bytes, *id| id.* = try singleChunk(a, value, bytes);
        }
    };
}

pub fn openContentIdentity(lane: *store_core.Lane, reference: ContentReference, consumer: Consumer) !ContentLocation {
    return lane.host.queue().run(openContentIdentityHeld, lane, .{ reference, consumer });
}

fn openContentIdentityHeld(lane: *store_core.Lane, reference: ContentReference, consumer: Consumer) !ContentLocation {
    const entry = try store_core.enter(lane, .openContentIdentity, .none);
    defer entry.release();
    const id = try readContentId(&entry, reference, consumer);
    return .{ .lane = lane, .reference = reference, .content_id = id };
}

noinline fn readContentId(entry: *const store_core.Entry, reference: ContentReference, consumer: Consumer) !i64 {
    var a: Access(.read, error{}) = .open(entry);
    defer a.deinit();
    const result = contentIdOf(&a, reference, false);
    return switch (consumer) {
        .host => entry.finish(error{ContentIsParts}, result),
        .reply => entry.finishSessionRead(Ordinary.none, "content read", if (a.failure) |err| err else result),
    };
}

const lookup_public = rsql.Read(.{
    .sql = "SELECT content_id,form FROM content WHERE @same(digest,?1) AND @same(byte_length,?2) AND @same(private,?3) ORDER BY slot",
    .Args = struct { digest: [32]u8, length: u64, private: bool },
    .Row = struct { content_id: rsql.Positive, form: u8 },
    .cardinality = .each,
});

pub const Lookup = struct {
    row: ?lookup_public.Row = null,

    pub fn visit(self: *Lookup, row: *const lookup_public.Row) bool {
        self.row = row.*;
        return false;
    }

    pub fn queue(self: *Lookup, a: anytype, reference: ContentReference, private: bool) void {
        self.row = null;
        a.readEach(lookup_public, .{ .digest = reference.digest, .length = reference.length, .private = private }, 1, self);
    }

    pub fn id(self: Lookup) !u64 {
        const row = self.row orelse return error.CorruptStore;
        if (try parts.Form.decode(row.form) == .parts) return error.ContentIsParts;
        return row.content_id.get();
    }
};

pub fn contentIdOf(a: anytype, reference: ContentReference, private: bool) !i64 {
    var found: Lookup = .{};
    found.queue(a, reference, private);
    try store_access.runAs(a, error.CorruptStore);
    return @intCast(try found.id());
}

pub const DigestWitness = struct {
    check: *DigestCheck,
    reference: ContentReference,

    pub fn verify(self: DigestWitness, start: u64, bytes: []const u8) error{CorruptStore}!void {
        std.debug.assert(start == self.check.position);
        if (!self.check.absorb(self.reference, start, bytes)) return error.CorruptStore;
    }
};

pub fn readContent(lane: *store_core.Lane, window: *ContentWindow, start: u64, destination: []u8, witness: ?DigestWitness) !usize {
    if (lane.acceptsClients()) {
        try lane.readContentWindow(window, start, destination, witness);
    } else try lane.host.queue().run(readOwnedContentHeld, lane, .{ window, start, destination, witness });
    lane.noteContentRead(destination.len);
    return destination.len;
}

fn readOwnedContentHeld(lane: *store_core.Lane, window: *ContentWindow, start: u64, destination: []u8, witness: ?DigestWitness) !void {
    const entry = try store_core.enter(lane, .readOwnedContent, .none);
    defer entry.release();
    var a: Access(.read, error{}) = .open(&entry);
    defer a.deinit();
    try window.finishRead(entry, Ordinary.content, window.readHeld(&a, start, destination));
    if (witness) |check| try entry.finish(Ordinary.none, check.verify(start, destination));
}

fn readWindow(a: anytype, window: *ContentWindow, start: u64, destination: []u8) !void {
    if (destination.len == 0) return;
    const content_id: u64 = @intCast(window.content_id);
    const bytes = window.prefetch orelse return a.readRaw(content_id, start, destination);
    var filled: usize = 0;
    while (filled < destination.len) {
        const position = start + filled;
        if (window.prefetch_source != window.content_id or position < window.prefetch_start or
            position >= window.prefetch_start + window.prefetch_length)
        {
            window.prefetch_length = 0;
            const wanted: usize = @intCast(@min(bytes.len, window.reference.length - position));
            try a.readRaw(content_id, position, bytes[0..wanted]);
            window.recordPrefetch(position, wanted);
        }
        const offset: usize = @intCast(position - window.prefetch_start);
        const count = @min(destination.len - filled, window.prefetch_length - offset);
        @memcpy(destination[filled..][0..count], bytes[offset..][0..count]);
        filled += count;
    }
}

pub fn sealedIdentity(field: *const content_custody.ContentField) Import {
    return .{ .digest = field.digest, .length = field.length, .private = false };
}

noinline fn importBorrowed(a: anytype, field: *const content_custody.ContentField, bytes: []const u8, value: *Import) !u64 {
    if (!std.mem.eql(u8, &content_string.digest(bytes), &field.digest)) return error.ContentChanged;
    return writeBytes(a, value, bytes, .tracked);
}

pub fn importSealed(a: anytype, io: std.Io, field: *const content_custody.ContentField, value: *Import, faults: Faults) !u64 {
    std.debug.assert(field.state == .value);
    if (value.streamed) return value.found.?.content_id.get();
    if (a.batchesContent() and value.length > ContentCopy.chunk) return error.ContentTooLarge;
    if (field.borrowedBytes()) |bytes| return importBorrowed(a, field, bytes, value);
    if (field.sealedRange()) |range| return importRangeSlot(a, io, range, try importSlot(a, value), faults);
    if (field.length != 0 or !std.mem.eql(u8, &content_string.digest(""), &field.digest)) return error.MissingContentCustody;
    return @intCast((try importSlot(a, value)).id);
}

fn importRange(a: anytype, io: std.Io, range: content_custody.Range, value: *Import, faults: Faults) !u64 {
    std.debug.assert(!value.private and value.length == range.length and std.mem.eql(u8, &value.digest, &range.digest));
    const slot = try acquireSlot(a, value, .sequential);
    return importRangeSlot(a, io, range, slot, faults);
}

fn importRangeSlot(a: anytype, io: std.Io, range: content_custody.Range, slot: ContentSlot, faults: Faults) !u64 {
    const id: u64 = @intCast(slot.id);
    var copy: ContentCopy = .{};
    defer copy.close();
    if (!slot.existing and range.length != 0) copy.sink = try a.contentSink(id, range.length);
    try copy.writeRange(io, range, range.length, faults);
    return id;
}

const content_metadata_sql = "SELECT byte_length,digest,private,form FROM content WHERE content_id=?1";

pub const content_metadata = rsql.Read(.{
    .sql = content_metadata_sql,
    .Args = struct { content_id: u64 },
    .Row = struct { byte_length: u64, digest: [32]u8, private: bool, form: u8 = 0 },
    .cardinality = .one,
});

pub const content_field = rsql.Read(.{
    .sql = content_metadata_sql,
    .Args = content_metadata.Args,
    .Row = content_metadata.Row,
    .cardinality = .optional,
});

pub const ContentCopy = struct {
    const chunk = @import("../schema.zig").content_chunk_bytes;
    const Input = union(enum) {
        bytes: []const u8,
        file: struct { io: std.Io, range: content_custody.Range, faults: Faults },
    };
    hash: @TypeOf(content_string.hasher()) = content_string.hasher(),
    offset: u64 = 0,
    sink: ?store_access.ContentSink = null,

    pub fn close(copy: *ContentCopy) void {
        if (copy.sink) |sink| sink.close();
        copy.sink = null;
    }

    pub fn pageSealed(a: anytype, io: std.Io, field: *const content_custody.ContentField, value: *Import, faults: Faults) !bool {
        if (!needsPages(a, value)) return deferChunk(a, value);
        const input: Input = if (field.borrowedBytes()) |bytes| .{ .bytes = bytes } else .{ .file = .{
            .io = io,
            .range = field.sealedRange() orelse return error.MissingContentCustody,
            .faults = faults,
        } };
        return advance(a, value, input, .tracked);
    }

    pub fn saveBytes(a: anytype, value: *Import, bytes: []const u8) !?u64 {
        return save(a, value, bytes, .tracked);
    }

    pub fn saveSequential(a: anytype, value: *Import, bytes: []const u8) !?u64 {
        return save(a, value, bytes, .sequential);
    }

    fn save(a: anytype, value: *Import, bytes: []const u8, policy: Policy) !?u64 {
        if (try deferChunk(a, value)) return null;
        if (needsPages(a, value) and try advance(a, value, .{ .bytes = bytes }, policy)) return null;
        return try writeBytes(a, value, bytes, policy);
    }

    pub fn savePart(a: anytype, io: std.Io, range: content_custody.Range, value: *Import, faults: Faults) !?u64 {
        if (try deferChunk(a, value)) return null;
        if (needsPages(a, value) and try advance(a, value, .{ .file = .{ .io = io, .range = range, .faults = faults } }, .sequential)) return null;
        if (value.streamed) return value.found.?.content_id.get();
        return try importRange(a, io, range, value, faults);
    }

    fn deferChunk(a: anytype, value: *const Import) !bool {
        if (value.found != null or value.length == 0 or value.length > chunk or !a.batchesContent()) return false;
        return !try a.chunkFits(std.math.maxInt(u64), 0, @intCast(value.length));
    }

    fn needsPages(a: anytype, value: *const Import) bool {
        return !value.streamed and value.length > chunk and a.batchesContent();
    }

    pub fn begin(copy: *ContentCopy, a: anytype, id: u64, value: *const Import) !void {
        if (value.form == .parts) copy.hash = parts.Digest.init().hash;
        copy.sink = try a.contentSink(id, value.length);
    }

    pub fn position(copy: *const ContentCopy) u64 {
        return copy.offset;
    }

    pub fn generate(copy: *ContentCopy, a: anytype, id: u64, value: *const Import, source: anytype) !bool {
        errdefer copy.close();
        var window: [import_window_bytes]u8 = undefined;
        while (copy.offset < value.length) {
            const n: usize = @intCast(@min(chunk, value.length - copy.offset));
            if (copy.sink != null and a.batchesContent() and !try a.chunkFits(id, copy.offset / chunk, n)) return true;
            const end = copy.offset + n;
            while (copy.offset < end) {
                const wanted: usize = @intCast(@min(window.len, end - copy.offset));
                const count = try source.read(window[0..wanted]);
                if (count == 0) return error.ContentChanged;
                copy.hash.update(window[0..count]);
                if (copy.sink) |sink| try sink.write(window[0..count], copy.offset);
                copy.offset += count;
            }
        }
        if (try source.read(window[0..1]) != 0 or !std.mem.eql(u8, &copy.hash.finalResult(), &value.digest)) return error.ContentChanged;
        copy.close();
        copy.* = .{};
        return false;
    }

    fn advance(a: anytype, value: *Import, input: Input, policy: Policy) !bool {
        const copy = try a.contentCopy();
        errdefer copy.close();
        if (copy.sink == null) {
            const slot = try acquireSlot(a, value, policy);
            if (!slot.existing) copy.sink = try a.contentSink(@intCast(slot.id), value.length);
        }
        const id = value.found.?.content_id.get();
        while (copy.offset < value.length) {
            const n: usize = @intCast(@min(chunk, value.length - copy.offset));
            if (copy.sink != null and !try a.chunkFits(id, copy.offset / chunk, n)) return true;
            const end = copy.offset + n;
            switch (input) {
                .bytes => |bytes| {
                    const part = bytes[@intCast(copy.offset)..@intCast(end)];
                    copy.hash.update(part);
                    if (copy.sink) |sink| try sink.write(part, copy.offset);
                    copy.offset = end;
                    if (end == value.length and !std.mem.eql(u8, &copy.hash.finalResult(), &value.digest)) return error.ContentChanged;
                },
                .file => |file| try copy.writeRange(file.io, file.range, end, file.faults),
            }
        }
        const sent = copy.sink != null;
        copy.close();
        copy.* = .{};
        value.streamed = true;
        return sent;
    }

    fn writeRange(copy: *ContentCopy, io: std.Io, range: content_custody.Range, end: u64, faults: Faults) !void {
        if (copy.offset == 0) {
            const last = std.math.add(u64, range.offset, range.length) catch return error.ContentChanged;
            if (last > range.sealed_length or try range.file.length(io) != range.sealed_length) return error.ContentChanged;
        }
        var window: [conversation_read.content_window_bytes]u8 = undefined;
        while (copy.offset < end) {
            const wanted: usize = @intCast(@min(end - copy.offset, window.len));
            const count = try range.file.readPositionalAll(io, window[0..wanted], range.offset + copy.offset);
            if (count != wanted) return error.ContentReadFailed;
            if (faults.content_read) return error.InjectedContentReadFailure;
            copy.hash.update(window[0..count]);
            if (copy.sink) |sink| {
                try sink.write(window[0..count], copy.offset);
                if (faults.content_import) return error.InjectedContentImportFailure;
            }
            copy.offset += count;
        }
        if (end != range.length) return;
        if (try range.file.length(io) != range.sealed_length) return error.ContentChanged;
        if (!std.mem.eql(u8, &copy.hash.finalResult(), &range.digest)) return error.ContentChanged;
    }
};

const content_prefetch_bytes = 128 * 1024;
pub const import_window_bytes = 512;

test "repeating an unanswered content window preserves earlier bytes and the final short window" {
    const source = "1234567";
    const Reader = struct {
        pub fn readRaw(_: *@This(), id: u64, offset: u64, destination: []u8) !void {
            try std.testing.expectEqual(1, id);
            @memcpy(destination, source[@intCast(offset)..][0..destination.len]);
        }
    };
    var reader: Reader = .{};
    var buffer: [3]u8 = undefined;
    var windows: Windows = .{ .content_id = 1, .reference = .{ .length = source.len, .digest = content_string.digest(source) }, .buffer = &buffer };
    for ([_][]const u8{ "123", "456", "7" }) |expected| {
        try std.testing.expect(try windows.next(&reader));
        @memset(&buffer, 0);
        try windows.repeat(&reader);
        try std.testing.expectEqualStrings(expected, try windows.window());
    }
    try std.testing.expect(!try windows.next(&reader));
}
