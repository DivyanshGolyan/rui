const Field = @import("content_sql.zig");
const Step = @import("migration_step.zig").Step;
const Encoding = @import("mail_upgrade_value.zig").Encoding;
const confirms = @import("mail_upgrade_value.zig").confirms;

pub const conversion: Step = .{ .sqlite = statements(false), .mysql = statements(true) };

const guard_prefix = "INSERT INTO upgrade_guard(failure) SELECT '";

pub fn failure(statement: []const u8, err: anyerror) anyerror {
    const std = @import("std");
    inline for (.{ error.OutstandingSessionCreate, error.NonContiguousMailPrefix, error.CyclicSessionParents, error.MailIdExhausted }) |guard| {
        if (std.mem.startsWith(u8, statement, comptime guard_prefix ++ @errorName(guard) ++ "'")) return guard;
    }
    return err;
}

fn reject(comptime name: []const u8, comptime condition: []const u8) [:0]const u8 {
    return guard_prefix ++ name ++ "' UNION ALL SELECT '" ++ name ++ "' WHERE " ++ condition;
}

fn maximum(comptime mysql: bool, comptime sources: anytype) []const u8 {
    var parts: []const u8 = if (mysql) "greatest(0" else "max(0";
    for (sources) |source| parts = parts ++ ",coalesce((SELECT max(" ++ source[0] ++ ") FROM " ++ source[1] ++ "),0)";
    return parts ++ ")";
}

const temp = "CREATE TEMPORARY TABLE ";
const claim = "a.action_id=w.cause_position AND a.session_ref=w.sender_ref AND a.peer_outbox_id=w.old_id AND a.resolution_code IS NULL";
const pair = "sender_ref,sender_seq,target_ref,target_seq";
const request_order = "old_id,sender_ref,sender_seq,target_ref,target_seq";
const create_pending = "EXISTS(SELECT 1 FROM session_outbox WHERE kind='create' AND answer IS NULL) OR EXISTS(SELECT 1 FROM session_create c LEFT JOIN session_outbox o ON " ++
    "o.sender_ref=c.sender_ref AND o.sender_seq=c.sender_seq AND o.target_ref=c.target_ref AND o.target_seq=c.target_seq AND o.outbox_id=c.outbox_id AND o.kind='create' WHERE o.answer IS NULL)";

fn statements(comptime mysql: bool) []const [:0]const u8 {
    @setEvalBranchQuota(500000);
    const birth_floor = maximum(mysql, .{
        .{ "birth_id_mark", "store_lane" },  .{ "birth_id", "session" },          .{ "birth_id", "birth_reservation" }, .{ "target_seq", "session_create" },
        .{ "child_seq", "session_child" },   .{ "sender_seq", "session_child" },  .{ "parent_seq", "session" },         .{ "sender_seq", "session_outbox" },
        .{ "target_seq", "session_outbox" }, .{ "origin_seq", "session_outbox" },
    });
    const mail_floor = maximum(mysql, .{
        .{ "outbox_id_mark", "store_lane" },       .{ "outbox_id", "session_outbox" },     .{ "last_mail_id", "session_child" },
        .{ "peer_outbox_id", "action_operation" }, .{ "request_id", "birth_reservation" }, .{ "outbox_id", "session_create" },
    });
    const content_floor = maximum(mysql, .{ .{ "content_id_mark", "store_lane" }, .{ "content_id", "content" } });
    const publication_floor = maximum(mysql, .{ .{ "last_seq", "session_publication" }, .{ "created_seq", "session" }, .{ "birth_id_mark", "store_lane" } });
    const E = Encoding(mysql);
    const ref = if (mysql) "VARBINARY(6)" else "TEXT";
    const drop = if (mysql) "DROP TEMPORARY TABLE IF EXISTS " else "DROP TABLE temp.";
    const suffix = E.join(.{ "CASE WHEN o.kind='approval' THEN 'ask' ELSE o.kind END", "'/'", "s.store_id", "'/'", "o.target_ref", "'/'", "o.target_seq", "'/'", "o.origin_ref", "'/'", "o.origin_seq", "'/'", "CASE WHEN o.kind='owed' THEN o.outbox_id ELSE o.cause_position END" });
    const key = E.join(.{ "'rui.core/'", suffix });
    const local = "CASE WHEN o.kind='message' THEN " ++ E.join(.{ "'rui.core/message_agent/'", "o.cause_position" }) ++ " ELSE " ++ E.join(.{ "'rui.core/do/'", suffix }) ++ " END";
    const local_match = "l.kind=2 AND l.target=k.target_ref AND l.input_digest=" ++ E.hash("k.delivery_key");
    const old = [_][:0]const u8{
        temp ++ "upgrade_guard(failure VARCHAR(64) PRIMARY KEY)",
        reject("OutstandingSessionCreate", create_pending),
        reject("MailAlreadyConverted", "EXISTS(SELECT 1 FROM session_mail) OR EXISTS(SELECT 1 FROM session_received) OR EXISTS(SELECT 1 FROM pending_child_result)"),
        "UPDATE session SET birth_id=created_seq WHERE birth_id IS NULL OR birth_id=0",
        temp ++ "upgrade_floor AS SELECT " ++ birth_floor ++ " AS birth_hi," ++ mail_floor ++ " AS mail_hi," ++ content_floor ++ " AS content_hi," ++ publication_floor ++ " AS list_hi",
        reject("InvalidIdentityFloor", "NOT EXISTS(SELECT 1 FROM store_lane WHERE lane=0) OR NOT EXISTS(SELECT 1 FROM session_publication WHERE slot=1) OR EXISTS(SELECT 1 FROM upgrade_floor WHERE birth_hi>=9223372036854775807 OR list_hi>=9223372036854775807)"),
        temp ++ "upgrade_keys AS SELECT o.*," ++ key ++ " AS delivery_key," ++ local ++ " AS local_key FROM session_outbox o CROSS JOIN store s WHERE s.slot=1",
        temp ++ "upgrade_facts AS SELECT k.sender_ref,k.sender_seq,k.target_ref,k.target_seq,k.outbox_id AS old_id,k.origin_ref,k.origin_seq,k.cause_position,k.kind,k.answer,k.since," ++
            "h.session_ref IS NOT NULL AS present,b.session_ref IS NOT NULL AS live_origin,e.child_ref IS NOT NULL AS registered,e.last_mail_id,i.position,i.message_delivered," ++
            "l.command_key IS NOT NULL AS acted,d.command_key IS NOT NULL AS received," ++
            "CASE WHEN d.command_key IS NOT NULL THEN d.accepted WHEN " ++ local_match ++ " THEN l.accepted END AS verdict," ++
            "coalesce(d.code,l.code) AS code,diag." ++ E.payload ++ " AS diagnostic,a.parent_operation_id,op.turn_id," ++
            "CASE WHEN k.kind='message' AND d.command_key IS NOT NULL AND (l.command_key IS NULL OR (" ++ local_match ++ ") OR d.accepted<>0 OR d.kind<>2 OR d.target<>k.target_ref OR d.input_digest<>" ++ E.hash("k.delivery_key") ++ ") THEN 1 ELSE 0 END AS conflict " ++
            "FROM upgrade_keys k LEFT JOIN session p ON p.session_ref=k.target_ref AND p.birth_id=k.target_seq LEFT JOIN session_state h ON h.session_ref=p.session_ref " ++
            "LEFT JOIN session b ON b.session_ref=k.origin_ref AND b.birth_id=k.origin_seq " ++
            "LEFT JOIN session_child e ON e.sender_ref=k.target_ref AND e.sender_seq=k.target_seq AND e.child_ref=k.sender_ref AND e.child_seq=k.sender_seq AND e.retired=0 " ++
            "LEFT JOIN session_inbox i ON i.target_ref=k.target_ref AND i.source_ref=k.origin_ref AND i.source_id=k.cause_position AND i.kind=CASE WHEN k.kind='approval' THEN 'approval' ELSE 'ending' END " ++
            "LEFT JOIN command l ON l.command_key=k.local_key LEFT JOIN command d ON d.command_key=k.delivery_key " ++
            Field.join("diag", "CASE WHEN d.command_key IS NOT NULL THEN d.secondary_content_id ELSE l.secondary_content_id END") ++
            "LEFT JOIN action_operation a ON a.action_id=k.cause_position AND a.session_ref=k.sender_ref AND a.peer_outbox_id=k.outbox_id AND a.resolution_code IS NULL " ++
            "LEFT JOIN model_call op ON op.operation_id=a.parent_operation_id",
        reject("InvalidMessageClaim", "EXISTS(SELECT 1 FROM upgrade_facts WHERE answer IS NULL AND kind='message' AND (conflict=1 OR parent_operation_id IS NULL OR turn_id IS NULL OR live_origin=0 OR origin_ref<>sender_ref OR origin_seq<>sender_seq OR target_seq=0))"),
        temp ++ "upgrade_work AS SELECT f.*,CASE WHEN answer IS NOT NULL THEN 1 WHEN kind='message' THEN verdict IS NOT NULL " ++
            "WHEN received=1 OR present=0 OR sender_seq=0 THEN 1 WHEN kind='stop' THEN acted " ++
            "WHEN kind='owed' THEN registered=0 OR coalesce(last_mail_id,0)>=old_id " ++
            "WHEN kind='approval' THEN position IS NOT NULL OR live_origin=0 " ++
            "WHEN kind IN ('ending','event','input') THEN acted=1 OR live_origin=0 OR (position IS NOT NULL AND (kind='event' OR message_delivered=1)) ELSE 0 END AS consumed FROM upgrade_facts f",
        reject("NonContiguousMailPrefix", "EXISTS(SELECT 1 FROM upgrade_work GROUP BY " ++ pair ++ " HAVING max(CASE WHEN consumed=1 THEN old_id END)>min(CASE WHEN consumed=0 THEN old_id END))"),
        "INSERT INTO session_received(sender_ref,sender_birth,target_ref,target_birth,through_id) SELECT " ++ pair ++ ",max(old_id) FROM upgrade_work WHERE consumed=1 AND sender_seq>0 AND target_seq>0 GROUP BY " ++ pair,
        temp ++ "upgrade_queue(sender_ref " ++ ref ++ ",sender_seq BIGINT,target_ref " ++ ref ++ ",target_seq BIGINT,old_id BIGINT,origin_ref " ++ ref ++ ",origin_seq BIGINT,cause_position BIGINT,since BIGINT,parent_operation_id BIGINT,turn_id BIGINT,code VARCHAR(96),diagnostic BLOB,kind VARCHAR(16),phase INTEGER)",
        "INSERT INTO upgrade_queue SELECT " ++ pair ++ ",old_id,origin_ref,origin_seq,cause_position,since,parent_operation_id,turn_id,code,diagnostic," ++
            "CASE WHEN consumed=1 THEN 'reply' WHEN kind='ending' AND position IS NOT NULL THEN 'input' ELSE kind END AS kind,consumed AS phase " ++
            "FROM upgrade_work WHERE answer IS NULL AND (consumed=0 OR kind='message' OR (kind='stop' AND present=0 AND sender_seq>0 AND target_seq>0))",
        "INSERT INTO upgrade_queue(sender_ref,sender_seq,target_ref,target_seq,old_id,origin_ref,origin_seq,cause_position,kind,phase) " ++
            "SELECT b.session_ref,b.birth_id,p.session_ref,p.birth_id,i.inbox_id,b.session_ref,b.birth_id,i.source_id,'approval',0 FROM session_inbox i " ++
            "JOIN session b ON b.session_ref=i.source_ref JOIN session p ON p.session_ref=i.target_ref JOIN action_operation a ON a.session_ref=i.source_ref AND a.action_id=i.source_id AND a.approval_position IS NOT NULL " ++
            "WHERE i.kind='approval' AND i.position IS NULL AND i.applied_at=0 AND NOT EXISTS(SELECT 1 FROM upgrade_work w WHERE w.kind='approval' AND w.target_ref=i.target_ref AND w.cause_position=i.source_id)",
        "DELETE FROM session_inbox WHERE kind='approval' AND position IS NULL AND applied_at=0",
    };
    const cleanup = blk: {
        var sql: []const [:0]const u8 = &.{};
        for (.{ "guard", "floor", "keys", "facts", "work", "queue", "local", "debt", "need", "send", "frames", "arguments", "bytes", "values", "new", "ready" }) |name| sql = sql ++ .{drop ++ "upgrade_" ++ name};
        break :blk sql;
    };
    const all = &old ++ obligations() ++ publish(mysql) ++ cleanup;
    return all;
}

const live_parent = "p.session_ref=s.parent_ref AND p.birth_id=s.parent_seq";
const child_key = "e.sender_ref=s.parent_ref AND e.sender_seq=s.parent_seq AND e.child_ref=s.session_ref AND e.child_seq=s.birth_id";
const exact_child = "s.parent_ref=session_child.sender_ref AND s.parent_seq=session_child.sender_seq AND s.session_ref=session_child.child_ref AND s.birth_id=session_child.child_seq";
const exact_reservation = "r.target_ref=session_child.child_ref AND r.birth_id=session_child.child_seq AND r.sender_ref=session_child.sender_ref AND r.sender_birth=session_child.sender_seq AND r.request_id IS NOT NULL";

fn obligations() []const [:0]const u8 {
    const rows = [_][:0]const u8{
        reject("CyclicSessionParents", "(WITH RECURSIVE rooted(ref,birth) AS (SELECT s.session_ref,s.birth_id FROM session s LEFT JOIN session p ON " ++ live_parent ++
            " WHERE p.session_ref IS NULL UNION ALL SELECT c.session_ref,c.birth_id FROM rooted r JOIN session c ON c.parent_ref=r.ref AND c.parent_seq=r.birth) SELECT count(*) FROM rooted)<>(SELECT count(*) FROM session)"),
        "UPDATE session_child SET retired=1,since=NULL WHERE retired=0 AND NOT EXISTS(SELECT 1 FROM birth_reservation r WHERE " ++ exact_reservation ++ ") AND NOT EXISTS(SELECT 1 FROM session s JOIN session p ON " ++ live_parent ++ " WHERE " ++ exact_child ++ ")",
        "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT s.parent_ref,s.parent_seq,s.session_ref,s.birth_id FROM session s JOIN session p ON " ++ live_parent ++ " LEFT JOIN session_child e ON " ++ child_key ++ " WHERE e.child_ref IS NULL",
        reject("RetiredInstalledChild", "EXISTS(SELECT 1 FROM session s JOIN session p ON " ++ live_parent ++ " JOIN session_child e ON " ++ child_key ++ " WHERE e.retired=1)"),
        temp ++ "upgrade_debt AS SELECT q.sender_ref,q.sender_seq,q.target_ref,q.target_seq,min(m.admitted_at) AS since FROM upgrade_queue q " ++
            "JOIN turn t ON t.session_ref=q.sender_ref AND t.turn_id=q.cause_position JOIN admission m ON m.admission_id=t.first_admission_id AND m.session_ref=t.session_ref " ++
            "WHERE q.kind IN ('ending','input') AND NOT " ++ confirms ++ " GROUP BY q.sender_ref,q.sender_seq,q.target_ref,q.target_seq",
        temp ++ "upgrade_local AS SELECT t.session_ref,m.admitted_at AS since FROM turn t JOIN admission m ON m.admission_id=t.first_admission_id AND m.session_ref=t.session_ref WHERE t.outcome_at=0 " ++
            "UNION ALL SELECT m.session_ref,m.admitted_at FROM admission m WHERE m.turn_id IS NULL AND m.admission_id>coalesce((SELECT max(c.admission_cutoff) FROM command c WHERE c.session_ref=m.session_ref),0) " ++
            "UNION ALL SELECT target_ref,since FROM upgrade_debt UNION ALL SELECT e.sender_ref,e.since FROM session_child e JOIN birth_reservation r ON r.target_ref=e.child_ref AND r.birth_id=e.child_seq AND r.sender_ref=e.sender_ref AND r.sender_birth=e.sender_seq WHERE e.retired=0 AND e.since IS NOT NULL",
        temp ++ "upgrade_need AS WITH RECURSIVE need(ref,since) AS (SELECT session_ref,min(since) FROM upgrade_local GROUP BY session_ref UNION ALL " ++
            "SELECT p.session_ref,n.since FROM need n JOIN session s ON s.session_ref=n.ref JOIN session p ON " ++ live_parent ++ ") SELECT ref,min(since) AS since FROM need GROUP BY ref",
        "UPDATE session SET obligation_since=(SELECT n.since FROM upgrade_need n WHERE n.ref=session.session_ref)",
        "UPDATE session_child SET since=(SELECT min(d.since) FROM (SELECT s.session_ref AS child,s.birth_id AS birth,s.obligation_since AS since FROM session s UNION ALL SELECT sender_ref,sender_seq,since FROM upgrade_debt) d " ++
            "WHERE d.child=session_child.child_ref AND d.birth=session_child.child_seq) WHERE retired=0 AND EXISTS(SELECT 1 FROM session s WHERE " ++ exact_child ++ ")",
        "INSERT INTO upgrade_queue(sender_ref,sender_seq,target_ref,target_seq,old_id,origin_ref,origin_seq,cause_position,kind,since,phase) " ++
            "SELECT s.session_ref,s.birth_id,p.session_ref,p.birth_id,0,s.session_ref,s.birth_id,0,'owed',s.obligation_since,2 FROM session s JOIN session p ON " ++ live_parent ++
            " WHERE EXISTS(SELECT 1 FROM upgrade_debt d WHERE d.sender_ref=s.session_ref AND d.sender_seq=s.birth_id) OR EXISTS(SELECT 1 FROM upgrade_work w WHERE w.kind='owed' AND w.consumed=0 AND w.sender_ref=s.session_ref AND w.sender_seq=s.birth_id AND w.target_ref=p.session_ref AND w.target_seq=p.birth_id)",
    };
    return &rows;
}

fn publish(comptime mysql: bool) []const [:0]const u8 {
    const E = Encoding(mysql);
    const body = if (mysql) "CONCAT(arg.head,coalesce((SELECT GROUP_CONCAT(k.bytes ORDER BY k.chunk_index SEPARATOR '') FROM content_chunk k WHERE k.content_id=arg.content_id),X''))" else "arg.payload";
    const args = if (mysql) "CONVERT(body USING utf8mb4)" else "CAST(body AS TEXT)";
    const destination = if (mysql) "JSON_UNQUOTE(JSON_EXTRACT(" ++ args ++ ",'$.id'))" else "json_extract(" ++ args ++ ",'$.id')";
    const message = if (mysql) "JSON_UNQUOTE(JSON_EXTRACT(" ++ args ++ ",'$.text'))" else "json_extract(" ++ args ++ ",'$.text')";

    const content_match = Field.joinIdentity("c", "v.digest", "v.n", "v.private");
    const rows = [_][:0]const u8{
        reject("MailIdExhausted", "(SELECT count(*) FROM upgrade_queue)>=9223372036854775807-(SELECT mail_hi FROM upgrade_floor)"),
        temp ++ "upgrade_send AS SELECT q.*,f.mail_hi+row_number() OVER(ORDER BY phase," ++ request_order ++ ",kind,cause_position) AS fresh FROM upgrade_queue q CROSS JOIN upgrade_floor f",
        temp ++ "upgrade_frames AS SELECT fresh,kind,origin_ref,origin_seq,cause_position FROM upgrade_send WHERE kind IN ('ending','input','event','approval') " ++
            "UNION ALL SELECT -i.inbox_id,i.kind,i.source_ref,s.birth_id,i.source_id FROM session_inbox i JOIN session s ON s.session_ref=i.source_ref " ++
            "WHERE i.position IS NOT NULL AND i.frame_content_id IS NULL AND i.kind IN ('ending','approval')",
        temp ++ "upgrade_bytes(fresh BIGINT PRIMARY KEY,private INTEGER NOT NULL,body " ++ (if (mysql) "MEDIUMBLOB" else "BLOB") ++ " NOT NULL)",
        "INSERT INTO upgrade_bytes SELECT q.fresh,1," ++ E.result ++ " FROM upgrade_frames q JOIN turn t ON t.turn_id=q.cause_position AND t.session_ref=q.origin_ref " ++
            "JOIN session s ON s.session_ref=t.session_ref AND s.birth_id=q.origin_seq JOIN admission m ON m.admission_id=t.first_admission_id AND m.session_ref=t.session_ref " ++
            Field.join("c", "t.outcome_content_id") ++ "WHERE q.kind IN ('ending','input','event') AND t.outcome_code IS NOT NULL AND t.outcome_at>0",
        "INSERT INTO upgrade_bytes SELECT q.fresh,1," ++ E.approval ++ " FROM upgrade_frames q JOIN action_operation a ON a.action_id=q.cause_position AND a.session_ref=q.origin_ref " ++
            "JOIN session s ON s.session_ref=a.session_ref AND s.birth_id=q.origin_seq JOIN model_call op ON op.operation_id=a.parent_operation_id " ++
            "JOIN model_output_item i ON i.operation_id=op.operation_id AND i.call_ordinal=a.call_ordinal " ++ Field.joinStored("n", "i.name_content_id") ++
            "LEFT JOIN tool_record tool ON tool.tool_record_id=(SELECT min(r.tool_record_id) FROM tool_set_member tm JOIN tool_record r ON r.tool_record_id=tm.tool_record_id WHERE tm.tool_set_id=op.tool_set_id AND r.name=" ++ (if (mysql) "n.head" else "CAST(n.payload AS TEXT)") ++ ") " ++
            "WHERE q.kind='approval' AND a.approval_position IS NOT NULL AND i.field_metadata IS NOT NULL",
        temp ++ "upgrade_arguments AS SELECT q.fresh,q.target_ref,arg.digest,arg.byte_length," ++ body ++ " AS body FROM upgrade_send q JOIN action_operation a ON a.action_id=q.cause_position " ++
            "JOIN model_output_item i ON i.operation_id=q.parent_operation_id AND i.call_ordinal=a.call_ordinal " ++ Field.joinStored("arg", "i.arguments_content_id") ++
            "WHERE q.kind='message' AND arg.form=0",
        reject("DamagedMessageArguments", "EXISTS(SELECT 1 FROM upgrade_arguments WHERE body IS NULL OR length(body)<>byte_length OR digest<>" ++ E.digest ++ ")"),
        "INSERT INTO upgrade_bytes SELECT fresh,0," ++ E.blob(message) ++ " FROM upgrade_arguments WHERE " ++ destination ++ "=target_ref",
        temp ++ "upgrade_values AS SELECT fresh,private,body,length(body) AS n," ++ E.digest ++ " AS digest FROM upgrade_bytes",
        reject("UnrepresentableMailContent", "EXISTS(SELECT 1 FROM upgrade_values WHERE (private=1 AND n>2048) OR (private=0 AND n NOT BETWEEN 1 AND 65536))"),
        temp ++ "upgrade_new AS SELECT v.digest,v.private,v.n,min(v.fresh) AS first_id FROM upgrade_values v " ++ content_match ++ " WHERE c.content_id IS NULL GROUP BY v.digest,v.private,v.n",
        reject("ContentIdExhausted", "(SELECT count(*) FROM upgrade_new)>=9223372036854775807-(SELECT content_hi FROM upgrade_floor)"),
        "INSERT INTO content(content_id,digest,byte_length,private," ++ E.payload ++ ") SELECT f.content_hi+row_number() OVER(ORDER BY n.first_id),n.digest,n.n,n.private,v.body FROM upgrade_new n JOIN upgrade_values v ON v.fresh=n.first_id CROSS JOIN upgrade_floor f",
        "UPDATE session_inbox SET frame_content_id=(SELECT c.content_id FROM upgrade_values v " ++ content_match ++ " WHERE v.fresh=-session_inbox.inbox_id) WHERE frame_content_id IS NULL AND position IS NOT NULL",
        temp ++ "upgrade_ready AS SELECT q.*,CASE q.kind WHEN 'stop' THEN " ++ E.stop ++ " WHEN 'owed' THEN " ++ E.owed ++ " WHEN 'message' THEN " ++ E.message ++
            " WHEN 'reply' THEN CASE WHEN q.parent_operation_id IS NULL THEN " ++ E.gone ++ " ELSE " ++ E.answer ++ " END END AS frame,CASE WHEN v.private=1 THEN c.content_id END AS retained " ++
            "FROM upgrade_send q LEFT JOIN upgrade_values v ON v.fresh=q.fresh " ++ content_match ++
            " LEFT JOIN (SELECT sender_ref,sender_seq,old_id FROM upgrade_work WHERE kind='stop' AND sender_ref=origin_ref AND sender_seq=origin_seq AND old_id=cause_position " ++
            "GROUP BY sender_ref,sender_seq,old_id HAVING count(*)>1) broadcast ON q.kind='stop' AND broadcast.sender_ref=q.sender_ref AND broadcast.sender_seq=q.sender_seq AND broadcast.old_id=q.old_id",
        reject("InvalidUpgradePayload", "EXISTS(SELECT 1 FROM upgrade_ready WHERE (frame IS NULL)=(retained IS NULL) OR length(frame)>256 OR (kind='stop' AND origin_seq=0) OR (kind='reply' AND parent_operation_id IS NOT NULL AND ((code IN ('skill_text_invalid','skill_file_too_large','skill_file_unavailable'))<>(diagnostic IS NOT NULL) OR length(diagnostic)>120)))"),
        "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,inline_value,content_id) SELECT CASE WHEN phase=1 THEN target_ref ELSE sender_ref END,CASE WHEN phase=1 THEN target_seq ELSE sender_seq END," ++
            "CASE WHEN phase=1 THEN sender_ref ELSE target_ref END,CASE WHEN phase=1 THEN sender_seq ELSE target_seq END,fresh,kind,frame,retained FROM upgrade_ready",
        if (mysql) "UPDATE action_operation a JOIN upgrade_send w ON " ++ claim ++ " SET a.peer_outbox_id=w.fresh WHERE w.kind='message'" else "UPDATE action_operation AS a SET peer_outbox_id=w.fresh FROM upgrade_send w WHERE " ++ claim ++ " AND w.kind='message'",
        "UPDATE store_lane SET birth_id_mark=(SELECT birth_hi FROM upgrade_floor)",
        "UPDATE store_lane SET outbox_id_mark=coalesce((SELECT max(outbox_id) FROM session_mail),(SELECT mail_hi FROM upgrade_floor))",
        "UPDATE store_lane SET content_id_mark=(SELECT content_hi FROM upgrade_floor)+(SELECT count(*) FROM upgrade_new)",
        "UPDATE session_publication SET last_seq=(SELECT list_hi FROM upgrade_floor) WHERE slot=1",
    };
    return &rows;
}

pub const release_source: Step = .{
    .sqlite_strict_only = true,
    .sqlite = &.{
        "ALTER TABLE session_inbox RENAME TO inbox_with_origin",
        "CREATE TABLE session_inbox(\n inbox_id INTEGER PRIMARY KEY NOT NULL CHECK(inbox_id>0),\n target_ref TEXT NOT NULL REFERENCES session(session_ref),\n source_ref TEXT NOT NULL,\n kind TEXT NOT NULL CHECK(length(CAST(kind AS BLOB)) BETWEEN 4 AND 8 AND kind IN ('approval','ending','stop')),\n source_id INTEGER CHECK(source_id IS NULL OR source_id>0),\n position INTEGER CHECK(position IS NULL OR position>0),\n message_delivered INTEGER CHECK(message_delivered IS NULL OR message_delivered IN (0,1)),\n cause_position INTEGER CHECK(cause_position IS NULL OR cause_position>0),\n applied_at INTEGER NOT NULL DEFAULT 0 CHECK(applied_at>=0),\n outcome TEXT CHECK(outcome IS NULL OR (length(CAST(outcome AS BLOB)) BETWEEN 4 AND 7 AND outcome IN ('applied','gone'))),\n CHECK(target_ref<>source_ref),\n CHECK((kind='stop')=(source_id IS NULL)),\n CHECK((kind='stop')=(cause_position IS NOT NULL)),\n CHECK(kind<>'stop' OR (position IS NULL AND message_delivered IS NULL)),\n CHECK((applied_at=0)=(outcome IS NULL))\n) STRICT",
        "ALTER TABLE session_inbox ADD COLUMN created_at INTEGER",
        "ALTER TABLE session_inbox ADD COLUMN updated_at INTEGER",
        "ALTER TABLE session_inbox ADD COLUMN frame_content_id INTEGER REFERENCES content(content_id) CHECK(frame_content_id IS NULL OR frame_content_id>0)",
        "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,cause_position,applied_at,outcome,created_at,updated_at,frame_content_id) SELECT inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,cause_position,applied_at,outcome,created_at,updated_at,frame_content_id FROM inbox_with_origin",
        "DROP TABLE inbox_with_origin",
        "CREATE UNIQUE INDEX session_inbox_source ON session_inbox(target_ref,kind,source_id)",
        "CREATE INDEX session_inbox_open ON session_inbox(applied_at,kind,target_ref,inbox_id)",
        "CREATE INDEX session_inbox_feed ON session_inbox(target_ref,position)",
        "CREATE INDEX session_inbox_created_at ON session_inbox(created_at)",
        "CREATE INDEX session_inbox_updated_at ON session_inbox(updated_at)",
    },
    .mysql = &.{
        "SET @rui_inbox_fk=(SELECT CONSTRAINT_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='session_inbox' AND COLUMN_NAME='source_ref' AND REFERENCED_TABLE_NAME='session')",
        "SET @rui_inbox_ddl=IF(@rui_inbox_fk IS NULL,'DO 0',CONCAT('ALTER TABLE session_inbox DROP FOREIGN KEY `',REPLACE(@rui_inbox_fk,'`','``'),'`'))",
        "PREPARE rui_inbox FROM @rui_inbox_ddl",
        "EXECUTE rui_inbox",
        "DEALLOCATE PREPARE rui_inbox",
    },
};

const switch_step: Step = .{
    .sqlite = conversion.sqlite ++ release_source.sqlite ++ pendingIndexes(false),
    .mysql = release_source.mysql ++ pendingIndexes(true) ++ &[_][:0]const u8{"START TRANSACTION"} ++ conversion.mysql ++ &[_][:0]const u8{"COMMIT"},
};

fn pendingIndexes(comptime mysql: bool) []const [:0]const u8 {
    const flag = if (mysql) "TINYINT" else "INTEGER CHECK(delivered IS NULL OR delivered IN (0,1))";
    return &.{
        "ALTER TABLE session_mail ADD COLUMN delivered " ++ flag,
        "ALTER TABLE pending_child_result ADD COLUMN delivered " ++ flag,
        "DROP INDEX session_mail_target" ++ (if (mysql) " ON session_mail" else ""),
        "DROP INDEX pending_child_result_order" ++ (if (mysql) " ON pending_child_result" else ""),
        "CREATE INDEX session_mail_target ON session_mail(delivered,target_ref,sender_ref,outbox_id)",
        "CREATE INDEX pending_child_result_order ON pending_child_result(delivered,target_ref,target_birth,order_id)",
    };
}

test "mail upgrade rehearsal matches every format 176 statement" {
    const std = @import("std");
    const migrations = @import("migrations.zig");
    const step = migrations.steps[175 - migrations.baseline];
    try std.testing.expectEqualDeep(switch_step, step);
}
