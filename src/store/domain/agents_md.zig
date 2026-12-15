const std = @import("std");
const content_string = @import("../../content_string.zig");
const change_ring = @import("../../change_ring.zig");
const rsql = @import("../rsql.zig");
const content = @import("content.zig");
const content_parts = @import("content_parts.zig");
const content_value = @import("../../content_value.zig");
const store_core = @import("../Store.zig");
const store_access = @import("../access.zig");
const transition = @import("../transition.zig");
const workspace_path = @import("../../workspace_path.zig");
const Bounded = @import("../../bounded.zig").Bounded;

pub const Candidate = struct {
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

pub const latest = rsql.Read(.{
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

pub const next_sequence_sql = nextSequenceOf("s.session_ref");

fn nextSequenceOf(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(c.sequence) FROM context_capture c WHERE c.session_ref=" ++ session ++ "),0)+1";
}

const insert_capture = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO context_capture(session_ref,sequence,kind,directory,directory_digest,content_id,recorded_at) " ++
        "SELECT s.session_ref," ++ next_sequence_sql ++ ",'agents_md',?2,?3,?4,@now FROM session s WHERE s.session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, directory: []const u8, directory_digest: [32]u8, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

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
        (try a.positions(saving.session)).event(.{ .agents_md_added = saving.body.length });
    }
};

pub const CapturePlan = struct {
    pub const path: transition.Path = .edge;
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id," ++ rsql.session_head_columns ++ ",(SELECT CASE WHEN body.private=1 THEN 2 WHEN body.digest=k.digest AND body.byte_length=k.length THEN 1 ELSE 0 END " ++
            "FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++ "WHERE c.session_ref=s.session_ref AND c.sequence=(SELECT max(x.sequence) FROM context_capture x WHERE x.session_ref=s.session_ref AND x.directory_digest=k.directory_digest)) AS held " ++
            "FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, directory_digest: [32]u8, digest: [32]u8, length: u64 }),
        .Row = struct { id: u64, head: rsql.SessionHead, held: ?u8 },
        .cardinality = .each,
    });
    const Held = enum(u8) { different = 0, same = 1, private = 2 };
    pub const lookups = .{content.PlanLookup};
    pub const writes = .{
        rsql.Write(.{
            .sql = "INSERT INTO context_capture(session_ref,sequence,kind,directory,directory_digest,content_id,recorded_at) " ++
                "SELECT r.session," ++ nextSequenceOf("r.session") ++ ",'agents_md',r.directory,r.directory_digest,r.content_id,@now FROM @rows(?1) r",
            .Args = rsql.RowListOf(struct { session: change_ring.Id, directory: rsql.RowText(workspace_path.max_bytes), directory_digest: [32]u8, content_id: u64 }, set_max),
            .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
        }),
        store_access.HeadChange.Statement,
    };
    const set_max = 1;

    pub const Input = struct {
        id: u64,
        session: change_ring.Id,
        directory: []const u8,
        text: []const u8,
        directory_digest: [32]u8,
        digest: [32]u8,
        length: u64,

        pub fn of(id: u64, session: *const change_ring.Id, candidate: *const Candidate) Input {
            return .{ .id = id, .session = session.*, .directory = candidate.directory, .text = candidate.text, .directory_digest = candidate.digest(), .digest = content_string.digest(candidate.text), .length = candidate.text.len };
        }
    };
    pub const Failure = error{CorruptStore};
    pub const Identities = struct {};
    pub const Result = void;
    pub const Effect = void;
    pub const Values = struct {
        input: Input,
        contents: content.Interning(1),
        claim: store_access.Positions,
    };

    fn keyed(input: *const Input) content.Interning(1) {
        var texts: content.Interning(1) = .{};
        _ = texts.add(input.text, false);
        return texts;
    }

    pub fn lookupCounts(_: *const Input) [1]usize {
        return .{1};
    }

    pub fn lookupKeys(input: *const Input, keys: *transition.Plan(@This()).LookupKeys) void {
        keyed(input).keys(input.id, &keys[0]);
    }

    pub fn decide(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found, matches: transition.Plan(@This()).Matches) transition.Plan(@This()).Decision {
        if (row.held) |held| switch (std.enums.fromInt(Held, held) orelse return .{ .failed = error.CorruptStore }) {
            .different => {},
            .same => return .declined,
            .private => return .{ .failed = error.CorruptStore },
        };
        var values: Values = .{ .input = input, .contents = keyed(&input), .claim = store_access.Positions.of(row.head, found) };
        values.contents.found(matches[0]) catch |err| return .{ .failed = err };
        values.claim.event(.{ .agents_md_added = input.length });
        _ = store_access.HeadChange.of(&values.claim) catch |err| return .{ .failed = err };
        return .{ .proceed = values };
    }

    pub fn rows(values: *const Values, _: Identities) transition.Plan(@This()).Writes {
        const input = &values.input;
        return .{
            .{ .session = input.session, .directory = .{ .bytes = input.directory }, .directory_digest = input.directory_digest, .content_id = values.contents.contentId(0) },
            store_access.HeadChange.of(&values.claim) catch unreachable,
        };
    }

    pub fn result(_: Values) Result {}

    pub fn effect(_: Input, _: Identities) Effect {}
};

fn admits(found: holds.Result) error{CorruptStore}!bool {
    const capture = found orelse return true;
    if (capture.private == true) return error.CorruptStore;
    return !capture.same;
}

fn projectedSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.source_capture_sequence) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),0)";
}

pub fn pendingCountSql(comptime session: []const u8) []const u8 {
    return "(SELECT count(*) FROM context_capture c WHERE c.session_ref=" ++ session ++ " AND c.kind='agents_md' AND c.sequence>" ++ projectedSql(session) ++ ")";
}

pub fn pendingBytesSql(comptime session: []const u8) []const u8 {
    return "(SELECT coalesce(sum(body.byte_length),0) FROM context_capture c " ++ content.Field.join("body", "c.content_id") ++
        "WHERE c.session_ref=" ++ session ++ " AND c.kind='agents_md' AND c.sequence>" ++ projectedSql(session) ++ ")";
}

pub fn project(comptime last_ordinal: []const u8) type {
    return rsql.Write(.{
        .loop_debt = true,
        .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_capture_sequence,content_id,recorded_at) " ++
            "SELECT batch.session," ++ last_ordinal ++ "+row_number() OVER (PARTITION BY batch.session ORDER BY c.sequence),batch.position_base+row_number() OVER (PARTITION BY batch.session ORDER BY c.sequence)-1,5,batch.turn_id,c.sequence,c.content_id,@now " ++
            "FROM @rows(?1) batch JOIN context_capture c ON c.session_ref=batch.session AND c.kind='agents_md' AND c.sequence>" ++ projectedSql("batch.session") ++ " ORDER BY c.sequence",
        .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, position_base: u64 }),
        .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
    });
}

pub const entry_consistent_sql = "(e.entry_kind=5 AND t.session_ref=e.session_ref AND EXISTS(SELECT 1 FROM context_capture capture " ++
    "WHERE capture.session_ref=e.session_ref AND capture.sequence=e.source_capture_sequence AND capture.kind='agents_md' AND capture.content_id=e.content_id)) OR ";
