const std = @import("std");
const discussion = @import("github_discussion.zig");

pub const Scope = union(enum) {
    review_request: discussion.PullId,
    review: discussion.PullId,
    thread: discussion.PullId,
    conversation: discussion.PullId,
    inline_comment: discussion.ThreadId,
    reaction: discussion.ReactionTarget,
    decision: discussion.PullId,
};

pub const Record = union(enum) {
    review_request: discussion.ReviewRequest,
    review: discussion.Review,
    thread: discussion.Thread,
    conversation: discussion.ConversationComment,
    inline_comment: discussion.InlineComment,
    reaction: discussion.Reaction,
    decision: discussion.Decision,

    fn scope(self: Record) Scope {
        return switch (self) {
            inline .review_request, .review, .thread, .conversation, .decision => |row, tag| @unionInit(Scope, @tagName(tag), row.pull),
            .inline_comment => |row| .{ .inline_comment = row.thread },
            .reaction => |row| .{ .reaction = row.target },
        };
    }

    fn childScope(self: Record) ?Scope {
        return switch (self) {
            .conversation => |row| .{ .reaction = .{ .conversation = row.id } },
            .review => |row| .{ .reaction = .{ .review = row.id } },
            .inline_comment => |row| .{ .reaction = .{ .inline_comment = row.id } },
            .thread => |row| .{ .inline_comment = row.id },
            else => null,
        };
    }

    fn matches(self: Record, other: Record) bool {
        return switch (self) {
            .decision => other == .decision,
            inline else => |row, tag| switch (other) {
                .decision => false,
                inline else => |other_row, other_tag| if (tag == other_tag) discussion.equal(row.id, other_row.id) else false,
            },
        };
    }
};

pub const Change = enum {
    added,
    removed,
    edited,
    review_submitted,
    review_state,
    review_dismissed,
    review_decision,
    thread_resolved,
    thread_reopened,
    thread_outdated,
    thread_current,
};

pub const Event = struct {
    change: Change,
    subject: union(enum) {
        review_request: struct { id: @FieldType(discussion.ReviewRequest, "id"), reviewer: ?discussion.Actor },
        review: struct { id: discussion.ReviewId, state: discussion.ReviewState },
        thread: struct { id: discussion.ThreadId, resolved: bool, outdated: bool },
        conversation: discussion.ConversationId,
        inline_comment: struct { id: discussion.InlineId, thread: discussion.ThreadId, review: ?discussion.ReviewId, reply_to: ?discussion.InlineId },
        reaction: discussion.Reaction,
        decision: ?discussion.ReviewDecision,
    },

    pub fn project(change: Change, record: Record) Event {
        return .{ .change = change, .subject = switch (record) {
            .review_request => |row| .{ .review_request = .{ .id = row.id, .reviewer = row.reviewer } },
            .review => |row| .{ .review = .{ .id = row.id, .state = row.state } },
            .thread => |row| .{ .thread = .{ .id = row.id, .resolved = row.resolved, .outdated = row.outdated } },
            .conversation => |row| .{ .conversation = row.id },
            .inline_comment => |row| .{ .inline_comment = .{ .id = row.id, .thread = row.thread, .review = row.review, .reply_to = row.reply_to } },
            .reaction => |row| .{ .reaction = row },
            .decision => |row| .{ .decision = row.decision },
        } };
    }
};

pub const Sample = struct {
    scope: Scope,
    visibility: u64,
    coverage: enum { unavailable, deferred, partial, complete },
    records: []const Record = &.{},

    pub fn fromDecision(pull: discussion.PullId, visibility: u64, decision: ?discussion.Decision, slot: *Record) Sample {
        const scope: Scope = .{ .decision = pull };
        const row = decision orelse return .{ .scope = scope, .visibility = visibility, .coverage = .unavailable };
        slot.* = .{ .decision = .{ .pull = pull, .decision = row.decision } };
        return .{ .scope = scope, .visibility = visibility, .coverage = .complete, .records = @as(*[1]Record, slot) };
    }
};

pub const Read = struct {
    total: ?usize = null,
    next_cursor: ?[32]u8 = null,
    stopped: bool = false,

    pub fn canContinue(self: Read) bool {
        return !self.stopped;
    }

    pub fn append(self: *Read, comptime tag: std.meta.Tag(Record), page: discussion.Page(@FieldType(Record, @tagName(tag))), previous: Sample, buffer: []Record, offset: usize, cursor: ?[]const u8, rows: []const @FieldType(Record, @tagName(tag)), ids: *discussion.IdBytes) Sample {
        var sample = previous;
        if (self.stopped or sample.coverage == .complete) {
            sample.coverage = .partial;
            self.stopped = true;
            return sample;
        }
        const parent = page.parent orelse {
            self.stopped = true;
            return sample;
        };
        const expected_scope = @unionInit(Scope, @tagName(tag), parent);
        if (!discussion.equal(self.next_cursor, cursorDigest(cursor)) or !discussion.equal(expected_scope, sample.scope) or offset != sample.records.len or rows.len != page.len) {
            self.stopped = true;
            return sample;
        }
        sample.coverage = .partial;
        if (self.total != null and self.total.? != page.total) self.stopped = true;
        self.total = page.total;
        var count = offset;
        for (rows) |row| {
            const record = @unionInit(Record, @tagName(tag), row);
            if (!discussion.equal(record.scope(), expected_scope) or find(buffer[0..count], record) != null or count == buffer.len) {
                self.stopped = true;
                continue;
            }
            const start = ids.mark();
            buffer[count] = ids.copy(record) catch {
                ids.rewind(start);
                self.stopped = true;
                break;
            };
            count += 1;
        }
        sample.records = buffer[0..count];
        switch (page.end) {
            .last => {
                if (!self.stopped and count == page.total) sample.coverage = .complete;
                self.stopped = true;
            },
            .more => {
                const next = cursorDigest(page.next_cursor);
                if (next == null or discussion.equal(next, self.next_cursor) or count <= offset or count >= page.total) self.stopped = true;
                self.next_cursor = next;
            },
            .partial, .unavailable => self.stopped = true,
        }
        return sample;
    }
};

fn cursorDigest(cursor: ?[]const u8) ?[32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cursor orelse return null, &digest, .{});
    return digest;
}

pub const State = struct {
    const Baseline = enum {
        provisional,
        gapped,
        complete,

        fn withoutCoverage(self: Baseline) Baseline {
            return if (self == .complete) .gapped else self;
        }
    };

    const Collection = struct {
        scope: Scope,
        visibility: u64,
        baseline: Baseline,
        records: []Record,
        ids: []u8,
    };

    allocator: std.mem.Allocator,
    collections: []Collection,
    len: usize = 0,
    record_limit: usize,
    record_count: usize = 0,
    byte_limit: usize,
    byte_count: usize = 0,
    resource_id: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, scope_limit: usize, record_limit: usize, byte_limit: usize) !State {
        return .{ .allocator = allocator, .collections = try allocator.alloc(Collection, scope_limit), .record_limit = record_limit, .byte_limit = byte_limit };
    }

    pub fn writeCheckpoint(self: *const State, encoder: anytype) !void {
        try encoder.write(self.resource_id);
        try encoder.count(self.len);
        for (self.collections[0..self.len]) |collection| {
            try encoder.count(collection.ids.len);
            try encoder.write(collection.scope);
            try encoder.write(collection.visibility);
            try encoder.write(collection.baseline);
            try encoder.count(collection.records.len);
            for (collection.records) |row| try encoder.write(row);
        }
    }

    pub fn readCheckpoint(self: *State, d: anytype) !void {
        if (try d.read(bool)) {
            const n = try d.count(discussion.max_node_id_bytes);
            const id = try self.allocator.alloc(u8, n);
            self.resource_id = id;
            try d.readBytes(id);
            _ = discussion.PullId.parse(id) catch return error.InvalidBaseline;
        }
        const n = try d.count(self.collections.len);
        for (self.collections[0..n]) |*collection| {
            const size = try d.count(self.byte_limit - self.byte_count);
            const ids = try self.allocator.alloc(u8, size);
            errdefer self.allocator.free(ids);
            d.useIdBuffer(ids);
            collection.scope = try d.read(Scope);
            collection.visibility = try d.read(u64);
            collection.baseline = try d.read(@TypeOf(collection.baseline));
            const rows = try d.count(self.record_limit - self.record_count);
            collection.records = try self.allocator.alloc(Record, rows);
            errdefer self.allocator.free(collection.records);
            for (collection.records) |*row| row.* = try d.read(Record);
            try d.finishIdBuffer();
            collection.ids = ids;
            self.len += 1;
            self.byte_count += size;
            self.record_count += rows;
        }
    }

    pub fn deinit(self: *State) void {
        for (self.collections[0..self.len]) |collection| self.release(collection);
        self.allocator.free(self.collections);
        if (self.resource_id) |id| self.allocator.free(id);
        self.* = undefined;
    }

    pub fn bind(self: *State, resource: discussion.PullId) !void {
        if (self.resource_id) |id| {
            if (std.mem.eql(u8, id, resource.bytes())) return;
        }
        const owned = try self.allocator.dupe(u8, resource.bytes());
        if (self.resource_id) |id| self.allocator.free(id);
        for (self.collections[0..self.len]) |collection| self.release(collection);
        self.resource_id = owned;
        self.len = 0;
        self.record_count = 0;
        self.byte_count = 0;
    }

    pub fn observe(self: *State, sample: Sample, output: []Event, pending_ids: *discussion.IdBytes) ![]const Event {
        const index = for (self.collections[0..self.len], 0..) |collection, i| {
            if (discussion.equal(sample.scope, collection.scope)) break i;
        } else self.len;
        const old = if (index < self.len) self.collections[index] else null;
        const same_visibility = old != null and old.?.visibility == sample.visibility;
        if (!self.parentAdmitted(sample)) {
            if (old) |value| self.collections[index].baseline = value.baseline.withoutCoverage();
            return output[0..0];
        }
        if (sample.coverage == .deferred) {
            if (!same_visibility and old != null) self.collections[index].baseline = old.?.baseline.withoutCoverage();
            return output[0..0];
        }
        if (sample.coverage == .unavailable or
            (sample.coverage == .partial and if (old == null) sample.records.len == 0 else !same_visibility))
        {
            if (old) |value| self.collections[index].baseline = value.baseline.withoutCoverage();
            return output[0..0];
        }
        const prior: []const Record = if (same_visibility) old.?.records else &.{};
        const baseline: Baseline = if (same_visibility) old.?.baseline else .provisional;
        const next_baseline = if (sample.coverage == .complete) .complete else baseline.withoutCoverage();
        if (same_visibility and prior.len == sample.records.len and recordsEqual(prior, sample.records)) {
            self.collections[index].baseline = next_baseline;
            return output[0..0];
        }
        if (sample.scope == .decision and sample.records.len != 1) return error.InvalidSample;
        for (sample.records, 0..) |record, i| {
            if (!discussion.equal(sample.scope, record.scope()) or find(sample.records[0..i], record) != null) return error.InvalidSample;
        }
        const confirm_removal = sample.coverage == .complete and baseline == .complete;
        const retain_missing = sample.coverage == .partial;
        var count = sample.records.len;
        if (retain_missing) for (prior) |record| {
            if (find(sample.records, record) == null) count += 1;
        };
        const occupied = self.record_count - if (old) |value| value.records.len else 0;
        const reclaimed: Space = if (old != null and !retain_missing) self.retiring(old.?.records, sample.records) else .{};
        if ((old == null and self.len == self.collections.len) or count > self.record_limit - (occupied - reclaimed.records)) {
            if (old) |value| self.collections[index].baseline = value.baseline.withoutCoverage();
            return error.DiscussionCapacity;
        }
        var measured: discussion.IdBytes = .{ .buffer = null };
        _ = measured.copy(sample.scope) catch unreachable;
        for (sample.records) |record| _ = measured.copy(record) catch unreachable;
        if (retain_missing) for (prior) |record| {
            if (find(sample.records, record) == null) _ = measured.copy(record) catch unreachable;
        };
        const occupied_bytes = self.byte_count - if (old) |value| value.ids.len else 0;
        if (measured.used > self.byte_limit - (occupied_bytes - reclaimed.bytes)) {
            if (old) |value| self.collections[index].baseline = value.baseline.withoutCoverage();
            return error.DiscussionCapacity;
        }
        var events: usize = 0;
        if (same_visibility) {
            for (sample.records) |record| {
                if (find(prior, record)) |previous| {
                    for (changes(previous, record)) |maybe_change| {
                        if (maybe_change) |change| try emit(output, &events, change, record);
                    }
                } else if (baseline != .provisional and record != .decision and !(record == .review and record.review.state == .pending)) {
                    try emit(output, &events, if (record == .review) .review_submitted else .added, record);
                }
            }
            if (confirm_removal) for (prior) |record| {
                if (removable(record) and find(sample.records, record) == null) try emit(output, &events, .removed, record);
            };
        }
        const batch = output[0..events];
        var projected: discussion.IdBytes = .{ .buffer = null };
        for (batch) |event| _ = projected.copy(event) catch unreachable;
        if (!pending_ids.fits(projected.used)) return error.IdBytesFull;

        const next = try self.allocator.alloc(Record, count);
        errdefer self.allocator.free(next);
        const bytes = try self.allocator.alloc(u8, measured.used);
        var ids: discussion.IdBytes = .{ .buffer = bytes };
        const scope = ids.copy(sample.scope) catch unreachable;
        for (sample.records, next[0..sample.records.len]) |record, *owned| owned.* = ids.copy(record) catch unreachable;
        var end = sample.records.len;
        if (retain_missing) for (prior) |record| {
            if (find(sample.records, record) == null) {
                next[end] = ids.copy(record) catch unreachable;
                end += 1;
            }
        };
        for (batch) |*event| event.* = pending_ids.copy(event.*) catch unreachable;
        if (old == null) self.len += 1;
        self.collections[index] = .{ .scope = scope, .visibility = sample.visibility, .baseline = next_baseline, .records = next, .ids = bytes };
        self.record_count = occupied + count;
        self.byte_count = occupied_bytes + bytes.len;
        if (old) |value| {
            if (sample.coverage == .complete) for (value.records) |record| {
                if (find(next, record) == null) self.retireChildren(record);
            };
            self.release(value);
        }
        return batch;
    }

    fn release(self: *State, collection: Collection) void {
        self.allocator.free(collection.ids);
        self.allocator.free(collection.records);
    }

    pub fn omit(self: *State, submitted: []const Sample) void {
        for (self.collections[0..self.len]) |*collection| {
            for (submitted) |sample| {
                if (discussion.equal(sample.scope, collection.scope)) break;
            } else collection.baseline = collection.baseline.withoutCoverage();
        }
    }

    pub fn disarm(self: *State, scope: Scope) void {
        for (self.collections[0..self.len]) |*collection| {
            if (discussion.equal(scope, collection.scope)) collection.baseline = collection.baseline.withoutCoverage();
        }
    }

    fn parentAdmitted(self: *const State, sample: Sample) bool {
        const parent_tag: std.meta.Tag(Scope) = switch (sample.scope) {
            .inline_comment => .thread,
            .reaction => |target| switch (target) {
                .pull => return true,
                .review => .review,
                .conversation => .conversation,
                .inline_comment => .inline_comment,
            },
            else => return true,
        };
        for (self.collections[0..self.len]) |collection| {
            if (std.meta.activeTag(collection.scope) != parent_tag or collection.visibility != sample.visibility) continue;
            for (collection.records) |row| {
                if (discussion.equal(row.childScope(), @as(?Scope, sample.scope))) return true;
            }
        }
        return false;
    }

    const Space = struct { records: usize = 0, bytes: usize = 0 };

    fn retiring(self: *const State, previous: []const Record, next: []const Record) Space {
        var space: Space = .{};
        for (self.collections[0..self.len]) |collection| {
            for (previous) |row| {
                if (self.descendsFrom(collection.scope, row) and find(next, row) == null) {
                    space.records += collection.records.len;
                    space.bytes += collection.ids.len;
                    break;
                }
            }
        }
        return space;
    }

    fn descendsFrom(self: *const State, scope: Scope, parent: Record) bool {
        const child = parent.childScope() orelse return false;
        if (discussion.equal(scope, child)) return true;
        if (child != .inline_comment or scope != .reaction or scope.reaction != .inline_comment) return false;
        for (self.collections[0..self.len]) |collection| {
            if (!discussion.equal(collection.scope, child)) continue;
            for (collection.records) |row| {
                if (discussion.equal(row.childScope(), @as(?Scope, scope))) return true;
            }
            break;
        }
        return false;
    }

    fn retireChildren(self: *State, record: Record) void {
        if (record.childScope()) |scope| self.forget(scope);
    }

    fn forget(self: *State, scope: Scope) void {
        for (self.collections[0..self.len], 0..) |collection, i| {
            if (!discussion.equal(scope, collection.scope)) continue;
            self.record_count -= collection.records.len;
            self.byte_count -= collection.ids.len;
            self.len -= 1;
            self.collections[i] = self.collections[self.len];
            if (scope == .inline_comment) for (collection.records) |row| self.retireChildren(row);
            self.release(collection);
            return;
        }
    }
};

fn recordsEqual(left: []const Record, right: []const Record) bool {
    for (left, right) |a, b| if (!discussion.equal(a, b)) return false;
    return true;
}

fn find(records: []const Record, needle: Record) ?Record {
    for (records) |record| if (record.matches(needle)) return record;
    return null;
}

fn emit(output: []Event, len: *usize, change: Change, record: Record) error{PendingOutputFull}!void {
    if (len.* == output.len) return error.PendingOutputFull;
    output[len.*] = Event.project(change, record);
    len.* += 1;
}

fn removable(record: Record) bool {
    return switch (record) {
        .review_request, .conversation, .inline_comment => true,
        else => false,
    };
}

fn changes(old: Record, new: Record) [2]?Change {
    return switch (new) {
        .review => |row| .{
            if (row.state == old.review.state) null else if (row.state == .dismissed) .review_dismissed else if (old.review.state == .pending and row.state != .pending) .review_submitted else .review_state,
            if (!discussion.equal(row.edited_at, old.review.edited_at)) .edited else null,
        },
        .thread => |row| .{
            if (row.resolved == old.thread.resolved) null else if (row.resolved) .thread_resolved else .thread_reopened,
            if (row.outdated == old.thread.outdated) null else if (row.outdated) .thread_outdated else .thread_current,
        },
        .conversation => |row| .{ edit(old.conversation.edited_at, row.edited_at), null },
        .inline_comment => |row| .{ edit(old.inline_comment.edited_at, row.edited_at), null },
        .decision => |row| .{ if (row.decision != old.decision.decision) .review_decision else null, null },
        .review_request, .reaction => .{ null, null },
    };
}

fn edit(before: ?discussion.Timestamp, after: ?discussion.Timestamp) ?Change {
    return if (discussion.equal(before, after)) null else .edited;
}
