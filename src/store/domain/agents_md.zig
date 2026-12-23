const std = @import("std");
const content_string = @import("../../content_string.zig");
const change_ring = @import("../../change_ring.zig");
const rsql = @import("../rsql.zig");
const content = @import("content.zig");
const Capture = @import("creation.zig").Capture;
const content_parts = @import("content_parts.zig");
const content_value = @import("../../content_value.zig");
const store_core = @import("../Store.zig");
const workspace_path = @import("../../workspace_path.zig");
const Bounded = @import("../../bounded.zig").Bounded;

pub const Candidate = struct {
    pub const door_bytes = 256 * 1024;
    directory: []const u8,
    text: []const u8,

    pub fn digest(candidate: *const Candidate) [32]u8 {
        return directoryDigest(candidate.directory);
    }
};

/// MySQL: an index cannot hold a value of up to 4 KiB.
pub fn directoryDigest(directory: []const u8) [32]u8 {
    return content_string.digest(directory);
}

pub const workspace = rsql.Read(.{
    .sql = "SELECT s.workspace FROM session s WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { workspace: *Bounded(workspace_path.max_bytes) },
    .cardinality = .optional,
});

pub const captured = rsql.Read(.{
    .sql = "SELECT 1 AS captured FROM context_capture c WHERE c.session_ref=?1 AND c.directory_digest=?2 LIMIT 1",
    .Args = struct { session: []const u8, directory_digest: [32]u8 },
    .Row = struct { captured: bool },
    .cardinality = .optional,
});

pub const Reached = union(enum) {
    pending: struct {
        checks: Checks,
        read: *const fn (*Reached) std.mem.Allocator.Error![]const Candidate,
    },
    selected: []const Candidate,

    pub const Checks = struct {
        directories: []const [32]u8,
        shown: []captured.Result,

        pub fn batch(checks: Checks, start: usize, limit: usize) ?Checks {
            if (start == checks.directories.len) return null;
            const end = @min(start + limit, checks.directories.len);
            return .{ .directories = checks.directories[start..end], .shown = checks.shown[start..end] };
        }
    };

    fn lookup(reached: *Reached, r: anytype, session: []const u8, offset: *usize) bool {
        if (reached.* == .selected) return false;
        const checks = reached.pending.checks.batch(offset.*, @import("../pass_plan.zig").capacity(.write)) orelse return false;
        for (checks.directories, checks.shown) |digest, *shown| r.read(captured, .{ .session = session, .directory_digest = digest }, shown);
        offset.* += checks.directories.len;
        return true;
    }

    pub fn files(reached: *Reached) std.mem.Allocator.Error![]const Candidate {
        if (reached.* == .pending) {
            const selected = reached.pending.read(reached) catch |err| {
                reached.* = .{ .selected = &.{} };
                return err;
            };
            reached.* = .{ .selected = selected };
        }
        return reached.selected;
    }
};

const holds = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT coalesce(body.digest=?3 AND body.byte_length=?4,0) AS same,body.private FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++
        "WHERE c.session_ref=?1 AND c.directory_digest=?2 ORDER BY c.sequence DESC LIMIT 1",
    .Args = struct { session: []const u8, directory_digest: [32]u8, digest: [32]u8, length: u64 },
    .Row = struct { same: bool, private: ?bool },
    .cardinality = .optional,
});

fn captureText(row: anytype) error{CorruptStore}!content_value.Available {
    return content_parts.publicAvailable(try content.Field.of(row, "body"), null);
}

fn same(text: content_value.Available, length: u64, digest: *const [32]u8) bool {
    const value = switch (text) {
        .value => |value| value.identity(),
        .unavailable => return false,
    };
    return value.length == length and std.mem.eql(u8, &value.digest, digest);
}

const latest = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT c.directory," ++ content.Field.columns("body", "c.content_id") ++ " FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++
        "WHERE c.session_ref=?1 AND c.kind='agents_md' AND c.sequence=(SELECT max(x.sequence) FROM context_capture x WHERE x.session_ref=c.session_ref AND x.directory_digest=c.directory_digest) " ++
        "ORDER BY c.sequence",
    .Args = struct { session: []const u8 },
    .Row = struct { directory: Bounded(workspace_path.max_bytes), body_ref: rsql.Positive, body_length: ?u64, body_digest: ?[32]u8, body_private: ?bool, body_form: ?u8 },
    .cardinality = .each,
});

pub const Latest = struct {
    directory: []const u8,
    text: content_value.Available,

    pub fn holds(capture: *const Latest, text: []const u8) bool {
        return same(capture.text, text.len, &content_string.digest(text));
    }
};

pub const LatestList = struct {
    arena: std.mem.Allocator,
    decoded: latest.Row = undefined,
    items: std.ArrayList(Latest) = .empty,
    failed: ?error{ OutOfMemory, CorruptStore } = null,

    pub fn queue(list: *LatestList, a: anytype, session: []const u8) void {
        list.reset();
        a.readEach(latest, .{ .session = session }, std.math.maxInt(u64), list);
    }

    fn reset(list: *LatestList) void {
        list.items.clearRetainingCapacity();
        list.failed = null;
    }

    pub fn visit(list: *LatestList, row: *const latest.Row) bool {
        list.append(row) catch |err| {
            list.failed = err;
            return false;
        };
        return true;
    }

    fn append(list: *LatestList, row: *const latest.Row) error{ OutOfMemory, CorruptStore }!void {
        const text = try captureText(row);
        const directory = try list.arena.dupe(u8, row.directory.slice());
        try list.items.append(list.arena, .{ .directory = directory, .text = text });
    }

    pub fn result(list: *const LatestList) error{ OutOfMemory, CorruptStore }![]const Latest {
        if (list.failed) |err| return err;
        return list.items.items;
    }
};

pub const next_sequence_sql = "coalesce((SELECT max(c.sequence) FROM context_capture c WHERE c.session_ref=s.session_ref),0)+1";

const insert_capture = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO context_capture(session_ref,sequence,kind,directory,directory_digest,content_id,recorded_at) " ++
        "SELECT s.session_ref," ++ next_sequence_sql ++ ",'agents_md',?2,?3,?4,@now FROM session s WHERE s.session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, directory: []const u8, directory_digest: [32]u8, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Saving = struct {
    candidates: []const Candidate = &.{},
    session: ?rsql.SessionHead = null,
    next: u32 = 0,
    found: holds.Result = null,
    body: content.Import = undefined,

    pub fn of(session: *const rsql.SessionHead, candidates: []const Candidate) Saving {
        return .{ .candidates = candidates, .session = session.* };
    }

    pub fn begin(saving: *Saving, a: anytype, session: *const rsql.SessionHead, reached: ?*Reached, checked: *usize) bool {
        if (reached) |source| if (source.lookup(a, &session.ref, checked)) return false;
        saving.* = .of(session, if (reached) |source| source.files() catch &.{} else saving.candidates);
        return true;
    }

    pub fn lookupNext(saving: *Saving, a: anytype) bool {
        if (saving.next == saving.candidates.len) return false;
        const candidate = &saving.candidates[saving.next];
        saving.body = .ofBytes(candidate.text, false);
        content.lookup(a, &saving.body);
        if (saving.session) |*session| {
            a.read(holds, .{ .session = &session.ref, .directory_digest = candidate.digest(), .digest = saving.body.digest, .length = saving.body.length }, &saving.found);
        }
        return true;
    }

    fn repeats(saving: *const Saving, candidate: *const Candidate) bool {
        var previous = std.mem.reverseIterator(saving.candidates[0..saving.next]);
        while (previous.next()) |prior| {
            if (!std.mem.eql(u8, prior.directory, candidate.directory)) continue;
            return prior.text.len == saving.body.length and std.mem.eql(u8, &content_string.digest(prior.text), &saving.body.digest);
        }
        return false;
    }

    pub const Imported = union(enum) { more, done: ?Capture };

    pub fn importNext(saving: *Saving, a: anytype, faults: store_core.Faults) !Imported {
        if (faults.content_import) return error.InjectedContentImportFailure;
        const candidate = &saving.candidates[saving.next];
        const skip = if (saving.session != null) !try admits(saving.found) else saving.repeats(candidate);
        const capture = if (skip) null else try saving.copy(a, candidate) orelse return .more;
        saving.next += 1;
        return .{ .done = capture };
    }

    fn copy(saving: *Saving, a: anytype, candidate: *const Candidate) !?Capture {
        const id = try content.ContentCopy.saveSequential(a, &saving.body, candidate.text) orelse return null;
        return .{ .kind = .agents_md, .name_or_directory = candidate.directory, .content_id = id, .bytes = saving.body.length };
    }

    fn skipUnshown(saving: *Saving, used: usize) bool {
        if (saving.found != null) {
            saving.next += 1;
            return true;
        }
        if (used == 0 or saving.body.length <= Candidate.door_bytes -| used) return false;
        saving.next = @intCast(saving.candidates.len);
        return true;
    }

    pub fn saveBounded(saving: *Saving, a: anytype, faults: store_core.Faults, unshown_bytes: ?*usize) !bool {
        if (unshown_bytes) |bytes| if (saving.skipUnshown(bytes.*)) return true;
        const capture = switch (try saving.importNext(a, faults)) {
            .more => return false,
            .done => |result| result orelse return true,
        };
        if (unshown_bytes) |bytes| bytes.* += @intCast(capture.bytes);
        try insert(a, saving.session.?, capture.name_or_directory, capture.content_id, capture.bytes);
        return true;
    }
};

pub fn insert(a: anytype, session: rsql.SessionHead, directory: []const u8, content_id: u64, bytes: u64) !void {
    a.write(insert_capture, .{ .session = session, .directory = directory, .directory_digest = directoryDigest(directory), .content_id = content_id });
    (try a.positions(session)).event(.{ .agents_md_added = bytes });
}

fn admits(found: holds.Result) error{CorruptStore}!bool {
    const capture = found orelse return true;
    if (capture.private == true) return error.CorruptStore;
    return !capture.same;
}

fn projectedSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.source_capture_sequence) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),0)";
}

fn pendingFilter(comptime session: []const u8) []const u8 {
    return "WHERE c.session_ref=" ++ session ++ " AND c.kind='agents_md' AND c.sequence>" ++ projectedSql(session);
}

pub fn pendingCountSql(comptime session: []const u8) []const u8 {
    return "(SELECT count(*) FROM context_capture c " ++ pendingFilter(session) ++ ")";
}

pub fn pendingBytesSql(comptime session: []const u8) []const u8 {
    return "(SELECT coalesce(sum(body.byte_length),0) FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++ pendingFilter(session) ++ ")";
}

pub fn project(comptime projection_base: []const u8) type {
    return rsql.Write(.{
        .loop_debt = true,
        .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_capture_sequence,content_id,recorded_at) " ++
            projection_base ++ "coalesce((SELECT e.source_capture_sequence FROM conversation_entry e WHERE e.session_ref=batch.session ORDER BY e.session_ref DESC,e.source_capture_sequence DESC LIMIT 1),0) AS projected FROM @rows(?1) batch) " ++
            "SELECT b.session,b.last_ordinal+row_number() OVER (PARTITION BY b.session ORDER BY c.sequence),b.position_base+row_number() OVER (PARTITION BY b.session ORDER BY c.sequence)-1,5,b.turn_id,c.sequence,c.content_id,@now " ++
            "FROM bases b CROSS JOIN context_capture c ON c.session_ref=b.session AND c.kind='agents_md' AND c.sequence>b.projected ORDER BY c.sequence",
        .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, position_base: u64 }),
        .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
    });
}

pub const entry_consistent_sql = "(e.entry_kind=5 AND t.session_ref=e.session_ref AND EXISTS(SELECT 1 FROM context_capture capture " ++
    "WHERE capture.session_ref=e.session_ref AND capture.sequence=e.source_capture_sequence AND capture.kind='agents_md' AND capture.content_id=e.content_id)) OR ";
