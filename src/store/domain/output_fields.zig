const std = @import("std");
const output_format = @import("../../output_format.zig");
const OutputMetadataRecord = output_format.OutputMetadataRecord;
const OutputMetadataReader = output_format.OutputMetadataReader;
const content_domain = @import("content.zig");
const import_window_bytes = content_domain.import_window_bytes;
const ContentReference = content_domain.ContentReference;
const Faults = @import("../Store.zig").Faults;

pub const ArgumentsHead = struct {
    content: ?ContentReference = null,
    len: u16 = 0,
    bytes: [2048]u8 = undefined,

    pub fn start(head: *ArgumentsHead, content: ContentReference) void {
        head.* = .{ .content = content };
    }

    pub fn keep(head: *ArgumentsHead, start_at: u64, bytes: []const u8) void {
        if (start_at >= head.bytes.len) return;
        const at: usize = @intCast(start_at);
        const count = @min(bytes.len, head.bytes.len - at);
        @memcpy(head.bytes[at..][0..count], bytes[0..count]);
        head.len = @intCast(at + count);
    }

    pub fn of(head: *const ArgumentsHead, stored: content_domain.StoredContent) []const u8 {
        const content = head.content orelse return &.{};
        const same = content.length == stored.reference.length and std.mem.eql(u8, &content.digest, &stored.reference.digest);
        return if (same) head.bytes[0..head.len] else &.{};
    }
};

const Region = struct {
    records: OutputMetadataReader,
    source: std.Io.File,
    length: u64,
    faults: Faults,
    head: ?*ArgumentsHead,
    item: u64,
};

pub const Pending = struct {
    saved: ?*OutputFields = null,

    pub fn deinit(self: *Pending) void {
        if (self.saved) |saved| {
            saved.copy.close();
            std.heap.page_allocator.destroy(saved);
            self.saved = null;
        }
    }

    pub noinline fn save(self: *Pending, a: anytype, batch: anytype, region: Region) !bool {
        var local: OutputFields = .{
            .records = region.records,
            .item = region.item,
        };
        const fields = self.saved orelse &local;
        errdefer fields.copy.close();
        if (!try fields.advance(region, a, batch)) {
            self.deinit();
            return false;
        }
        if (self.saved == null) {
            const saved = try std.heap.page_allocator.create(OutputFields);
            saved.* = local;
            self.saved = saved;
        }
        return true;
    }
};

pub fn recordImport(record: *const OutputMetadataRecord) ?content_domain.Import {
    const length: u64, const private = switch (record.tag) {
        .part => switch (record.part_kind) {
            .summary_text, .reasoning_text => .{ record.decoded_length, false },
            .opaque_block, .output_text, .refusal => return null,
        },
        .extras => .{ record.decoded_length, true },
        .text => .{ record.decoded_length, false },
        .name, .call_id, .arguments, .target, .pattern => .{ record.decoded_length, false },
        .item, .action, .member, .usage => return null,
    };
    return .{ .digest = record.content_digest, .length = length, .private = private };
}

const OutputFields = struct {
    records: OutputMetadataReader,
    item: u64,
    part: u64 = 0,
    copy: content_domain.ContentCopy = .{},
    source: OutputSource = undefined,
    value: content_domain.Import = undefined,
    id: u64 = 0,
    bytes: u64 = 0,

    fn advance(fields: *OutputFields, s: Region, a: anytype, batch: anytype) !bool {
        while (true) {
            if (fields.id != 0) {
                const more = fields.copy.generate(a, fields.id, &fields.value, &fields.source) catch |err| switch (err) {
                    error.ContentChanged => return error.OutputSourceChanged,
                    else => return err,
                };
                if (more) return true;
                fields.id = 0;
            }
            const record = try fields.records.next() orelse break;
            if (record.tag == .item or record.tag == .usage) fields.item = fields.records.offset;
            if (record.tag == .part) fields.part = fields.records.offset;
            fields.value = recordImport(&record) orelse continue;
            const row = try batch.reserveContent(a, fields.value);
            const head = if (record.tag == .arguments) s.head else null;
            if (!row.fresh and head == null and record.tag != .extras) continue;
            if (head) |kept| kept.start(.{ .length = record.decoded_length, .digest = record.content_digest });
            fields.id = row.id;
            fields.source = .{
                .members = fields.records,
                .file = s.source,
                .length = s.length,
                .faults = s.faults,
                .record = record,
                .head = head,
            };
            fields.source.members = try fields.records.since(switch (record.tag) {
                .extras => if (record.scope == .part) fields.part else fields.item,
                .text => fields.item,
                else => fields.records.offset,
            });
            if (record.tag != .extras and record.tag != .text) try fields.source.begin(record);
            if (row.fresh and record.decoded_length != 0) {
                try fields.copy.begin(a, row.id, &fields.value);
                fields.bytes += record.decoded_length;
            }
        }
        if (a.batchesContent() and fields.bytes != 0 and batch.separateWrites(fields.bytes)) {
            fields.bytes = 0;
            return true;
        }
        return false;
    }
};

const OutputSource = struct {
    members: OutputMetadataReader,
    file: std.Io.File,
    length: u64,
    faults: Faults,
    record: OutputMetadataRecord,
    head: ?*ArgumentsHead,
    current: union(enum) {
        none,
        raw: struct { at: u64, end: u64 },
        decoded: output_format.EncodedStringWindow(import_window_bytes),
    } = .none,
    written: u64 = 0,
    first: bool = true,

    fn begin(source: *OutputSource, part: OutputMetadataRecord) !void {
        const end = try part.end();
        if (end > source.length) return error.CorruptOutputMetadata;
        source.current = if (source.record.tag == .extras)
            .{ .raw = .{ .at = part.start, .end = end } }
        else
            .{ .decoded = .{ .io = source.members.io, .file = source.file, .position = part.start, .end = end } };
    }

    pub fn read(source: *OutputSource, dest: []u8) !usize {
        const bag = source.record.tag == .extras;
        while (true) {
            var count: usize = 0;
            switch (source.current) {
                .none => {},
                .raw => |*span| {
                    count = @intCast(@min(dest.len, span.end - span.at));
                    if (count != 0) {
                        if (try source.file.readPositionalAll(source.members.io, dest[0..count], span.at) != count or source.faults.output_read) return error.OutputSourceReadFailed;
                        span.at += count;
                    }
                },
                .decoded => |*text| while (count < dest.len) : (count += 1) {
                    dest[count] = try text.next() orelse break;
                },
            }
            if (source.faults.output_import and (source.current == .decoded or count != 0)) return error.InjectedOutputImportFailure;
            if (count != 0) {
                if (source.head) |head| head.keep(source.written, dest[0..count]);
                source.written += count;
                return count;
            }
            source.current = .none;
            const member = try source.members.next() orelse return 0;
            if (bag) {
                if (!member.memberOf(&source.record)) continue;
                try source.begin(member);
                if (!source.first) {
                    dest[0] = ',';
                    return 1;
                }
                source.first = false;
            } else if (member.tag == .part and (member.part_kind == .output_text or member.part_kind == .refusal)) try source.begin(member);
        }
    }
};
