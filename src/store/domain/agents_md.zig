//! The AGENTS.md files a Session captured, and when the model sees them.
//!
//! A door (a Message, or a settling Bash call) brings candidates the Host read outside the writer. Inside the writer one rule decides
//! whether a candidate is new to the Session; a new one appends a capture row. The next assistant-response admission
//! projects every capture not yet in the Conversation, in capture order. Pending is derived from the highest projected
//! sequence, as pending System Instructions are from the highest projected revision.
const std = @import("std");
const content_string = @import("../../content_string.zig");
const change_ring = @import("../../change_ring.zig");
const rsql = @import("../rsql.zig");
const content = @import("content.zig");
const content_parts = @import("content_parts.zig");
const content_value = @import("../../content_value.zig");
const store_core = @import("../Store.zig");
const workspace_path = @import("../../workspace_path.zig");
const Bounded = @import("../../bounded.zig").Bounded;

/// A file the Host read for a Session: the directory it governs, and its text as the model reads it.
pub const Candidate = struct {
    directory: []const u8,
    text: []const u8,

    pub fn digest(candidate: *const Candidate) [32]u8 {
        return directoryDigest(candidate.directory);
    }
};

/// A capture's key: MySQL cannot index a directory path of up to 4 KiB, so rows are found by its digest.
pub fn directoryDigest(directory: []const u8) [32]u8 {
    return content_string.digest(directory);
}

/// The Session's Workspace, whose AGENTS.md chain the Message doors read.
pub const workspace = rsql.Read(.{
    .sql = "SELECT s.workspace FROM session s WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { workspace: *Bounded(workspace_path.max_bytes) },
    .cardinality = .optional,
});

/// Whether the Session captured a directory: the touch doors' pre-filter before they open a file.
pub const captured = rsql.Read(.{
    .sql = "SELECT 1 AS captured FROM context_capture c WHERE c.session_ref=?1 AND c.directory_digest=?2 LIMIT 1",
    .Args = struct { session: []const u8, directory_digest: [32]u8 },
    .Row = struct { captured: bool },
    .cardinality = .optional,
});

/// Whether a directory's latest capture holds a candidate's text: the writer's check for one candidate. A capture whose
/// text a database team deleted (#2371) holds none; `private` lets a private row fence. The row stays two flags, since
/// a Message's transition holds it.
const holds = rsql.Read(.{
    .sql = "SELECT coalesce(body.digest=?3 AND body.byte_length=?4,0) AS same,body.private FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++
        "WHERE c.session_ref=?1 AND c.directory_digest=?2 ORDER BY c.sequence DESC LIMIT 1",
    .Args = struct { session: []const u8, directory_digest: [32]u8, digest: [32]u8, length: u64 },
    .Row = struct { same: bool, private: ?bool },
    .cardinality = .optional,
});

/// A capture's text, or unavailable when a database team deleted it (#2371). A private row is damage and fences.
fn captureText(row: anytype) error{CorruptStore}!content_value.Available {
    return content_parts.publicAvailable(try content.Field.of(row, "body"), null);
}

/// Whether a reload's capture holds a text of `length` bytes and `digest`. As in `holds`, a deleted capture holds none,
/// so the reload captures the file again.
fn same(text: content_value.Available, length: u64, digest: *const [32]u8) bool {
    const value = switch (text) {
        .value => |value| value.identity(),
        .unavailable => return false,
    };
    return value.length == length and std.mem.eql(u8, &value.digest, digest);
}

/// Each captured directory's latest capture, oldest first, with its text's metadata: what a reload re-reads and compares.
pub const latest = rsql.Read(.{
    .sql = "SELECT c.directory," ++ content.Field.columns("body", "c.content_id") ++ " FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++
        "WHERE c.session_ref=?1 AND c.kind='agents_md' AND c.sequence=(SELECT max(x.sequence) FROM context_capture x WHERE x.session_ref=c.session_ref AND x.directory_digest=c.directory_digest) " ++
        "ORDER BY c.sequence",
    .Args = struct { session: []const u8 },
    .Row = struct { directory: Bounded(workspace_path.max_bytes), body_ref: rsql.Positive, body_length: ?u64, body_digest: ?[32]u8, body_private: ?bool, body_form: ?u8 },
    .cardinality = .each,
});

/// A captured directory's latest text, as a reload compares it.
pub const Latest = struct {
    directory: []const u8,
    text: content_value.Available,

    pub fn holds(capture: *const Latest, text: []const u8) bool {
        return same(capture.text, text.len, &content_string.digest(text));
    }
};

/// Collects `latest` rows into `arena`.
pub const LatestList = struct {
    arena: std.mem.Allocator,
    decoded: latest.Row = undefined,
    items: std.ArrayList(Latest) = .empty,
    failed: ?error{ OutOfMemory, CorruptStore } = null,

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

    /// The captures, once the read has run.
    pub fn result(list: *const LatestList) error{ OutOfMemory, CorruptStore }![]const Latest {
        if (list.failed) |err| return err;
        return list.items.items;
    }
};

/// The Session's next capture sequence, which its skill and AGENTS.md captures share, for an INSERT ... SELECT from `session s`.
pub const next_sequence_sql = "coalesce((SELECT max(c.sequence) FROM context_capture c WHERE c.session_ref=s.session_ref),0)+1";

const insert_capture = rsql.Write(.{
    .sql = "INSERT INTO context_capture(session_ref,sequence,kind,directory,directory_digest,content_id,recorded_at) " ++
        "SELECT s.session_ref," ++ next_sequence_sql ++ ",'agents_md',?2,?3,?4,@now FROM session s WHERE s.session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, directory: []const u8, directory_digest: [32]u8, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Saves a door's candidates to its Session's captures, one paged round each: a lookup, then `admits` and the append.
/// A retried transition calls `begin` again, so it restarts from the first candidate.
pub const Saving = struct {
    candidates: []const Candidate = &.{},
    session: rsql.SessionHead = undefined,
    next: u32 = 0,
    found: holds.Result = null,
    body: content.Import = undefined,

    pub fn of(session: *const rsql.SessionHead, candidates: []const Candidate) Saving {
        return .{ .candidates = candidates, .session = session.* };
    }

    pub fn begin(saving: *Saving, session: *const rsql.SessionHead) void {
        saving.* = .of(session, saving.candidates);
    }

    pub fn lookupNext(saving: *Saving, a: anytype) bool {
        if (saving.next == saving.candidates.len) return false;
        const candidate = &saving.candidates[saving.next];
        saving.body = .ofBytes(candidate.text, false);
        content.lookup(a, &saving.body);
        a.read(holds, .{ .session = &saving.session.ref, .directory_digest = candidate.digest(), .digest = saving.body.digest, .length = saving.body.length }, &saving.found);
        return true;
    }

    pub fn save(saving: *Saving, a: anytype, faults: store_core.Faults) !void {
        if (faults.content_import) return error.InjectedContentImportFailure;
        const candidate = &saving.candidates[saving.next];
        saving.next += 1;
        if (!try admits(saving.found)) return;
        const content_id = try content.importSequential(a, &saving.body, candidate.text);
        a.write(insert_capture, .{ .session = saving.session, .directory = candidate.directory, .directory_digest = candidate.digest(), .content_id = content_id });
    }
};

/// The one rule for whether a candidate is new to its Session: its directory has no capture, or the latest one holds
/// other text, so a reload appends a replacement and a door repeating the shown text appends nothing.
fn admits(found: holds.Result) error{CorruptStore}!bool {
    const capture = found orelse return true;
    if (capture.private == true) return error.CorruptStore;
    return !capture.same;
}

fn projectedSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.source_capture_sequence) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),0)";
}

/// Captures not yet in the Conversation, counted for the admission facts.
pub fn pendingCountSql(comptime session: []const u8) []const u8 {
    return "(SELECT count(*) FROM context_capture c WHERE c.session_ref=" ++ session ++ " AND c.kind='agents_md' AND c.sequence>" ++ projectedSql(session) ++ ")";
}

/// Bytes of captures not yet in the Conversation, for context pressure.
pub fn pendingBytesSql(comptime session: []const u8) []const u8 {
    return "(SELECT coalesce(sum(body.byte_length),0) FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++
        "WHERE c.session_ref=" ++ session ++ " AND c.kind='agents_md' AND c.sequence>" ++ projectedSql(session) ++ ")";
}

/// Projects every pending capture as its own `agents_md` entry at `position_base` onward, in capture order.
pub fn project(comptime last_ordinal: []const u8) type {
    return rsql.Write(.{
        .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_capture_sequence,content_id,recorded_at) " ++
            "SELECT c.session_ref," ++ last_ordinal ++ "+row_number() OVER (ORDER BY c.sequence),?3+row_number() OVER (ORDER BY c.sequence)-1,5,?2,c.sequence,c.content_id,@now " ++
            "FROM context_capture c WHERE c.session_ref=@session(?1) AND c.kind='agents_md' AND c.sequence>" ++ projectedSql("@session(?1)") ++ " ORDER BY c.sequence",
        .Args = struct { session: rsql.SessionHead, turn_id: u64, position_base: u64 },
        .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
    });
}

/// An `agents_md` entry shows exactly its capture's text in a Turn of the capture's Session.
pub const entry_consistent_sql = "(e.entry_kind=5 AND t.session_ref=e.session_ref AND EXISTS(SELECT 1 FROM context_capture capture " ++
    "WHERE capture.session_ref=e.session_ref AND capture.sequence=e.source_capture_sequence AND capture.kind='agents_md' AND capture.content_id=e.content_id)) OR ";
