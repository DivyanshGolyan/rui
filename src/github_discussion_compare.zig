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
    coverage: enum { unavailable, partial, complete },
    records: []const Record = &.{},

    pub fn fromDecision(pull: discussion.PullId, visibility: u64, decision: ?discussion.Decision, slot: *Record) Sample {
        const scope: Scope = .{ .decision = pull };
        const row = decision orelse return .{ .scope = scope, .visibility = visibility, .coverage = .unavailable };
        slot.* = .{ .decision = .{ .pull = pull, .decision = row.decision } };
        return .{ .scope = scope, .visibility = visibility, .coverage = .complete, .records = @as(*[1]Record, slot) };
    }
};

// A caller feeds only pages from the same poll, together with their actual request cursor.
// Keep valid positive observations when the tail cannot certify absence.
pub const Read = struct {
    sample: Sample,
    buffer: []Record,
    total: ?usize = null,
    next_cursor: ?[32]u8 = null,
    stopped: bool = false,

    pub fn init(scope: Scope, visibility: u64, buffer: []Record) Read {
        return .{ .sample = .{ .scope = scope, .visibility = visibility, .coverage = .unavailable }, .buffer = buffer };
    }

    pub fn append(self: *Read, comptime tag: std.meta.Tag(Record), page: discussion.Page(@FieldType(Record, @tagName(tag))), offset: usize, cursor: ?[]const u8, rows: []const @FieldType(Record, @tagName(tag)), ids: *discussion.IdBytes) void {
        if (self.stopped or self.sample.coverage == .complete) {
            self.sample.coverage = .partial;
            self.stopped = true;
            return;
        }
        const parent = page.parent orelse {
            self.stopped = true;
            return;
        };
        const expected_scope = @unionInit(Scope, @tagName(tag), parent);
        if (!discussion.equal(self.next_cursor, cursorDigest(cursor)) or !discussion.equal(expected_scope, self.sample.scope) or offset != self.sample.records.len or rows.len != page.len) {
            self.stopped = true;
            return;
        }
        self.sample.coverage = .partial;
        if (self.total != null and self.total.? != page.total) self.stopped = true;
        self.total = page.total;
        var count = offset;
        for (rows) |row| {
            const record = @unionInit(Record, @tagName(tag), row);
            if (!discussion.equal(record.scope(), expected_scope) or find(self.buffer[0..count], record) != null or count == self.buffer.len) {
                self.stopped = true;
                continue;
            }
            const start = ids.used;
            self.buffer[count] = ids.copy(record) catch {
                ids.used = start;
                self.stopped = true;
                break;
            };
            count += 1;
        }
        self.sample.records = self.buffer[0..count];
        switch (page.end) {
            .last => {
                if (!self.stopped and count == page.total) self.sample.coverage = .complete;
                self.stopped = true;
            },
            .more => {
                const next = cursorDigest(page.next_cursor);
                if (next == null or discussion.equal(next, self.next_cursor) or count <= offset or count >= page.total) self.stopped = true;
                self.next_cursor = next;
            },
            .partial, .unavailable => self.stopped = true,
        }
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

    // Commit a scope only when every event fits the caller's pending output.
    pub fn observe(self: *State, sample: Sample, output: []Event, pending_ids: *discussion.IdBytes) ![]const Event {
        const index = for (self.collections[0..self.len], 0..) |collection, i| {
            if (discussion.equal(sample.scope, collection.scope)) break i;
        } else self.len;
        const old = if (index < self.len) self.collections[index] else null;
        const same_visibility = old != null and old.?.visibility == sample.visibility;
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
        if ((old == null and self.len == self.collections.len) or count > self.record_limit - occupied) {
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
        if (measured.used > self.byte_limit - occupied_bytes) {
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
        // Both owners are still live. Every ID in the projection is copied
        // before the old baseline can be retired and the queue made visible.
        for (batch) |*event| event.* = pending_ids.copy(event.*) catch unreachable;
        if (old == null) self.len += 1;
        self.collections[index] = .{ .scope = scope, .visibility = sample.visibility, .baseline = next_baseline, .records = next, .ids = bytes };
        self.record_count = occupied + count;
        self.byte_count = occupied_bytes + bytes.len;
        if (old) |value| {
            // A complete replacement drops obsolete child baselines even when
            // the previous coverage cannot authorize a removal event.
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

    fn retireChildren(self: *State, record: Record) void {
        switch (record) {
            .conversation => |row| self.forget(.{ .reaction = .{ .conversation = row.id } }),
            .review => |row| self.forget(.{ .reaction = .{ .review = row.id } }),
            .inline_comment => |row| self.forget(.{ .reaction = .{ .inline_comment = row.id } }),
            .thread => |row| self.forget(.{ .inline_comment = row.id }),
            else => {},
        }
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
        .review_request, .conversation, .inline_comment, .reaction => true,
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
