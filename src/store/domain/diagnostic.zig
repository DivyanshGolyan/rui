const rsql = @import("../rsql.zig");
const Evidence = @import("../../diagnostic.zig").Evidence;
const AttemptBinding = @import("../../attempt.zig").AttemptBinding;

pub const Owner = enum(u8) { model = 1, action = 2 };
pub const ModelEdge = enum(u8) { claim = 1, settle = 2 };

pub fn validClaim(value: Evidence) bool {
    const fact = value.primary;
    return fact.cause == .http and fact.cause.http == 401 and fact.effect == .answered and fact.status == null and value.renewal == null;
}

const Payload = rsql.Blob(Evidence.encoded_len);

pub fn settledEvidence(payload: ?Payload, paired: bool, claim: ?Payload) ?Evidence {
    var value = Evidence.decode((payload orelse return null).slice()) orelse return null;
    if (paired) {
        const observed = Evidence.decode((claim orelse return null).slice()) orelse return null;
        if (!validClaim(observed)) return null;
        if (value.primary.cause == .interrupted and value.renewal == null) value.renewal = value.primary;
        value.primary = observed.primary;
    }
    return value;
}

const Row = @import("../../diagnostic_read.zig").Row;
pub const Rejection = rsql.Blob(160);

const rejection_codes = blk: {
    var codes: []const u8 = "";
    for (@import("std").enums.values(@import("../../failure_class.zig").Output)) |output| {
        codes = codes ++ (if (codes.len == 0) "'" else ",'") ++ @tagName(output) ++ "'";
    }
    break :blk codes;
};

pub const rejection_sql = "CASE WHEN f.edge=2 AND f.retry_due_at_ms IS NULL AND f.occurrence=o.attempt_ordinal AND c.edge IS NULL " ++
    "AND o.resolution_code IN (" ++ rejection_codes ++ ") THEN " ++
    @import("content.zig").Field.boundedBytes("o.resolution_content_id", Rejection.blob_capacity, "private=0 AND form=0") ++ " END AS rejection";

pub fn withRejection(row: Row, rejection: ?Rejection) Row {
    const saved = rejection orelse return row;
    const reason = @import("../../output_rejection.zig").parseReason(saved.slice()) orelse return row;
    var result = row;
    if (row.accepts(reason)) result.decoder_reason = reason;
    return result;
}

pub const interrupted: Evidence = .{ .primary = .{ .cause = .interrupted, .effect = .possible } };
pub const columns = "INSERT INTO failure_fact(session_ref,session_created_seq,owner_kind,owner_id,occurrence,edge,observed_at,retry_due_at_ms,facts_v1) ";

pub const displaced = rsql.Write(.{
    .sql = columns ++ "SELECT r.session,r.created_seq,1,r.operation_id,r.attempt_ordinal,2,@now,NULL,r.payload FROM @rows(?1) r",
    .Args = rsql.RowList(struct {
        session: @import("../../change_ring.zig").Id,
        created_seq: u64,
        operation_id: u64,
        attempt_ordinal: u64,
        payload: [Evidence.encoded_len]u8,
    }),
    .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
});

const record = rsql.Write(.{
    .sql = columns ++
        "VALUES(@session(?1),?2,?3,?4,?5,?6,@now,?7,?8)",
    .Args = struct {
        session: rsql.SessionHead,
        created_seq: u64,
        owner: u8,
        id: u64,
        occurrence: u64,
        edge: u8,
        retry_due_at_ms: ?u64,
        facts: [Evidence.encoded_len]u8,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn queueModel(r: anytype, session: rsql.SessionHead, created_seq: u64, binding: AttemptBinding, edge: ModelEdge, evidence: Evidence, retry_due_at_ms: ?u64) void {
    r.write(record, .{
        .session = session,
        .created_seq = created_seq,
        .owner = @backingInt(Owner.model),
        .id = binding.operation_id,
        .occurrence = binding.attempt_ordinal,
        .edge = @backingInt(edge),
        .retry_due_at_ms = retry_due_at_ms,
        .facts = evidence.encode(),
    });
}
