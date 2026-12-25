const std = @import("std");
const read = @import("diagnostic_read.zig");
const diagnostic = @import("diagnostic.zig");
const protocol = @import("protocol.zig");
const H = protocol.Hole;
const address = @import("diagnostic_key.zig");
const Key = address.Key;

pub const Query = struct {
    session: @FieldType(read.Request, "session") = .{},
    selector: union(enum) { one: read.Subject, list: ?address.Token } = .{ .list = null },

    pub fn validate(self: *const Query, store: []const u8) error{InvalidCursor}!?read.Cursor {
        switch (self.selector) {
            .one => |subject| if (!subject.valid()) return error.InvalidCursor,
            .list => |maybe| if (maybe) |token| {
                const cursor = try address.decode(store, token.slice());
                if (!self.session.eql(&cursor.session)) return error.InvalidCursor;
                return cursor;
            },
        }
        return null;
    }
};

pub const ClientPage = struct {
    rows: @FieldType(read.Page, "rows") = undefined,
    count: @FieldType(read.Page, "count") = 0,
    next: ?address.Token = null,
};

const field = @import("wire_field.zig");
const Decimal = field.JsonString(20);
const CauseTag = std.meta.Tag(diagnostic.Cause);

const small_digits = std.fmt.count("{d}", .{std.math.maxInt(u16)});
const small_id_bytes = small_digits + 2;

const CauseJson = struct {
    value: diagnostic.Cause,
    pub const openapi_name = "DiagnosticCause";
    pub const json_shape = .{ "{\"kind\":\"", H{ .tag = CauseTag }, "\",\"detail\":", H{ .optional_string = 32 }, ",\"http\":", H.optional_id, "}" };
    pub const max_json_bytes = blk: {
        var largest = 0;
        const variants = @typeInfo(diagnostic.Cause).@"union";
        for (variants.field_names, variants.field_types) |name, Payload| {
            const detail = switch (Payload) {
                void, u16 => "null".len,
                else => H.maxBytes(.{ .optional_tag = Payload }),
            };
            const http = if (Payload == u16) small_id_bytes else "null".len;
            largest = @max(largest, name.len + detail + http);
        }
        break :blk protocol.shapeBytes(json_shape) - H.maxBytes(.{ .tag = CauseTag }) - H.maxBytes(.{ .optional_string = 32 }) - H.maxBytes(.optional_id) + largest;
    };

    pub fn writeJson(self: CauseJson, out: *std.Io.Writer) !void {
        const detail: ?[]const u8 = switch (self.value) {
            .unknown, .interrupted, .http => null,
            inline else => |value| @tagName(value),
        };
        const http: ?u64 = if (self.value == .http) self.value.http else null;
        try protocol.writeShape(out, json_shape, .{ std.meta.activeTag(self.value), detail, http });
    }

    const Wire = struct {
        kind: field.JsonEnum(CauseTag),
        detail: ?field.JsonString(32),
        http: ?Decimal,

        fn parse(self: *const Wire) !diagnostic.Cause {
            if ((self.kind.value == .http) != (self.http != null)) return error.InvalidResponse;
            return switch (self.kind.value) {
                .unknown, .interrupted => |tag| if (self.detail != null) error.InvalidResponse else if (tag == .unknown) .unknown else .interrupted,
                .http => if (self.detail != null) error.InvalidResponse else .{ .http = try small(self.http.?) },
                inline else => |tag| blk: {
                    const T = @FieldType(diagnostic.Cause, @tagName(tag));
                    const detail = self.detail orelse return error.InvalidResponse;
                    break :blk @unionInit(diagnostic.Cause, @tagName(tag), std.meta.stringToEnum(T, detail.slice()) orelse return error.InvalidResponse);
                },
            };
        }
    };
};

fn small(value: Decimal) !u16 {
    return std.math.cast(u16, try field.decimalId(value, true)) orelse error.InvalidResponse;
}

const FactJson = struct {
    value: diagnostic.Fact,
    pub const openapi_name = "DiagnosticFact";
    pub const json_shape = .{ "{\"cause\":", H{ .json = CauseJson }, ",\"effect\":\"", H{ .tag = diagnostic.Effect }, "\",\"status\":", H.optional_id, ",\"declaration\":", H.optional_id, "}" };
    pub const max_json_bytes = protocol.shapeBytes(json_shape) - 2 * H.maxBytes(.optional_id) + 2 * small_id_bytes;

    pub fn writeJson(self: FactJson, out: *std.Io.Writer) !void {
        const fact = self.value;
        try protocol.writeShape(out, json_shape, .{ CauseJson{ .value = fact.cause }, fact.effect, if (fact.status) |status| @as(u64, status) else null, if (fact.declaration) |index| @as(u64, index) else null });
    }

    const Wire = struct {
        cause: CauseJson.Wire,
        effect: field.JsonEnum(diagnostic.Effect),
        status: ?Decimal,
        declaration: ?Decimal,

        fn parse(self: *const Wire) !diagnostic.Fact {
            const status = if (self.status) |s| try small(s) else null;
            if (status == 0) return error.InvalidResponse;
            return .{ .cause = try self.cause.parse(), .effect = self.effect.value, .status = status, .declaration = if (self.declaration) |d| try small(d) else null };
        }
    };
};

pub const EvidenceJson = struct {
    value: diagnostic.Evidence,
    pub const openapi_name = "DiagnosticEvidence";
    pub const json_shape = .{ "{\"primary\":", H{ .json = FactJson }, ",\"renewal\":", H{ .optional_json = FactJson }, ",\"cleanup\":", H{ .optional_json = CauseJson }, ",\"capture\":\"", H{ .tag = diagnostic.Capture }, "\",\"dropped\":\"", H.decimal, "\"}" };
    pub const max_json_bytes = protocol.shapeBytes(json_shape) - H.maxBytes(.decimal) + small_digits;

    pub fn writeJson(self: EvidenceJson, out: *std.Io.Writer) !void {
        const v = self.value;
        try protocol.writeShape(out, json_shape, .{ FactJson{ .value = v.primary }, if (v.renewal) |r| FactJson{ .value = r } else null, if (v.cleanup) |c| CauseJson{ .value = c } else null, v.capture, v.dropped });
    }

    pub const Wire = struct {
        primary: FactJson.Wire,
        renewal: ?FactJson.Wire,
        cleanup: ?CauseJson.Wire,
        capture: field.JsonEnum(diagnostic.Capture),
        dropped: Decimal,

        pub fn parse(self: *const Wire) !diagnostic.Evidence {
            const value: diagnostic.Evidence = .{ .primary = try self.primary.parse(), .renewal = if (self.renewal) |r| try r.parse() else null, .cleanup = if (self.cleanup) |c| try c.parse() else null, .capture = self.capture.value, .dropped = try small(self.dropped) };
            return diagnostic.Evidence.decode(&value.encode()) orelse error.InvalidResponse;
        }
    };
};

pub const page_head = .{"{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"diagnostics\",\"rows\":["};
pub const row_shape = .{ "{\"observed_at\":\"", H.decimal, "\"" } ++ protocol.diagnostics_request.key_shape ++ .{ ",\"retry_due_ms\":", H.optional_id, ",\"claimed\":", H.boolean, ",\"settled\":", H.boolean, ",\"evidence\":", H{ .optional_json = EvidenceJson }, ",\"decoder_reason\":", H{ .optional_tag = read.DecoderReason }, "}" };
pub const page_tail = .{ "],\"next\":", H{ .optional_string = address.cursor_bytes }, "}" };
pub const max_bytes = protocol.shapeBytes(page_head) + protocol.jsonListBytes(read.Page.capacity, protocol.shapeBytes(row_shape)) + protocol.shapeBytes(page_tail);

pub fn writePage(out: *std.Io.Writer, store: []const u8, page: *const read.Page) !void {
    const token = if (page.next) |next| address.encode(store, next) else null;
    try writeRows(out, page.rows[0..page.count], token);
}

pub fn writeRows(out: *std.Io.Writer, rows: []const read.Row, token: ?address.Token) !void {
    try protocol.writeShape(out, page_head, .{});
    for (rows, 0..) |row, i| {
        if (i != 0) try out.writeByte(',');
        try (RowJson{ .value = row }).writeJson(out);
    }
    try protocol.writeShape(out, page_tail, .{if (token) |*t| t.slice() else null});
}

pub fn render(out: protocol.JsonOut, store: []const u8, page: *const read.Page) error{BufferTooLarge}!void {
    writePage(out.writer, store, page) catch return error.BufferTooLarge;
}

fn timestamp(value: Decimal) !u64 {
    const n = try field.decimalId(value, true);
    if (n > std.math.maxInt(i64)) return error.InvalidResponse;
    return n;
}

pub const RowJson = struct {
    value: read.Row,
    pub const openapi_name = "DiagnosticRow";
    pub const json_shape = row_shape;
    pub const max_json_bytes = protocol.shapeBytes(row_shape);

    pub fn optional(value: ?read.Row) ?RowJson {
        return if (value) |row| .{ .value = row } else null;
    }

    pub fn writeJson(self: RowJson, out: *std.Io.Writer) !void {
        const row = self.value;
        const key = Key.of(row.subject);
        try protocol.writeShape(out, row_shape, .{ row.observed_at, key.owner, key.id, key.occurrence, row.retry_due_ms, row.claimed, row.settled, if (row.evidence) |e| EvidenceJson{ .value = e } else null, row.decoder_reason });
    }
};

pub const WireRow = struct {
    observed_at: Decimal,
    owner: field.JsonEnum(address.Owner),
    id: Decimal,
    occurrence: Decimal,
    retry_due_ms: ?Decimal,
    claimed: bool,
    settled: bool,
    evidence: ?EvidenceJson.Wire,
    decoder_reason: ?field.JsonEnum(read.DecoderReason) = null,

    pub fn parse(self: *const WireRow) !read.Row {
        const key: Key = .{ .owner = self.owner.value, .id = try field.decimalId(self.id, false), .occurrence = try field.decimalId(self.occurrence, true) };
        const subject = key.subjectOf() catch return error.InvalidResponse;
        if (!self.settled and !self.claimed) return error.InvalidResponse;
        if (self.claimed and (subject != .model or @import("retry_policy.zig").isFinal(subject.model.attempt))) return error.InvalidResponse;
        if (subject == .action and self.retry_due_ms != null) return error.InvalidResponse;
        if (self.retry_due_ms != null and (!self.settled or subject.model.attempt >= @import("retry_policy.zig").maximum_attempts)) return error.InvalidResponse;
        var row: read.Row = .{ .subject = subject, .observed_at = try timestamp(self.observed_at), .retry_due_ms = if (self.retry_due_ms) |due| try timestamp(due) else null, .claimed = self.claimed, .settled = self.settled, .evidence = if (self.evidence) |*e| try e.parse() else null };
        if (self.decoder_reason) |reason| {
            if (!row.accepts(reason.value)) return error.InvalidResponse;
            row.decoder_reason = reason.value;
        }
        return row;
    }
};

fn before(a: read.Subject, b: read.Subject) bool {
    const left = Key.of(a);
    const right = Key.of(b);
    if ((left.owner == .model) != (right.owner == .model)) return left.owner == .model;
    if (left.id != right.id) return left.id < right.id;
    if (left.occurrence != right.occurrence) return left.occurrence < right.occurrence;
    return @backingInt(left.owner) < @backingInt(right.owner);
}

pub fn parsePage(bytes: []const u8, store: []const u8, query: *const Query) !ClientPage {
    const Wire = struct {
        version: field.JsonString(8),
        type: field.JsonString(16),
        rows: field.JsonArray(WireRow, read.Page.capacity),
        next: ?field.JsonString(address.cursor_bytes),
    };
    if (bytes.len > max_bytes) return error.InvalidResponse;
    var scratch: [max_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const wire = std.json.parseFromSliceLeaky(Wire, fixed.allocator(), bytes, .{}) catch return error.InvalidResponse;
    if (!wire.version.eql(protocol.wire_version) or !wire.type.eql("diagnostics")) return error.InvalidResponse;
    var page: ClientPage = .{};
    const prior = try query.validate(store);
    if (query.selector == .one and (wire.rows.count > 1 or wire.next != null)) return error.InvalidResponse;
    var previous: ?read.Subject = if (prior) |cursor| cursor.after else null;
    for (wire.rows.slice()) |*item| {
        const row = try item.parse();
        if (query.selector == .one and !std.meta.eql(query.selector.one, row.subject)) return error.InvalidResponse;
        if (previous) |p| if (!before(p, row.subject)) return error.InvalidResponse;
        previous = row.subject;
        page.rows[page.count] = row;
        page.count += 1;
    }
    if (wire.next) |*token| {
        const next = address.decode(store, token.slice()) catch return error.InvalidResponse;
        if (!query.session.eql(&next.session)) return error.InvalidResponse;
        if (prior) |cursor| if (next.created_seq != cursor.created_seq or !before(cursor.after, next.after)) return error.InvalidResponse;
        if (previous) |p| if (before(next.after, p)) return error.InvalidResponse;
        page.next = try address.Token.from(token.slice());
    }
    return page;
}

test "diagnostics page preserves the claim and renewal without private response data" {
    const subject: read.Subject = .{ .model = .{ .operation = 7, .attempt = 1 } };
    var query: Query = .{ .selector = .{ .one = subject } };
    try query.session.set("k7m2qx");
    var page: read.Page = .{ .count = 1 };
    page.rows[0] = .{ .subject = subject, .observed_at = 5, .claimed = true, .evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered }, .renewal = .{ .cause = .{ .credential = .renewal }, .effect = .answered, .status = 503 }, .cleanup = .{ .storage = .capacity } } };
    var bytes: [max_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writePage(&out, "store", &page);
    const result = try parsePage(out.buffered(), "store", &query);
    try std.testing.expectEqualDeep(page.rows[0], result.rows[0]);
    const start = std.mem.indexOf(u8, out.buffered(), "\"status\":\"503\"").? + "\"status\":\"".len;
    var invalid = bytes;
    invalid[start] = '0';
    const end = out.buffered().len - 2;
    @memmove(invalid[start + 1 .. end], bytes[start + 3 .. out.buffered().len]);
    try std.testing.expectError(error.InvalidResponse, parsePage(invalid[0..end], "store", &query));
    query.selector.one.model.operation += 1;
    try std.testing.expectError(error.InvalidResponse, parsePage(out.buffered(), "store", &query));
    query.selector = .{ .list = null };
    const offset = std.mem.indexOf(u8, out.buffered(), "\"detail\":\"renewal\"").? + "\"detail\":\"".len;
    @memcpy(bytes[offset..][0..7], "private");
    try std.testing.expectError(error.InvalidResponse, parsePage(out.buffered(), "store", &query));
}

test "diagnostic continuation retains its issuing Store through a client round trip" {
    var query: Query = .{};
    try query.session.set("k7m2qx");
    const page: read.Page = .{ .next = .{ .session = "k7m2qx".*, .created_seq = 2, .after = .{ .model = .{ .operation = 5, .attempt = 1 } } } };
    var bytes: [max_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writePage(&out, "store-a", &page);
    const parsed = try parsePage(out.buffered(), "store-a", &query);
    query.selector = .{ .list = parsed.next };
    try std.testing.expectEqualDeep(page.next, try query.validate("store-a"));
    try std.testing.expectError(error.InvalidCursor, query.validate("store-b"));
    try query.session.set("v948er");
    try std.testing.expectError(error.InvalidCursor, query.validate("store-a"));
}

test "diagnostics reject timestamps beyond the signed Store range" {
    const subject: read.Subject = .{ .model = .{ .operation = 3, .attempt = 2 } };
    const query: Query = .{ .selector = .{ .one = subject } };
    const limit = std.math.maxInt(i64);
    var page: read.Page = .{ .count = 1 };
    for ([_][2]u64{ .{ limit, limit }, .{ limit + 1, limit }, .{ limit, limit + 1 } }, 0..) |times, i| {
        page.rows[0] = .{ .subject = subject, .observed_at = times[0], .retry_due_ms = times[1], .evidence = null };
        var bytes: [max_bytes]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try writePage(&out, "store", &page);
        const result = parsePage(out.buffered(), "store", &query);
        if (i == 0) try std.testing.expectEqualDeep(page.rows[0], (try result).rows[0]) else try std.testing.expectError(error.InvalidResponse, result);
    }
}

test "diagnostics refuse a fourth attempt that claims another credential exchange" {
    const subject: read.Subject = .{ .model = .{ .operation = 3, .attempt = @import("retry_policy.zig").maximum_attempts } };
    const query: Query = .{ .selector = .{ .one = subject } };
    var page: read.Page = .{ .count = 1 };
    page.rows[0] = .{ .subject = subject, .observed_at = 1, .claimed = true, .evidence = null };
    var bytes: [max_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writePage(&out, "store", &page);
    try std.testing.expectError(error.InvalidResponse, parsePage(out.buffered(), "store", &query));
}

test "diagnostics page fits a full set of populated evidence rows" {
    var page: read.Page = .{ .count = read.Page.capacity };
    const fact: diagnostic.Fact = .{ .cause = .{ .provider = .unsupported_output }, .effect = .answered, .status = 503, .declaration = std.math.maxInt(u16) };
    for (&page.rows, 1..) |*row, operation| row.* = .{
        .subject = .{ .model = .{ .operation = operation, .attempt = 1 } },
        .observed_at = std.math.maxInt(i64),
        .retry_due_ms = std.math.maxInt(i64),
        .claimed = true,
        .evidence = .{ .primary = fact, .renewal = fact, .cleanup = fact.cause, .capture = .inapplicable, .dropped = std.math.maxInt(u16) },
    };
    var bytes: [max_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writePage(&out, "store", &page);
    const decoded = try parsePage(out.buffered(), "store", &.{});
    try std.testing.expectEqualDeep(page.rows, decoded.rows);
}

test "the widest diagnostic evidence reaches its hand-written bounds" {
    var widest: diagnostic.Cause = .unknown;
    var bytes: usize = 0;
    const variants = @typeInfo(diagnostic.Cause).@"union";
    inline for (variants.field_names, variants.field_types) |name, Payload| {
        const causes: []const diagnostic.Cause = comptime switch (Payload) {
            void => &.{@unionInit(diagnostic.Cause, name, {})},
            u16 => &.{@unionInit(diagnostic.Cause, name, std.math.maxInt(u16))},
            else => blk: {
                var all: []const diagnostic.Cause = &.{};
                for (std.meta.tags(Payload)) |detail| all = all ++ .{@unionInit(diagnostic.Cause, name, detail)};
                break :blk all;
            },
        };
        for (causes) |cause| {
            var buffer: [CauseJson.max_json_bytes]u8 = undefined;
            var out = std.Io.Writer.fixed(&buffer);
            try (CauseJson{ .value = cause }).writeJson(&out);
            if (out.end > bytes) {
                bytes = out.end;
                widest = cause;
            }
        }
    }
    try std.testing.expectEqual(CauseJson.max_json_bytes, bytes);
    const Longest = struct {
        fn tag(comptime E: type) E {
            var longest = std.meta.tags(E)[0];
            for (std.meta.tags(E)) |value| if (@tagName(value).len > @tagName(longest).len) {
                longest = value;
            };
            return longest;
        }
    };
    const fact: diagnostic.Fact = .{ .cause = widest, .effect = Longest.tag(diagnostic.Effect), .status = std.math.maxInt(u16), .declaration = std.math.maxInt(u16) };
    var fact_buffer: [FactJson.max_json_bytes]u8 = undefined;
    var fact_out = std.Io.Writer.fixed(&fact_buffer);
    try (FactJson{ .value = fact }).writeJson(&fact_out);
    try std.testing.expectEqual(FactJson.max_json_bytes, fact_out.end);
    var buffer: [EvidenceJson.max_json_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try (EvidenceJson{ .value = .{ .primary = fact, .renewal = fact, .cleanup = widest, .capture = Longest.tag(diagnostic.Capture), .dropped = std.math.maxInt(u16) } }).writeJson(&out);
    try std.testing.expectEqual(EvidenceJson.max_json_bytes, out.end);
}

test "decoder reasons require an answered HTTP 200 on a settled model attempt" {
    var page: read.Page = .{ .count = read.Page.capacity };
    for (&page.rows, 1..) |*row, operation| row.* = .{
        .subject = .{ .model = .{ .operation = operation, .attempt = 1 } },
        .observed_at = std.math.maxInt(i64),
        .decoder_reason = .UnsupportedMetadataAuthority,
        .evidence = .{ .primary = .{ .cause = .{ .provider = .unsupported_output }, .effect = .answered, .status = 200 } },
    };
    var bytes: [max_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writePage(&out, "store", &page);
    const parsed = try parsePage(out.buffered(), "store", &.{});
    try std.testing.expectEqualDeep(page.rows, parsed.rows);
    page.count = 1;
    for (0..8) |i| {
        const row = &page.rows[0];
        row.* = parsed.rows[0];
        switch (i) {
            0 => row.retry_due_ms = 10,
            1 => row.claimed = true,
            2 => row.subject = .{ .action = .{ .id = 1, .occurrence = 1, .edge = .attempted } },
            3 => row.evidence = null,
            4 => row.evidence.?.primary.status = 503,
            5 => row.evidence.?.primary.status = null,
            6 => row.evidence.?.primary.cause = .{ .provider = .malformed_output },
            7 => row.evidence.?.primary = .{ .cause = .{ .provider = .unsupported_output }, .effect = .possible },
            else => unreachable,
        }
        out.end = 0;
        try writePage(&out, "store", &page);
        try std.testing.expectError(error.InvalidResponse, parsePage(out.buffered(), "store", &.{}));
    }
}
