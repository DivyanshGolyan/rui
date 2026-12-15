const std = @import("std");
const history_totals = @import("../../history_totals.zig");
const parts = @import("../../input_parts.zig");
const capture = @import("../../InputCapture.zig");
const custody = @import("../../content_custody.zig");
const content = @import("content.zig");
const content_value = @import("../../content_value.zig");
const core = @import("../Store.zig");
const rsql = @import("../rsql.zig");
const change_ring = @import("../../change_ring.zig");
const transition = @import("../transition.zig");

pub const Source = union(enum) {
    text: union(enum) {
        sealed: *const custody.ContentField,
        slice: []const u8,
        retained: struct { content_id: u64, reference: content.ContentReference },
    },
    captured: capture.Loan,

    pub fn reference(self: Source) !parts.Reference {
        switch (self) {
            .text => |text| return .{ .bytes = switch (text) {
                .sealed => |field| .{ .length = field.length, .digest = field.digest },
                .slice => |bytes| .{ .length = bytes.len, .digest = @import("../../content_string.zig").digest(bytes) },
                .retained => |value| value.reference,
            } },
            .captured => |loan| {
                if (loan.count == 0) return error.EmptyInput;
                if (loan.count > parts.max_parts) return error.TooManyInputParts;
                var encoder: parts.Manifest.Encoder = .{};
                var cursor = loan.cursor();
                var bytes: [parts.Manifest.max_entry_bytes]u8 = undefined;
                while (try cursor.next()) |part| {
                    const identity: parts.Identity = .{ .length = part.range.length, .digest = part.range.digest, .kind = part.kind };
                    _ = try encoder.append(&identity, &bytes);
                }
                return encoder.finish();
            },
        }
    }
};

pub const Saved = struct {
    content_id: u64,
    reference: parts.Reference,

    pub fn sized(self: Saved) history_totals.Sized {
        return .{ .bytes = self.reference.identity().length, .part = self.reference == .parts };
    }
};
pub const Step = union(enum) { round, saved: Saved };

const insert_part = rsql.Write(.{
    .sql = "INSERT INTO content_part(content_id,ordinal,part_content_id) VALUES(?1,?2,?3)",
    .Args = struct { content_id: u64, ordinal: u32, part_content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Saving = struct {
    source: Source,
    reference: parts.Reference,
    stage: enum { start, value, part, done } = .start,
    value: content.Import = undefined,
    part: content.Import = undefined,
    cursor: ?capture.Cursor = null,
    selected: ?capture.Part = null,
    content_id: u64 = 0,
    ordinal: u32 = 0,

    pub fn init(source: Source) !Saving {
        const reference = try source.reference();
        const identity = reference.identity();
        return .{ .source = source, .reference = reference, .value = .{
            .digest = identity.digest,
            .length = identity.length,
            .private = false,
            .form = std.meta.activeTag(reference),
        }, .cursor = switch (source) {
            .captured => |loan| loan.cursor(),
            .text => null,
        } };
    }

    pub fn restart(self: *Saving) void {
        self.stage = .start;
        self.value.found = null;
        self.cursor = switch (self.source) {
            .captured => |loan| loan.cursor(),
            .text => null,
        };
        self.selected = null;
        self.content_id = 0;
        self.ordinal = 0;
    }

    pub fn saveBytes(a: anytype, value: *content.Import, bytes: []const u8, faults: core.Faults) !u64 {
        if (faults.content_import) return error.InjectedContentImportFailure;
        return content.importBytes(a, value, bytes);
    }

    pub fn saveSealed(a: anytype, io: std.Io, value: *content.Import, field: *const custody.ContentField, faults: core.Faults) !u64 {
        if (faults.content_import) return error.InjectedContentImportFailure;
        return content.importSealed(a, io, field, value, faults);
    }

    pub fn saveRetained(value: *const content.Import, content_id: u64, faults: core.Faults) !u64 {
        if (faults.content_import) return error.InjectedContentImportFailure;
        const found = value.found orelse return error.CorruptStore;
        if (found.content_id.get() != content_id) return error.CorruptStore;
        return content_id;
    }

    noinline fn select(self: *Saving) !void {
        self.selected = try self.cursor.?.next() orelse return error.ContentChanged;
        const range = self.selected.?.range;
        self.part = .{ .digest = range.digest, .length = range.length, .private = false };
    }

    noinline fn writeManifest(self: *Saving, a: anytype) !void {
        const sink = try a.contentSink(self.content_id, self.value.length);
        defer sink.close();
        try self.writeManifestTo(sink);
    }

    noinline fn writeManifestTo(self: *Saving, sink: anytype) !void {
        const loan = self.source.captured;
        var cursor = loan.cursor();
        var encoder: parts.Manifest.Encoder = .{};
        var entry: [parts.Manifest.max_entry_bytes]u8 = undefined;
        var offset: u64 = 0;
        while (try cursor.next()) |selected| {
            const identity: parts.Identity = .{ .length = selected.range.length, .digest = selected.range.digest, .kind = selected.kind };
            const bytes = try encoder.append(&identity, &entry);
            try sink.write(bytes, offset);
            offset += bytes.len;
        }
        var trailer: [parts.Manifest.trailer_bytes]u8 = undefined;
        std.mem.writeInt(u64, &trailer, encoder.digest.count, .big);
        try sink.write(&trailer, offset);
        const actual = try encoder.finish();
        if (actual != .parts or actual.parts.length != self.value.length or !std.mem.eql(u8, &actual.parts.digest, &self.value.digest)) return error.ContentChanged;
    }

    pub fn step(self: *Saving, a: anytype, io: std.Io, faults: core.Faults) !Step {
        switch (self.stage) {
            .start => {
                content.lookup(a, &self.value);
                if (self.source == .captured and self.reference == .parts) {
                    try self.select();
                    content.lookup(a, &self.part);
                }
                self.stage = .value;
                return .round;
            },
            .value => {
                if (self.reference == .bytes) {
                    self.content_id = switch (self.source) {
                        .text => |text| switch (text) {
                            .sealed => |field| try content.importSealed(a, io, field, &self.value, faults),
                            .slice => |bytes| try content.importBytes(a, &self.value, bytes),
                            .retained => |retained| retained: {
                                const found = self.value.found orelse return error.CorruptStore;
                                if (found.content_id.get() != retained.content_id) return error.CorruptStore;
                                break :retained retained.content_id;
                            },
                        },
                        .captured => captured: {
                            try self.select();
                            break :captured try content.importRange(a, io, self.selected.?.range, &self.value, faults);
                        },
                    };
                    self.stage = .done;
                    return .{ .saved = .{ .content_id = self.content_id, .reference = self.reference } };
                }
                if (self.value.found) |row| {
                    self.content_id = row.content_id.get();
                    self.stage = .done;
                    return .{ .saved = .{ .content_id = self.content_id, .reference = self.reference } };
                }
                self.content_id = try content.insertRow(a, &self.value);
                try self.writeManifest(a);
                self.stage = .part;
                return self.savePart(a, io, faults);
            },
            .part => return self.savePart(a, io, faults),
            .done => unreachable,
        }
    }

    fn savePart(self: *Saving, a: anytype, io: std.Io, faults: core.Faults) !Step {
        const id = try content.importRange(a, io, self.selected.?.range, &self.part, faults);
        a.write(insert_part, .{ .content_id = self.content_id, .ordinal = self.ordinal, .part_content_id = id });
        self.ordinal += 1;
        if (self.ordinal == self.source.captured.count) {
            if (try self.cursor.?.next() != null) return error.ContentChanged;
            self.stage = .done;
            return .{ .saved = .{ .content_id = self.content_id, .reference = self.reference } };
        }
        try self.select();
        content.lookup(a, &self.part);
        return .round;
    }
};

const insert_part_by_digest = rsql.Write(.{
    .sql = "INSERT INTO content_part(content_id,ordinal,part_content_id) SELECT ?1,?2,c.content_id FROM content c WHERE c.digest=?3 AND c.byte_length=?4 AND c.private=0",
    .Args = struct { content_id: u64, ordinal: u32, digest: [32]u8, length: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleActionAttemptBinding } },
});

pub const ContentPlan = struct {
    pub const path: transition.Path = .edge;
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id," ++ rsql.session_head_columns ++ " FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id }),
        .Row = struct { id: u64, head: rsql.SessionHead },
        .cardinality = .each,
    });
    pub const lookups = .{content.PlanLookup};
    pub const writes = .{};
    pub const page_parts = content.plan_keys - 1;

    pub const Input = struct {
        id: u64,
        session: change_ring.Id,
        saving: *const Saving,
        first: u32,

        pub fn last(input: *const Input) bool {
            return input.saving.reference == .bytes or input.first + page_parts >= input.saving.source.captured.count;
        }

        fn count(input: *const Input) u32 {
            if (input.saving.reference == .bytes) return 0;
            return @min(page_parts, input.saving.source.captured.count - input.first);
        }
    };
    pub const Failure = error{ CorruptStore, ContentChanged };
    pub const Guards = error{StaleActionAttemptBinding};
    pub const Identities = struct {};
    pub const Result = ?Saved;
    pub const Effect = void;
    pub const Values = struct { input: Input, contents: Page };

    pub const Page = struct {
        input: Input,
        imports: [page_parts]content.Import = undefined,
        value: content.Import,
        saved: ?Saved = null,

        fn of(input: *const Input) !Page {
            var page: Page = .{ .input = input.*, .value = input.saving.value };
            page.value.found = null;
            if (input.count() == 0) return page;
            var cursor = input.saving.source.captured.cursor();
            var ordinal: u32 = 0;
            while (ordinal < input.first + input.count()) : (ordinal += 1) {
                const part = try cursor.next() orelse return error.ContentChanged;
                if (ordinal < input.first) continue;
                page.imports[ordinal - input.first] = .{ .digest = part.range.digest, .length = part.range.length, .private = false };
            }
            return page;
        }

        pub fn keys(page: *const Page, id: u64, list: *content.PlanLookup.Args.Buffer) void {
            for (page.imports[0..page.input.count()], 0..) |value, slot| list.add(.{ .id = id, .slot = slot, .digest = value.digest, .length = value.length, .private = 0 });
            if (page.input.last()) list.add(.{ .id = id, .slot = page_parts, .digest = page.value.digest, .length = page.value.length, .private = 0 });
        }

        pub fn found(page: *Page, matched: anytype) error{CorruptStore}!void {
            var matching = matched;
            while (matching.next()) |row| {
                const value = if (row.slot == page_parts and page.input.last()) &page.value else if (row.slot < page.input.count()) &page.imports[row.slot] else return error.CorruptStore;
                if (value.found != null) return error.CorruptStore;
                value.found = .{ .content_id = row.content_id };
            }
        }

        pub fn save(page: *Page, a: anytype) !void {
            const io = a.store.io;
            const loan = page.input.saving.source.captured;
            if (page.input.saving.reference == .bytes) {
                var cursor = loan.cursor();
                const part = try cursor.next() orelse return error.ContentChanged;
                page.saved = .{ .content_id = try content.importRange(a, io, part.range, &page.value, .{}), .reference = page.input.saving.reference };
                return;
            }
            var cursor = loan.cursor();
            var ordinal: u32 = 0;
            while (ordinal < page.input.first + page.input.count()) : (ordinal += 1) {
                const part = try cursor.next() orelse return error.ContentChanged;
                if (ordinal < page.input.first) continue;
                const at = ordinal - page.input.first;
                const value = &page.imports[at];
                if (value.found != null) continue;
                for (page.imports[0..at]) |earlier| {
                    if (earlier.length == value.length and std.mem.eql(u8, &earlier.digest, &value.digest)) value.found = earlier.found;
                }
                if (value.found == null) _ = try content.importRange(a, io, part.range, value, .{});
            }
            if (!page.input.last()) return;
            if (page.value.found) |row| {
                page.saved = .{ .content_id = row.content_id.get(), .reference = page.input.saving.reference };
                return;
            }
            const id = try content.insertRow(a, &page.value);
            const sink = try a.contentSink(id, page.value.length);
            defer sink.close();
            var manifest = page.input.saving.*;
            manifest.content_id = id;
            try manifest.writeManifestTo(sink);
            var each = loan.cursor();
            var part_ordinal: u32 = 0;
            while (try each.next()) |part| : (part_ordinal += 1) {
                a.write(insert_part_by_digest, .{ .content_id = id, .ordinal = part_ordinal, .digest = part.range.digest, .length = part.range.length });
            }
            page.saved = .{ .content_id = id, .reference = page.input.saving.reference };
        }
    };

    pub fn lookupCounts(input: *const Input) [1]usize {
        return .{input.count() + @intFromBool(input.last())};
    }

    pub fn lookupKeys(input: *const Input, keys: *transition.Plan(@This()).LookupKeys) void {
        const page = Page.of(input) catch return;
        page.keys(input.id, &keys[0]);
    }

    pub fn decide(_: *const Read.Row, input: Input, _: anytype, matches: transition.Plan(@This()).Matches) transition.Plan(@This()).Decision {
        var page = Page.of(&input) catch |err| return .{ .failed = if (err == error.ContentChanged) error.ContentChanged else error.CorruptStore };
        page.found(matches[0]) catch |err| return .{ .failed = err };
        return .{ .proceed = .{ .input = input, .contents = page } };
    }

    pub fn rows(_: *const Values, _: Identities) transition.Plan(@This()).Writes {
        return .{};
    }

    pub fn result(values: Values) Result {
        return values.contents.saved;
    }

    pub fn effect(_: Input, _: Identities) Effect {}
};

const access = @import("../access.zig");
const part_rows = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT cp.ordinal,cp.part_content_id,p.byte_length,p.digest,p.private,p.form " ++
        "FROM content_part cp LEFT JOIN content p ON p.content_id=cp.part_content_id " ++
        "WHERE cp.content_id=?1 AND cp.ordinal>=?2 ORDER BY cp.ordinal LIMIT 16",
    .Args = struct { content_id: u64, ordinal: u32 },
    .Row = struct {
        ordinal: u64,
        part_content_id: rsql.Positive,
        byte_length: ?u64,
        digest: ?[32]u8,
        private: ?bool,
        form: ?u8,
    },
    .cardinality = .{ .at_most = 16 },
});

pub const Part = struct {
    ordinal: u32,
    kind: parts.Kind,
    content_id: u64,
    reference: content.ContentReference,
};

pub const Cursor = struct {
    value: content.Value,
    decoder: parts.Manifest.Decoder,
    check: content.DigestCheck,
    buffer: [content.verified_window_bytes]u8 = undefined,
    position: usize = 0,
    length: usize = 0,
    offset: u64 = 0,
    rows: part_rows.Result = undefined,
    row: usize = 0,
    row_count: usize = 0,
    ordinal: u32 = 0,
    certified: bool = false,
    finished: bool = false,
    pending: enum { none, raw, rows } = .none,
    identity: ?parts.Identity = null,
    trailer: [parts.Manifest.trailer_bytes]u8 = undefined,
    trailer_length: usize = 0,
    raw_length: usize = 0,
    weight: Weight = .{},

    pub fn init(self: *Cursor, value: content.Value) void {
        std.debug.assert(value.reference == .parts);
        self.value = value;
        self.reset();
        self.certified = false;
        self.weight = .{};
    }

    fn reset(self: *Cursor) void {
        self.decoder = .{ .remaining = self.value.reference.parts.length };
        self.check = .{ .hash = parts.Form.parts.hasher() };
        self.position = 0;
        self.length = 0;
        self.offset = 0;
        self.row = 0;
        self.row_count = 0;
        self.ordinal = 0;
        self.finished = false;
        self.pending = .none;
        self.identity = null;
        self.trailer_length = 0;
    }

    pub const Step = union(enum) { raw, rows, certified, part: Part, done };

    pub const Weight = struct {
        bytes: u64 = 0,
        text_bytes: u64 = 0,
        unknown_images: u64 = 0,
        rule: ?@import("../../model_catalog.zig").ImageCostRule = null,
        astra_tokens: u64 = 0,
        astra_unknown: u64 = 0,
        astra_impossible: u64 = 0,
        gpt41_unknown: u64 = 0,
        gpt41_tokens: u64 = 0,

        pub fn take(self: *Weight, part: Part) void {
            self.bytes +|= part.reference.length;
            switch (part.kind) {
                .text => self.text_bytes +|= part.reference.length,
                .image => |image| {
                    self.unknown_images +|= 1;
                    if (self.rule) |rule| switch (rule) {
                        .astra_auto => switch (@import("../../input_media.zig").astraAuto(image.media.width, image.media.height)) {
                            .tokens => |tokens| self.astra_tokens +|= tokens,
                            .impossible => self.astra_impossible +|= 1,
                            .unknown => self.astra_unknown +|= 1,
                        },
                        .gpt41_auto => switch (@import("../../input_media.zig").gpt41Auto(image.media.width, image.media.height)) {
                            .tokens => |tokens| self.gpt41_tokens +|= tokens,
                            .impossible, .unknown => self.gpt41_unknown +|= 1,
                        },
                    };
                },
            }
        }
    };

    fn fill(self: *Cursor, a: anytype) !bool {
        if (self.position < self.length) return true;
        const reference = self.value.reference.parts;
        if (self.offset == reference.length) return error.CorruptStore;
        self.raw_length = @intCast(@min(self.buffer.len, reference.length - self.offset));
        try a.readRaw(self.value.content_id, self.offset, self.buffer[0..self.raw_length]);
        self.pending = .raw;
        return false;
    }

    fn indexRow(self: *Cursor, a: anytype) ?part_rows.Row {
        if (self.row == self.row_count) {
            a.read(part_rows, .{ .content_id = self.value.content_id, .ordinal = self.ordinal }, &self.rows);
            self.pending = .rows;
            return null;
        }
        const result = self.rows.items[self.row];
        self.row += 1;
        return result;
    }

    pub fn step(self: *Cursor, a: anytype) anyerror!Cursor.Step {
        switch (self.pending) {
            .none => {},
            .raw => {
                const bytes = self.buffer[0..self.raw_length];
                if (!self.check.absorb(self.value.reference.parts, self.offset, bytes)) return error.CorruptStore;
                self.offset += self.raw_length;
                self.position = 0;
                self.length = self.raw_length;
            },
            .rows => {
                self.row = 0;
                self.row_count = self.rows.len;
                if (self.identity != null and self.row_count == 0) return error.CorruptStore;
                if (self.identity == null and self.row_count == 0) {
                    self.pending = .none;
                    self.finished = true;
                    return self.finishPass();
                }
            },
        }
        self.pending = .none;
        if (self.finished) return .done;
        while (true) {
            if (self.identity) |identity| {
                const row = self.indexRow(a) orelse return .rows;
                if (row.ordinal != self.ordinal or (row.private orelse return error.CorruptStore) or
                    (try parts.Form.decode(row.form orelse return error.CorruptStore)) != .bytes or
                    (row.byte_length orelse return error.CorruptStore) != identity.length or
                    !std.mem.eql(u8, &(row.digest orelse return error.CorruptStore), &identity.digest)) return error.CorruptStore;
                const part: Part = .{ .ordinal = self.ordinal, .kind = identity.kind, .content_id = row.part_content_id.get(), .reference = .{ .length = identity.length, .digest = identity.digest } };
                self.ordinal += 1;
                self.identity = null;
                if (self.certified) return .{ .part = part };
                self.weight.take(part);
                continue;
            }
            if (self.decoder.remaining > parts.Manifest.trailer_bytes) {
                if (!try self.fill(a)) return .raw;
                self.identity = try self.decoder.next(self.buffer[0..self.length], &self.position);
                continue;
            }
            while (self.trailer_length < self.trailer.len) {
                if (!try self.fill(a)) return .raw;
                self.trailer[self.trailer_length] = self.buffer[self.position];
                self.trailer_length += 1;
                self.position += 1;
            }
            if (try self.decoder.finish(&self.trailer) != self.ordinal or self.check.verdict != .verified or
                self.offset != self.value.reference.parts.length or self.position != self.length) return error.CorruptStore;
            if (self.row < self.row_count) return error.CorruptStore;
            _ = self.indexRow(a);
            return .rows;
        }
    }

    fn finishPass(self: *Cursor) Cursor.Step {
        if (self.certified) return .done;
        self.reset();
        self.certified = true;
        return .certified;
    }

    pub fn next(self: *Cursor, a: anytype) !?Part {
        while (true) switch (try self.step(a)) {
            .raw, .certified => {},
            .rows => try access.runAs(a, error.CorruptStore),
            .part => |part| return part,
            .done => return null,
        };
    }
};

pub fn publicValue(row: *const content.content_metadata.Row, owner: ?content_value.Owner) error{CorruptStore}!content_value.Value {
    if (row.private) return error.CorruptStore;
    const identity: content_value.Reference = .{ .length = row.byte_length, .digest = row.digest };
    return switch (try parts.Form.decode(row.form)) {
        .bytes => .{ .text = identity },
        .parts => .{ .parts = .{ .identity = identity, .owner = owner orelse return error.CorruptStore } },
    };
}

pub fn publicAvailable(field: content.Field, owner: ?content_value.Owner) error{CorruptStore}!content_value.Available {
    return switch (field) {
        .present => |found| .{ .value = try publicValue(&found.metadata, owner) },
        .unavailable => .unavailable,
    };
}

test "INS-12 publicValue projects every form and owner without Store access" {
    const digest: [32]u8 = @splat(7);
    for ([_]bool{ false, true }) |private| for ([_]u8{ 0, 1, 2 }) |form| for ([_]?content_value.Owner{ null, .{ .message = 3 }, .{ .action = 4 } }) |owner| {
        const row: content.content_metadata.Row = .{ .byte_length = 9, .digest = digest, .private = private, .form = form };
        const projected = publicValue(&row, owner);
        if (private or form > 1 or (form == 1 and owner == null)) {
            try std.testing.expectError(error.CorruptStore, projected);
            continue;
        }
        const value = try projected;
        try std.testing.expectEqualDeep(content_value.Reference{ .length = 9, .digest = digest }, value.identity());
        if (form == 0) try std.testing.expect(value == .text) else try std.testing.expectEqualDeep(owner.?, value.parts.owner);
    };
}
