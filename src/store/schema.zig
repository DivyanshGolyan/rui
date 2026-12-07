const std = @import("std");
const session_id = @import("../session_id.zig");
const store_path = @import("../store_path.zig");
const validStoreId = @import("../store_id.zig").valid;
const tool_name = @import("../tool_name.zig");
const Bounded = @import("../bounded.zig").Bounded;
const rsql = @import("rsql.zig");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;
const corpus = @import("corpus_schema.zig");

pub const application_id: u32 = 0x4c544631;
pub const schema_version: u32 = 112;

pub const IdentityMismatch = struct {
    saved_selector: Bounded(store_path.max_bytes) = .{},
};

pub const bootstrap_digests = [_]struct { schema_version: u32, digest: u64 }{
    .{ .schema_version = 45, .digest = 0xcc384bb0b78d3949 },
    .{ .schema_version = 46, .digest = 0xf3129842e4a7d447 },
    .{ .schema_version = 47, .digest = 0x51267b57c44099bc },
    .{ .schema_version = 48, .digest = 0xc82dff5ecb5926eb },
    .{ .schema_version = 49, .digest = 0x7308286ccc227397 },
    .{ .schema_version = 50, .digest = 0x5d687971ecde9643 },
    .{ .schema_version = 51, .digest = 0x645a2e73aee4e799 },
    .{ .schema_version = 52, .digest = 0xa0ecf02ad8b7ca02 },
    .{ .schema_version = 53, .digest = 0x80e0a8d969288327 },
    .{ .schema_version = 54, .digest = 0xae916e0373329df9 },
    .{ .schema_version = 55, .digest = 0x4acf921dca365b6e },
    .{ .schema_version = 56, .digest = 0xbdf9ac7b6016b1da },
    .{ .schema_version = 57, .digest = 0x75359f28a14f23a9 },
    .{ .schema_version = 58, .digest = 0x4cd0a6b38d4904ed },
    .{ .schema_version = 59, .digest = 0xa3ebc37622ed945b },
    .{ .schema_version = 60, .digest = 0x6b696b3423202987 },
    .{ .schema_version = 61, .digest = 0xec460e03aa080495 },
    .{ .schema_version = 62, .digest = 0x3d68029b9bcbfdd0 },
    .{ .schema_version = 63, .digest = 0x7a09d94b6ba24eea },
    .{ .schema_version = 64, .digest = 0xba89834313d6181f },
    .{ .schema_version = 65, .digest = 0x78987c40a911dee5 },
    .{ .schema_version = 66, .digest = 0x7eb536169708902e },
    .{ .schema_version = 67, .digest = 0xfe425e8cc64247f5 },
    .{ .schema_version = 68, .digest = 0x7bec7f8f004abc7c },
    .{ .schema_version = 69, .digest = 0x8db67f4a14f18a37 },
    .{ .schema_version = 70, .digest = 0xb60d036b364ad267 },
    .{ .schema_version = 71, .digest = 0xa61e85ed49f9fa8b },
    .{ .schema_version = 72, .digest = 0x93ee71c21e7438ab },
    .{ .schema_version = 73, .digest = 0x515b60c7f5df332d },
    .{ .schema_version = 74, .digest = 0xda8e267adbfcef45 },
    .{ .schema_version = 75, .digest = 0xcea5bf4db0d3978d },
    .{ .schema_version = 76, .digest = 0x0d2cb1706af6379c },
    .{ .schema_version = 77, .digest = 0x180d1a249b979d56 },
    .{ .schema_version = 78, .digest = 0xa3f9fee49afacee2 },
    .{ .schema_version = 79, .digest = 0x73f89feb47e61ded },
    .{ .schema_version = 80, .digest = 0xa19f085a8611c762 },
    .{ .schema_version = 81, .digest = 0x3fc38cd4bb9b66b9 },
    .{ .schema_version = 82, .digest = 0x367836567791809e },
    .{ .schema_version = 83, .digest = 0x235fc8eca5e9f4b9 },
    .{ .schema_version = 84, .digest = 0xdc2ba87b89266567 },
    .{ .schema_version = 85, .digest = 0x7ad844b9681bc98f },
    .{ .schema_version = 86, .digest = 0xde398910d1c953d0 },
    .{ .schema_version = 87, .digest = 0xfdfca84e02a0bdcb },
    .{ .schema_version = 88, .digest = 0xce11ec9515c499fb },
    .{ .schema_version = 89, .digest = 0xe163228a5eb523f7 },
    .{ .schema_version = 90, .digest = 0x2f2d94715f2d01bc },
    .{ .schema_version = 91, .digest = 0xc92515d104a290dd },
    .{ .schema_version = 92, .digest = 0xdbe10b74e562edbd },
    .{ .schema_version = 93, .digest = 0x0028c239ba46341d },
    .{ .schema_version = 94, .digest = 0x9803d541a1a4945e },
    .{ .schema_version = 95, .digest = 0x09bff41030bad2a0 },
    .{ .schema_version = 96, .digest = 0x3c118fb5fc591e54 },
    .{ .schema_version = 97, .digest = 0x3a4f2e911f30dd94 },
    .{ .schema_version = 98, .digest = 0x33aaf4fc84c93236 },
    .{ .schema_version = 99, .digest = 0x4fa780a816aec326 },
    .{ .schema_version = 100, .digest = 0x32472df44c110cb6 },
    .{ .schema_version = 101, .digest = 0xeec149791a5faa17 },
    .{ .schema_version = 102, .digest = 0xc54a184b57e67475 },
    .{ .schema_version = 103, .digest = 0xc4f776e770b8e96e },
    .{ .schema_version = 104, .digest = 0x232cede0e4d3ed62 },
    .{ .schema_version = 105, .digest = 0x6bece6b59c54fab7 },
    .{ .schema_version = 106, .digest = 0xedd90e77fb62441f },
    .{ .schema_version = 107, .digest = 0x8d90591c001a2806 },
    .{ .schema_version = 108, .digest = 0xa93a962fd6f2c6ba },
    .{ .schema_version = 109, .digest = 0x5f4f0399a629e0e0 },
    .{ .schema_version = 110, .digest = 0x8526911bb90b95f5 },
    .{ .schema_version = 111, .digest = 0x6a39c9735ee76e15 },
    .{ .schema_version = 112, .digest = 0x270e3c6fbc009c38 },
};
comptime {
    for (bootstrap_digests[1..], bootstrap_digests[0 .. bootstrap_digests.len - 1]) |row, previous| {
        if (row.schema_version <= previous.schema_version) @compileError("bootstrap_digests: versions must ascend");
    }
    const current = bootstrap_digests[bootstrap_digests.len - 1];
    if (current.schema_version != schema_version) @compileError(std.fmt.comptimePrint(
        "bootstrap_digests: append .{{ .schema_version = {d}, .digest = 0x{x:0>16} }}",
        .{ schema_version, digest() },
    ));
    if (current.digest != digest()) @compileError(std.fmt.comptimePrint(
        "the Store's bootstrap changed: the new format's digest is 0x{x:0>16}; append a version and step instead of changing main's rows (D226)",
        .{digest()},
    ));
}

pub const migration_baseline: u32 = 51;

pub const Migration = struct {
    from: u32,
    sqlite: []const [:0]const u8,
    mysql: []const [:0]const u8,
};

pub const migrations = [_]Migration{
    .{
        .from = 51,
        .sqlite = &.{
            "ALTER TABLE tool_record RENAME TO tool_record_51",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_record_id>0),\n name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 64 AND (name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(name)=length(CAST(name AS BLOB)))),\n owner TEXT NOT NULL CHECK((owner='rui' OR owner='provider' OR owner='mcp')),\n server TEXT NOT NULL CHECK(length(CAST(server AS BLOB))<=64 AND (server NOT GLOB '*[^A-Za-z0-9_-]*' AND length(server)=length(CAST(server AS BLOB))) AND (owner='mcp' AND length(CAST(server AS BLOB))>0 OR owner<>'mcp' AND length(CAST(server AS BLOB))=0)),\n description_content_id INTEGER NOT NULL REFERENCES content(content_id),\n input_schema_content_id INTEGER NOT NULL REFERENCES content(content_id),\n UNIQUE(name,owner,server,description_content_id,input_schema_content_id)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,owner,server,description_content_id,input_schema_content_id) SELECT tool_record_id,name,owner,'',description_content_id,input_schema_content_id FROM tool_record_51",
            "DROP TABLE tool_record_51",
            "ALTER TABLE tool_set RENAME TO tool_set_51",
            "CREATE TABLE tool_set(\n tool_set_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_set_id>0),\n digest BLOB NOT NULL UNIQUE CHECK(length(digest)=32),\n member_count INTEGER NOT NULL CHECK(member_count BETWEEN 0 AND 1024)\n) STRICT",
            "INSERT INTO tool_set(tool_set_id,digest,member_count) SELECT tool_set_id,digest,member_count FROM tool_set_51",
            "DROP TABLE tool_set_51",
            "CREATE TABLE host_catalog(\n slot INTEGER PRIMARY KEY NOT NULL CHECK(slot=1),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id)\n) STRICT",
        },
        .mysql = &.{
            "ALTER TABLE tool_record ADD COLUMN server VARCHAR(64) NOT NULL DEFAULT '' AFTER owner",
            "ALTER TABLE tool_record ALTER COLUMN server DROP DEFAULT",
            "ALTER TABLE tool_record DROP INDEX name, ADD UNIQUE(name,owner,server,description_content_id,input_schema_content_id)",
            "ALTER TABLE tool_record DROP CHECK tool_record_chk_3, ADD CHECK((owner='rui' OR owner='provider' OR owner='mcp')), ADD CHECK(OCTET_LENGTH(server)<=64 AND (NOT REGEXP_LIKE(server,'[^A-Za-z0-9_-]','c')) AND (owner='mcp' AND OCTET_LENGTH(server)>0 OR owner<>'mcp' AND OCTET_LENGTH(server)=0))",
            "ALTER TABLE tool_set DROP CHECK tool_set_chk_3, ADD CHECK(member_count BETWEEN 0 AND 1024)",
            "CREATE TABLE host_catalog(\n slot BIGINT NOT NULL,\n tool_set_id BIGINT NOT NULL,\n PRIMARY KEY(slot),\n FOREIGN KEY(tool_set_id) REFERENCES tool_set(tool_set_id),\n CHECK(slot=1)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 52,
        .sqlite = &.{
            "ALTER TABLE session RENAME TO session_before_53",
            "CREATE TABLE session(\n session_ref TEXT PRIMARY KEY NOT NULL CHECK(length(CAST(session_ref AS BLOB))=6 AND (session_ref NOT GLOB '*[^0123456789abcdefghjkmnpqrstvwxyz]*' AND length(session_ref)=length(CAST(session_ref AS BLOB)))),\n workspace TEXT NOT NULL CHECK(length(CAST(workspace AS BLOB)) BETWEEN 1 AND 4096),\n provider TEXT NOT NULL CHECK(length(CAST(provider AS BLOB)) BETWEEN 1 AND 16 AND provider GLOB '[a-z]*' AND (provider NOT GLOB '*[^a-z0-9_-]*' AND length(provider)=length(CAST(provider AS BLOB)))),\n codec TEXT NOT NULL CHECK(length(CAST(codec AS BLOB)) BETWEEN 3 AND 40),\n codec_options BLOB CHECK(codec_options IS NULL OR length(codec_options) BETWEEN 1 AND 512),\n prefix_seal BLOB CHECK(prefix_seal IS NULL OR length(prefix_seal)=56),\n model TEXT NOT NULL CHECK(length(CAST(model AS BLOB)) BETWEEN 1 AND 256),\n instructions_content_id INTEGER NOT NULL REFERENCES content(content_id),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n permission_mode INTEGER NOT NULL CHECK(permission_mode BETWEEN 0 AND 1),\n output_schema_content_id INTEGER REFERENCES content(content_id),\n revision INTEGER NOT NULL CHECK(revision>0),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER CHECK(output_reservation IS NULL OR output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n label TEXT CHECK(label IS NULL OR length(CAST(label AS BLOB)) BETWEEN 1 AND 100),\n created_at INTEGER NOT NULL CHECK(created_at>0),\n next_position INTEGER NOT NULL CHECK(next_position>0),\n created_seq INTEGER NOT NULL UNIQUE CHECK(created_seq>0),\n workspace_digest BLOB NOT NULL CHECK(length(workspace_digest)=32),\n workspace_key INTEGER NOT NULL,\n parent_ref TEXT REFERENCES session(session_ref),\n CHECK(workspace_key>0 AND workspace_key<=created_seq),\n CHECK(parent_ref IS NULL OR parent_ref<>session_ref)\n) STRICT",
            "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key) SELECT session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key FROM session_before_53",
            "DROP TABLE session_before_53",
            "CREATE INDEX session_workspace_list ON session(workspace_digest,created_seq)",
        },
        .mysql = &.{
            "ALTER TABLE session ADD COLUMN parent_ref VARCHAR(6),ADD FOREIGN KEY(parent_ref) REFERENCES session(session_ref),ADD CHECK(parent_ref IS NULL OR parent_ref<>session_ref)",
        },
    },
    .{
        .from = 53,
        .sqlite = &.{
            "CREATE TABLE session_stop_owed(\n child_ref TEXT NOT NULL REFERENCES session(session_ref),\n cause_ref TEXT NOT NULL REFERENCES session(session_ref),\n cause_position INTEGER NOT NULL CHECK(cause_position>0),\n settled INTEGER NOT NULL CHECK(settled BETWEEN 0 AND 1),\n PRIMARY KEY(child_ref,cause_ref,cause_position)\n) STRICT, WITHOUT ROWID",
            "CREATE INDEX session_stop_open ON session_stop_owed(settled,child_ref)",
            "ALTER TABLE session RENAME TO session_before_54",
            "CREATE TABLE session(\n session_ref TEXT PRIMARY KEY NOT NULL CHECK(length(CAST(session_ref AS BLOB))=6 AND (session_ref NOT GLOB '*[^0123456789abcdefghjkmnpqrstvwxyz]*' AND length(session_ref)=length(CAST(session_ref AS BLOB)))),\n workspace TEXT NOT NULL CHECK(length(CAST(workspace AS BLOB)) BETWEEN 1 AND 4096),\n provider TEXT NOT NULL CHECK(length(CAST(provider AS BLOB)) BETWEEN 1 AND 16 AND provider GLOB '[a-z]*' AND (provider NOT GLOB '*[^a-z0-9_-]*' AND length(provider)=length(CAST(provider AS BLOB)))),\n codec TEXT NOT NULL CHECK(length(CAST(codec AS BLOB)) BETWEEN 3 AND 40),\n codec_options BLOB CHECK(codec_options IS NULL OR length(codec_options) BETWEEN 1 AND 512),\n prefix_seal BLOB CHECK(prefix_seal IS NULL OR length(prefix_seal)=56),\n model TEXT NOT NULL CHECK(length(CAST(model AS BLOB)) BETWEEN 1 AND 256),\n instructions_content_id INTEGER NOT NULL REFERENCES content(content_id),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n loaded_tool_set_id INTEGER REFERENCES tool_set(tool_set_id),\n permission_mode INTEGER NOT NULL CHECK(permission_mode BETWEEN 0 AND 1),\n output_schema_content_id INTEGER REFERENCES content(content_id),\n revision INTEGER NOT NULL CHECK(revision>0),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER CHECK(output_reservation IS NULL OR output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n label TEXT CHECK(label IS NULL OR length(CAST(label AS BLOB)) BETWEEN 1 AND 100),\n created_at INTEGER NOT NULL CHECK(created_at>0),\n next_position INTEGER NOT NULL CHECK(next_position>0),\n created_seq INTEGER NOT NULL UNIQUE CHECK(created_seq>0),\n workspace_digest BLOB NOT NULL CHECK(length(workspace_digest)=32),\n workspace_key INTEGER NOT NULL,\n parent_ref TEXT REFERENCES session(session_ref),\n CHECK(workspace_key>0 AND workspace_key<=created_seq),\n CHECK(parent_ref IS NULL OR parent_ref<>session_ref)\n) STRICT",
            "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) SELECT session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref FROM session_before_54",
            "DROP TABLE session_before_54",
            "CREATE INDEX session_workspace_list ON session(workspace_digest,created_seq)",
            "CREATE INDEX session_parent ON session(parent_ref) WHERE parent_ref IS NOT NULL",
            "ALTER TABLE session_revision RENAME TO session_revision_before_54",
            "CREATE TABLE session_revision(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n revision INTEGER NOT NULL CHECK(revision>0),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n workspace TEXT NOT NULL,\n provider TEXT NOT NULL CHECK(length(CAST(provider AS BLOB)) BETWEEN 1 AND 16 AND provider GLOB '[a-z]*' AND (provider NOT GLOB '*[^a-z0-9_-]*' AND length(provider)=length(CAST(provider AS BLOB)))),\n model TEXT NOT NULL,\n instructions_content_id INTEGER NOT NULL REFERENCES content(content_id),\n instructions_updated INTEGER NOT NULL CHECK(instructions_updated IN (0,1)),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n loaded_tool_set_id INTEGER REFERENCES tool_set(tool_set_id),\n permission_mode INTEGER NOT NULL CHECK(permission_mode BETWEEN 0 AND 1),\n output_schema_content_id INTEGER REFERENCES content(content_id),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER CHECK(output_reservation IS NULL OR output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n label TEXT CHECK(label IS NULL OR length(CAST(label AS BLOB)) BETWEEN 1 AND 100),\n PRIMARY KEY(session_ref,revision)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label) SELECT session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label FROM session_revision_before_54",
            "DROP TABLE session_revision_before_54",
            "CREATE INDEX session_revision_instructions ON session_revision(session_ref,instructions_content_id)",
            "CREATE INDEX session_revision_output_schema ON session_revision(session_ref,output_schema_content_id)",
            "ALTER TABLE session_change RENAME TO session_change_before_54",
            "CREATE TABLE session_change(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n position INTEGER NOT NULL CHECK(position>0),\n ordinal INTEGER NOT NULL CHECK(ordinal>=0),\n revision INTEGER NOT NULL CHECK(revision>1),\n field TEXT NOT NULL CHECK((field='provider' OR field='model' OR field='instructions' OR field='tools' OR field='loaded_tools' OR field='permission_mode' OR field='output_schema' OR field='compaction_trigger' OR field='output_reservation' OR field='reasoning_effort' OR field='label')),\n changed_at INTEGER NOT NULL CHECK(changed_at>0),\n PRIMARY KEY(session_ref,position,ordinal),\n UNIQUE(session_ref,revision,field),\n FOREIGN KEY(session_ref,revision) REFERENCES session_revision(session_ref,revision)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at) SELECT session_ref,position,ordinal,revision,field,changed_at FROM session_change_before_54",
            "DROP TABLE session_change_before_54",
            "ALTER TABLE store_meta RENAME TO store_meta_before_54",
            "CREATE TABLE store_meta(\n meta_key TEXT PRIMARY KEY NOT NULL CHECK((meta_key='wire_version' OR meta_key='store_selector' OR meta_key='format' OR meta_key='store_id')),\n meta_value TEXT NOT NULL\n) STRICT",
            "INSERT INTO store_meta(meta_key,meta_value) SELECT meta_key,meta_value FROM store_meta_before_54",
            "DROP TABLE store_meta_before_54",
            "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_id',lower(hex(randomblob(16))))",
            "CREATE TABLE session_ending_owed(\n turn_id INTEGER PRIMARY KEY NOT NULL REFERENCES turn(turn_id) CHECK(turn_id>0),\n delivered INTEGER NOT NULL CHECK(delivered BETWEEN 0 AND 1)\n) STRICT, WITHOUT ROWID",
            "CREATE INDEX session_ending_open ON session_ending_owed(delivered,turn_id)",
            "CREATE TABLE session_forward(\n forward_id INTEGER PRIMARY KEY NOT NULL CHECK(forward_id>0),\n target_ref TEXT NOT NULL REFERENCES session(session_ref),\n child_ref TEXT NOT NULL REFERENCES session(session_ref),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 2),\n source_id INTEGER NOT NULL CHECK(source_id>0),\n position INTEGER CHECK(position IS NULL OR position>0),\n ordinal INTEGER NOT NULL CHECK(ordinal=0),\n delivered_at INTEGER CHECK(delivered_at IS NULL OR delivered_at>0),\n UNIQUE(target_ref,kind,source_id),\n CHECK((position IS NULL)=(delivered_at IS NULL)),\n CHECK(target_ref<>child_ref)\n) STRICT",
            "CREATE INDEX session_forward_open ON session_forward(forward_id) WHERE position IS NULL",
            "CREATE INDEX session_forward_feed ON session_forward(target_ref,position)",
        },
        .mysql = &.{
            "CREATE TABLE session_stop_owed(\n child_ref VARCHAR(6) NOT NULL,\n cause_ref VARCHAR(6) NOT NULL,\n cause_position BIGINT NOT NULL,\n settled BIGINT NOT NULL,\n PRIMARY KEY(child_ref,cause_ref,cause_position),\n FOREIGN KEY(child_ref) REFERENCES session(session_ref),\n FOREIGN KEY(cause_ref) REFERENCES session(session_ref),\n CHECK(cause_position>0),\n CHECK(settled BETWEEN 0 AND 1)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE INDEX session_stop_open ON session_stop_owed(settled,child_ref)",
            "CREATE INDEX session_parent ON session(parent_ref)",
            "ALTER TABLE session ADD COLUMN loaded_tool_set_id BIGINT AFTER tool_set_id,ADD FOREIGN KEY(loaded_tool_set_id) REFERENCES tool_set(tool_set_id)",
            "ALTER TABLE session_revision ADD COLUMN loaded_tool_set_id BIGINT AFTER tool_set_id,ADD FOREIGN KEY(loaded_tool_set_id) REFERENCES tool_set(tool_set_id)",
            "ALTER TABLE session_change DROP CHECK session_change_chk_4,ADD CHECK((field='provider' OR field='model' OR field='instructions' OR field='tools' OR field='loaded_tools' OR field='permission_mode' OR field='output_schema' OR field='compaction_trigger' OR field='output_reservation' OR field='reasoning_effort' OR field='label'))",
            "ALTER TABLE store_meta DROP CHECK store_meta_chk_1, ADD CHECK((meta_key='wire_version' OR meta_key='store_selector' OR meta_key='format' OR meta_key='store_id'))",
            "CREATE TABLE store_owner(\n owner_key BIGINT NOT NULL,\n epoch BIGINT NOT NULL,\n commit_seq BIGINT NOT NULL,\n PRIMARY KEY(owner_key),\n CHECK(owner_key=1),\n CHECK(epoch>=0),\n CHECK(commit_seq>=0)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE TABLE content_chunk(\n content_id BIGINT NOT NULL,\n chunk_index BIGINT NOT NULL,\n bytes LONGBLOB NOT NULL,\n PRIMARY KEY(content_id,chunk_index),\n FOREIGN KEY(content_id) REFERENCES content(content_id),\n CHECK(chunk_index>=0),\n CHECK(length(bytes) BETWEEN 1 AND 131072)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO content_chunk(content_id,chunk_index,bytes) WITH digit(d) AS (SELECT 0 UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9), chunk(i) AS (SELECT a.d+10*b.d+100*c.d+1000*e.d FROM digit a CROSS JOIN digit b CROSS JOIN digit c CROSS JOIN digit e) SELECT content.content_id,chunk.i,SUBSTRING(content.payload,chunk.i*131072+1,131072) FROM content JOIN chunk ON chunk.i*131072<content.byte_length",
            "ALTER TABLE content DROP CHECK content_chk_4, DROP COLUMN payload",
            "ALTER TABLE message_admission ADD COLUMN message_admission_pending_lead BIGINT GENERATED ALWAYS AS (CASE WHEN turn_id IS NULL THEN admission_id END) STORED, ADD COLUMN message_admission_session_pending_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN turn_id IS NULL THEN session_ref END) STORED, ADD COLUMN message_admission_person_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN sender_session_ref IS NULL THEN session_ref END) STORED, ADD COLUMN message_admission_unpositioned_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN admission_position IS NULL THEN session_ref END) STORED, DROP INDEX message_admission_pending, ADD INDEX message_admission_pending(message_admission_pending_lead,session_ref), DROP INDEX message_admission_session_pending, ADD INDEX message_admission_session_pending(message_admission_session_pending_lead,admission_id), DROP INDEX message_admission_person, ADD INDEX message_admission_person(message_admission_person_lead,admission_position), DROP INDEX message_admission_unpositioned, ADD INDEX message_admission_unpositioned(message_admission_unpositioned_lead)",
            "ALTER TABLE turn ADD COLUMN turn_tool_continuation_lead BIGINT GENERATED ALWAYS AS (CASE WHEN outcome_code IS NULL AND continuation_operation_id=operation_id THEN operation_id END) STORED, ADD COLUMN turn_unpositioned_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN (outcome_code IS NULL)!=(outcome_position IS NULL) THEN session_ref END) STORED, DROP INDEX turn_tool_continuation, ADD INDEX turn_tool_continuation(turn_tool_continuation_lead), DROP INDEX turn_unpositioned, ADD INDEX turn_unpositioned(turn_unpositioned_lead)",
            "ALTER TABLE session_stop ADD COLUMN session_stop_unpositioned_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN position IS NULL THEN session_ref END) STORED, DROP INDEX session_stop_unpositioned, ADD INDEX session_stop_unpositioned(session_stop_unpositioned_lead)",
            "ALTER TABLE model_operation ADD COLUMN model_operation_retry_due_lead BIGINT GENERATED ALWAYS AS (CASE WHEN resolution_code IS NULL AND attempt_ordinal<4 THEN retry_due_at_ms END) STORED, ADD COLUMN model_operation_retry_exhausted_lead BIGINT GENERATED ALWAYS AS (CASE WHEN resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=4 THEN operation_id END) STORED, ADD COLUMN model_operation_context_history_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN (resolution_code='answer' OR resolution_code='compacted' OR resolution_code='tool_proposals') THEN session_ref END) STORED, ADD COLUMN model_operation_compaction_bases_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN purpose=1 AND resolution_code='compacted' THEN session_ref END) STORED, DROP INDEX model_operation_retry_due, ADD INDEX model_operation_retry_due(model_operation_retry_due_lead,operation_id), DROP INDEX model_operation_retry_exhausted, ADD INDEX model_operation_retry_exhausted(model_operation_retry_exhausted_lead), DROP INDEX model_operation_context_history, ADD INDEX model_operation_context_history(model_operation_context_history_lead,admission_position), DROP INDEX model_operation_compaction_bases, ADD INDEX model_operation_compaction_bases(model_operation_compaction_bases_lead,admission_position)",
            "ALTER TABLE model_output_item ADD COLUMN model_output_call_history_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN item_kind=3 THEN session_ref END) STORED, ADD COLUMN model_output_hosted_history_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN item_kind=5 THEN session_ref END) STORED, ADD COLUMN model_output_compaction_history_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN item_kind=4 THEN session_ref END) STORED, ADD COLUMN model_output_compaction_anchor_lead BIGINT GENERATED ALWAYS AS (CASE WHEN item_kind=4 THEN operation_id END) STORED, DROP INDEX model_output_call_history, ADD INDEX model_output_call_history(model_output_call_history_lead,session_position), DROP INDEX model_output_hosted_history, ADD INDEX model_output_hosted_history(model_output_hosted_history_lead,session_position), DROP INDEX model_output_compaction_history, ADD INDEX model_output_compaction_history(model_output_compaction_history_lead,session_position), DROP INDEX model_output_compaction_anchor, ADD INDEX model_output_compaction_anchor(model_output_compaction_anchor_lead,item_ordinal)",
            "ALTER TABLE model_tool_call ADD COLUMN model_tool_call_session_results_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN acceptance_position IS NOT NULL THEN session_ref END) STORED, ADD COLUMN model_tool_call_acceptance_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN acceptance_position IS NOT NULL THEN session_ref END) STORED, DROP INDEX model_tool_call_session_results, ADD INDEX model_tool_call_session_results(model_tool_call_session_results_lead,operation_id,acceptance_position), DROP INDEX model_tool_call_acceptance, ADD INDEX model_tool_call_acceptance(model_tool_call_acceptance_lead,acceptance_position)",
            "ALTER TABLE action_operation ADD COLUMN action_operation_session_results_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN acceptance_position IS NOT NULL THEN session_ref END) STORED, ADD COLUMN action_operation_approval_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN approval_position IS NOT NULL THEN session_ref END) STORED, ADD COLUMN action_operation_executable_lead BIGINT GENERATED ALWAYS AS (CASE WHEN authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0 THEN action_id END) STORED, ADD COLUMN action_operation_unresolved_attempt_lead BIGINT GENERATED ALWAYS AS (CASE WHEN resolution_code IS NULL AND attempt_ordinal=1 THEN action_id END) STORED, DROP INDEX action_operation_session_results, ADD INDEX action_operation_session_results(action_operation_session_results_lead,parent_operation_id,acceptance_position), DROP INDEX action_operation_approval, ADD INDEX action_operation_approval(action_operation_approval_lead,approval_position), DROP INDEX action_operation_executable, ADD INDEX action_operation_executable(action_operation_executable_lead), DROP INDEX action_operation_unresolved_attempt, ADD INDEX action_operation_unresolved_attempt(action_operation_unresolved_attempt_lead)",
            "ALTER TABLE session ADD COLUMN session_parent_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN parent_ref IS NOT NULL THEN parent_ref END) STORED, ADD INDEX parent_ref(parent_ref)",
            "ALTER TABLE session DROP INDEX session_parent, ADD INDEX session_parent(session_parent_lead)",
            "CREATE TABLE session_ending_owed(\n turn_id BIGINT NOT NULL,\n delivered BIGINT NOT NULL,\n PRIMARY KEY(turn_id),\n FOREIGN KEY(turn_id) REFERENCES turn(turn_id),\n CHECK(turn_id>0),\n CHECK(delivered BETWEEN 0 AND 1)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE INDEX session_ending_open ON session_ending_owed(delivered,turn_id)",
            "CREATE TABLE session_forward(\n forward_id BIGINT NOT NULL,\n target_ref VARCHAR(6) NOT NULL,\n child_ref VARCHAR(6) NOT NULL,\n kind BIGINT NOT NULL,\n source_id BIGINT NOT NULL,\n position BIGINT,\n ordinal BIGINT NOT NULL,\n delivered_at BIGINT,\n session_forward_open_lead BIGINT GENERATED ALWAYS AS (CASE WHEN position IS NULL THEN forward_id END) STORED,\n PRIMARY KEY(forward_id),\n UNIQUE(target_ref,kind,source_id),\n FOREIGN KEY(target_ref) REFERENCES session(session_ref),\n FOREIGN KEY(child_ref) REFERENCES session(session_ref),\n CHECK(forward_id>0),\n CHECK(kind BETWEEN 1 AND 2),\n CHECK(source_id>0),\n CHECK(position IS NULL OR position>0),\n CHECK(ordinal=0),\n CHECK(delivered_at IS NULL OR delivered_at>0),\n CHECK((position IS NULL)=(delivered_at IS NULL)),\n CHECK(target_ref<>child_ref)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE INDEX session_forward_open ON session_forward(session_forward_open_lead)",
            "CREATE INDEX session_forward_feed ON session_forward(target_ref,position)",
        },
    },
    .{
        .from = 54,
        .sqlite = &.{
            "CREATE TABLE model_fact(\n model_id TEXT PRIMARY KEY NOT NULL CHECK(length(CAST(model_id AS BLOB)) BETWEEN 1 AND 256),\n context_window INTEGER,\n efforts INTEGER NOT NULL CHECK(efforts BETWEEN 0 AND 63),\n openai_listed INTEGER NOT NULL CHECK(openai_listed IN (0,1)),\n generation INTEGER NOT NULL\n) STRICT",
            "CREATE TABLE model_catalog_source(\n slot INTEGER PRIMARY KEY NOT NULL CHECK(slot=1),\n etag TEXT CHECK(etag IS NULL OR length(CAST(etag AS BLOB))<=512),\n generation INTEGER NOT NULL,\n fetched_at INTEGER NOT NULL\n) STRICT",
        },
        .mysql = &.{
            "CREATE TABLE model_fact(\n model_id VARCHAR(256) NOT NULL,\n context_window BIGINT,\n efforts BIGINT NOT NULL,\n openai_listed TINYINT NOT NULL,\n generation BIGINT NOT NULL,\n PRIMARY KEY(model_id),\n CHECK(OCTET_LENGTH(model_id) BETWEEN 1 AND 256),\n CHECK(efforts BETWEEN 0 AND 63),\n CHECK(openai_listed IN (0,1))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE TABLE model_catalog_source(\n slot BIGINT NOT NULL,\n etag TEXT,\n generation BIGINT NOT NULL,\n fetched_at BIGINT NOT NULL,\n PRIMARY KEY(slot),\n CHECK(slot=1),\n CHECK(etag IS NULL OR OCTET_LENGTH(etag)<=512)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 55,
        .sqlite = &.{
            "CREATE INDEX action_operation_indeterminate ON action_operation(session_ref,parent_operation_id,call_ordinal) WHERE resolution_code='indeterminate'",
            "UPDATE store_meta SET meta_value='9' WHERE meta_key='wire_version' AND meta_value='8'",
        },
        .mysql = &.{
            "ALTER TABLE action_operation ADD COLUMN action_operation_indeterminate_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN resolution_code='indeterminate' THEN session_ref END) STORED, ADD INDEX action_operation_indeterminate(action_operation_indeterminate_lead,parent_operation_id,call_ordinal)",
            "UPDATE store_meta SET meta_value='9' WHERE meta_key='wire_version' AND meta_value='8'",
        },
    },
    .{
        .from = 56,
        .sqlite = &.{
            "ALTER TABLE core_command RENAME TO core_command_before_57",
            "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 6),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0)\n) STRICT",
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command_before_57",
            "DROP TABLE core_command_before_57",
            "CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)",
            "ALTER TABLE session_stop RENAME TO session_stop_before_57",
            "CREATE TABLE session_stop(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n selected_turn_id INTEGER REFERENCES turn(turn_id),\n position INTEGER CHECK(position>0),\n admission_cutoff INTEGER NOT NULL CHECK(admission_cutoff>=0),\n stopped_at INTEGER NOT NULL CHECK(stopped_at>0),\n parent_caused INTEGER NOT NULL DEFAULT 0 CHECK(parent_caused IN (0,1))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,CASE WHEN command_key>='rui.core/stop/' AND command_key<'rui.core/stop0' THEN 1 ELSE 0 END FROM session_stop_before_57",
            "DROP TABLE session_stop_before_57",
            "CREATE INDEX session_stop_exclusion ON session_stop(session_ref,admission_cutoff,position)",
            "CREATE INDEX session_stop_unpositioned ON session_stop(session_ref) WHERE position IS NULL",
            "CREATE INDEX session_stop_position ON session_stop(session_ref,position)",
            "CREATE INDEX session_stop_turn ON session_stop(selected_turn_id)",
            "CREATE TABLE session_archive(\n session_ref TEXT PRIMARY KEY NOT NULL REFERENCES session(session_ref),\n command_key TEXT REFERENCES session_stop(command_key)\n) STRICT, WITHOUT ROWID",
            "CREATE TABLE session_archive_command(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n archived INTEGER NOT NULL CHECK(archived IN (0,1))\n) STRICT, WITHOUT ROWID",
            "ALTER TABLE session_ending_owed RENAME TO session_ending_owed_before_57",
            "CREATE TABLE session_ending_owed(\n turn_id INTEGER PRIMARY KEY NOT NULL REFERENCES turn(turn_id) CHECK(turn_id>0),\n delivered INTEGER NOT NULL CHECK(delivered BETWEEN 0 AND 1),\n suppress_message INTEGER NOT NULL DEFAULT 0 CHECK(suppress_message IN (0,1))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_ending_owed(turn_id,delivered,suppress_message) SELECT turn_id,delivered,0 FROM session_ending_owed_before_57",
            "DROP TABLE session_ending_owed_before_57",
            "CREATE INDEX session_ending_open ON session_ending_owed(delivered,turn_id)",
        },
        .mysql = &.{
            "ALTER TABLE core_command DROP CHECK core_command_chk_2, ADD CHECK(kind BETWEEN 1 AND 6)",
            "CREATE TABLE session_archive(\n session_ref VARCHAR(6) NOT NULL,\n command_key VARCHAR(128),\n PRIMARY KEY(session_ref),\n FOREIGN KEY(session_ref) REFERENCES session(session_ref),\n FOREIGN KEY(command_key) REFERENCES session_stop(command_key)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE TABLE session_archive_command(\n command_key VARCHAR(128) NOT NULL,\n archived TINYINT NOT NULL,\n PRIMARY KEY(command_key),\n FOREIGN KEY(command_key) REFERENCES core_command(command_key),\n CHECK(archived IN (0,1))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "ALTER TABLE session_stop ADD COLUMN parent_caused TINYINT NOT NULL DEFAULT 0 AFTER stopped_at, ADD CHECK(parent_caused IN (0,1))",
            "UPDATE session_stop SET parent_caused=1 WHERE command_key>='rui.core/stop/' AND command_key<'rui.core/stop0'",
            "ALTER TABLE session_ending_owed ADD COLUMN suppress_message TINYINT NOT NULL DEFAULT 0, ADD CHECK(suppress_message IN (0,1))",
        },
    },
    .{
        .from = 57,
        .sqlite = &.{
            "UPDATE store_meta SET meta_value='10' WHERE meta_key='wire_version' AND meta_value='9'",
        },
        .mysql = &.{
            "UPDATE store_meta SET meta_value='10' WHERE meta_key='wire_version' AND meta_value='9'",
        },
    },
    .{
        .from = 58,
        .sqlite = &.{
            "CREATE TABLE session_skill_catalog(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n position INTEGER NOT NULL CHECK(position>=0),\n catalog_content_id INTEGER NOT NULL REFERENCES content(content_id),\n PRIMARY KEY(session_ref,position)\n) STRICT, WITHOUT ROWID",
            "ALTER TABLE conversation_entry RENAME TO conversation_entry_58",
            "CREATE TABLE conversation_entry(\n session_ref TEXT NOT NULL,\n entry_ordinal INTEGER NOT NULL CHECK(entry_ordinal>0),\n session_position INTEGER NOT NULL CHECK(session_position>0),\n entry_kind INTEGER NOT NULL CHECK(entry_kind BETWEEN 1 AND 3),\n turn_id INTEGER REFERENCES turn(turn_id),\n source_admission_id INTEGER UNIQUE REFERENCES message_admission(admission_id),\n source_revision INTEGER,\n source_catalog_position INTEGER,\n source_operation_id INTEGER REFERENCES model_operation(operation_id),\n source_item_ordinal INTEGER CHECK(source_item_ordinal IS NULL OR source_item_ordinal>=0),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n recorded_at INTEGER NOT NULL CHECK(recorded_at>0),\n PRIMARY KEY(session_ref,entry_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(session_ref,source_revision),\n UNIQUE(session_ref,source_catalog_position),\n FOREIGN KEY(session_ref,source_revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(session_ref,source_catalog_position) REFERENCES session_skill_catalog(session_ref,position),\n FOREIGN KEY(source_operation_id,source_item_ordinal) REFERENCES model_output_item(operation_id,item_ordinal),\n CHECK((entry_kind=3)=(source_item_ordinal IS NOT NULL)),\n CHECK((turn_id IS NULL)=(source_catalog_position IS NOT NULL)),\n CHECK(source_catalog_position IS NULL OR source_catalog_position=session_position),\n CHECK((entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND source_catalog_position IS NULL) OR (source_revision IS NULL AND source_catalog_position IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NOT NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_operation_id,source_item_ordinal,content_id,recorded_at) SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry_58",
            "DROP TABLE conversation_entry_58",
            "CREATE INDEX conversation_entry_history ON conversation_entry(session_ref,session_position)",
        },
        .mysql = &.{
            "CREATE TABLE session_skill_catalog(\n session_ref VARCHAR(6) NOT NULL,\n position BIGINT NOT NULL,\n catalog_content_id BIGINT NOT NULL,\n PRIMARY KEY(session_ref,position),\n FOREIGN KEY(session_ref) REFERENCES session(session_ref),\n FOREIGN KEY(catalog_content_id) REFERENCES content(content_id),\n CHECK(position>=0)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "ALTER TABLE conversation_entry MODIFY turn_id BIGINT NULL, ADD COLUMN source_catalog_position BIGINT AFTER source_revision, ADD UNIQUE(session_ref,source_catalog_position), ADD FOREIGN KEY(session_ref,source_catalog_position) REFERENCES session_skill_catalog(session_ref,position), DROP CHECK conversation_entry_chk_7, ADD CHECK((turn_id IS NULL)=(source_catalog_position IS NOT NULL)), ADD CHECK(source_catalog_position IS NULL OR source_catalog_position=session_position), ADD CHECK((entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND source_catalog_position IS NULL) OR (source_revision IS NULL AND source_catalog_position IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NOT NULL))",
        },
    },
    .{
        .from = 59,
        .sqlite = &.{
            "CREATE TABLE message_skill(\n admission_id INTEGER NOT NULL REFERENCES message_admission(admission_id),\n position INTEGER NOT NULL CHECK(position>0),\n name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 64 AND (name NOT GLOB '*[^a-z0-9-]*' AND length(name)=length(CAST(name AS BLOB)))),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n PRIMARY KEY(admission_id,position)\n) STRICT, WITHOUT ROWID",
            "ALTER TABLE conversation_entry RENAME TO conversation_entry_59",
            "CREATE TABLE conversation_entry(\n session_ref TEXT NOT NULL,\n entry_ordinal INTEGER NOT NULL CHECK(entry_ordinal>0),\n session_position INTEGER NOT NULL CHECK(session_position>0),\n entry_kind INTEGER NOT NULL CHECK(entry_kind BETWEEN 1 AND 4),\n turn_id INTEGER REFERENCES turn(turn_id),\n source_admission_id INTEGER UNIQUE REFERENCES message_admission(admission_id),\n source_revision INTEGER,\n source_catalog_position INTEGER,\n source_skill_admission_id INTEGER,\n source_skill_position INTEGER,\n source_operation_id INTEGER REFERENCES model_operation(operation_id),\n source_item_ordinal INTEGER CHECK(source_item_ordinal IS NULL OR source_item_ordinal>=0),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n recorded_at INTEGER NOT NULL CHECK(recorded_at>0),\n PRIMARY KEY(session_ref,entry_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(session_ref,source_revision),\n UNIQUE(session_ref,source_catalog_position),\n UNIQUE(source_skill_admission_id,source_skill_position),\n FOREIGN KEY(session_ref,source_revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(session_ref,source_catalog_position) REFERENCES session_skill_catalog(session_ref,position),\n FOREIGN KEY(source_skill_admission_id,source_skill_position) REFERENCES message_skill(admission_id,position),\n FOREIGN KEY(source_operation_id,source_item_ordinal) REFERENCES model_output_item(operation_id,item_ordinal),\n CHECK((entry_kind=3)=(source_item_ordinal IS NOT NULL)),\n CHECK((turn_id IS NULL)=(source_catalog_position IS NOT NULL)),\n CHECK(source_catalog_position IS NULL OR source_catalog_position=session_position),\n CHECK((source_skill_admission_id IS NULL)=(source_skill_position IS NULL)),\n CHECK((entry_kind=4)=(source_skill_position IS NOT NULL)),\n CHECK((entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND source_catalog_position IS NULL) OR (source_revision IS NULL AND source_catalog_position IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NOT NULL) OR (entry_kind=4 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_operation_id,source_item_ordinal,content_id,recorded_at) SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry_59",
            "DROP TABLE conversation_entry_59",
            "CREATE INDEX conversation_entry_history ON conversation_entry(session_ref,session_position)",
            "UPDATE store_meta SET meta_value='11' WHERE meta_key='wire_version' AND meta_value='10'",
        },
        .mysql = &.{
            "CREATE TABLE message_skill(\n admission_id BIGINT NOT NULL,\n position BIGINT NOT NULL,\n name TEXT NOT NULL,\n content_id BIGINT NOT NULL,\n PRIMARY KEY(admission_id,position),\n FOREIGN KEY(admission_id) REFERENCES message_admission(admission_id),\n FOREIGN KEY(content_id) REFERENCES content(content_id),\n CHECK(position>0),\n CHECK(OCTET_LENGTH(name) BETWEEN 1 AND 64 AND (NOT REGEXP_LIKE(name,'[^a-z0-9-]','c')))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE TABLE conversation_entry_60(\n session_ref VARCHAR(6) NOT NULL,\n entry_ordinal BIGINT NOT NULL,\n session_position BIGINT NOT NULL,\n entry_kind BIGINT NOT NULL,\n turn_id BIGINT,\n source_admission_id BIGINT,\n source_revision BIGINT,\n source_catalog_position BIGINT,\n source_skill_admission_id BIGINT,\n source_skill_position BIGINT,\n source_operation_id BIGINT,\n source_item_ordinal BIGINT,\n content_id BIGINT NOT NULL,\n recorded_at BIGINT NOT NULL,\n PRIMARY KEY(session_ref,entry_ordinal),\n UNIQUE(source_admission_id),\n UNIQUE(session_ref,session_position),\n UNIQUE(session_ref,source_revision),\n UNIQUE(session_ref,source_catalog_position),\n UNIQUE(source_skill_admission_id,source_skill_position),\n FOREIGN KEY(turn_id) REFERENCES turn(turn_id),\n FOREIGN KEY(source_admission_id) REFERENCES message_admission(admission_id),\n FOREIGN KEY(source_operation_id) REFERENCES model_operation(operation_id),\n FOREIGN KEY(content_id) REFERENCES content(content_id),\n FOREIGN KEY(session_ref,source_revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(session_ref,source_catalog_position) REFERENCES session_skill_catalog(session_ref,position),\n FOREIGN KEY(source_skill_admission_id,source_skill_position) REFERENCES message_skill(admission_id,position),\n CHECK(entry_ordinal>0),\n CHECK(session_position>0),\n CHECK(entry_kind BETWEEN 1 AND 4),\n CHECK(source_item_ordinal IS NULL OR source_item_ordinal>=0),\n CHECK(recorded_at>0),\n CHECK((entry_kind=3)=(source_item_ordinal IS NOT NULL)),\n CHECK((turn_id IS NULL)=(source_catalog_position IS NOT NULL)),\n CHECK(source_catalog_position IS NULL OR source_catalog_position=session_position),\n CHECK((source_skill_admission_id IS NULL)=(source_skill_position IS NULL)),\n CHECK((entry_kind=4)=(source_skill_position IS NOT NULL)),\n CHECK((entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND source_catalog_position IS NULL) OR (source_revision IS NULL AND source_catalog_position IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NOT NULL) OR (entry_kind=4 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO conversation_entry_60(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_operation_id,source_item_ordinal,content_id,recorded_at) SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry",
            "DROP TABLE conversation_entry",
            "RENAME TABLE conversation_entry_60 TO conversation_entry",
            "CREATE INDEX conversation_entry_history ON conversation_entry(session_ref,session_position)",
            "ALTER TABLE conversation_entry ADD FOREIGN KEY(source_operation_id,source_item_ordinal) REFERENCES model_output_item(operation_id,item_ordinal)",
            "UPDATE store_meta SET meta_value='11' WHERE meta_key='wire_version' AND meta_value='10'",
        },
    },
    .{
        .from = 60,
        .sqlite = &.{
            "ALTER TABLE model_output_item RENAME TO model_output_item_60",
            "CREATE TABLE model_output_item(\n operation_id INTEGER NOT NULL REFERENCES model_operation(operation_id),\n item_ordinal INTEGER NOT NULL CHECK(item_ordinal>=0),\n session_ref TEXT NOT NULL,\n session_position INTEGER NOT NULL CHECK(session_position>0),\n item_kind INTEGER NOT NULL CHECK(item_kind BETWEEN 1 AND 5),\n message_content_id INTEGER REFERENCES content(content_id) CHECK((message_content_id IS NOT NULL)=(item_kind=2)),\n attempt_ordinal INTEGER NOT NULL CHECK(attempt_ordinal>0),\n item_id_digest BLOB NOT NULL CHECK(length(item_id_digest)=32),\n replay_omits_reasoning_text INTEGER NOT NULL CHECK(replay_omits_reasoning_text IN (0,1) AND (replay_omits_reasoning_text=0 OR item_kind=1)),\n phase INTEGER NOT NULL DEFAULT 0 CHECK(phase IN (0,1,2) AND (phase=0 OR item_kind=2)),\n extras_content_id INTEGER NOT NULL REFERENCES content(content_id),\n part_count INTEGER NOT NULL CHECK(part_count>=0 AND (part_count=0 OR item_kind IN (1,2))),\n description TEXT CHECK(description IS NULL OR (length(CAST(description AS BLOB)) BETWEEN 1 AND 200 AND (description IS NOT NULL)=(item_kind=5))),\n call_failed INTEGER NOT NULL DEFAULT 0 CHECK(call_failed IN (0,1) AND (call_failed=0 OR item_kind=5)),\n PRIMARY KEY(operation_id,item_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(operation_id,item_id_digest)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) SELECT operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed FROM model_output_item_60",
            "DROP TABLE model_output_item_60",
            "CREATE INDEX model_output_history ON model_output_item(session_ref,session_position)",
            "CREATE INDEX model_output_call_history ON model_output_item(session_ref,session_position) WHERE item_kind=3",
            "CREATE INDEX model_output_hosted_history ON model_output_item(session_ref,session_position) WHERE item_kind=5",
            "CREATE INDEX model_output_compaction_history ON model_output_item(session_ref,session_position) WHERE item_kind=4",
            "CREATE INDEX model_output_compaction_anchor ON model_output_item(operation_id,item_ordinal) WHERE item_kind=4",
            "ALTER TABLE model_tool_call RENAME TO model_tool_call_60",
            "CREATE TABLE model_tool_call(\n operation_id INTEGER NOT NULL REFERENCES model_operation(operation_id),\n session_ref TEXT NOT NULL,\n call_ordinal INTEGER NOT NULL CHECK(call_ordinal>=0),\n item_ordinal INTEGER NOT NULL CHECK(item_ordinal>=0),\n name_content_id INTEGER NOT NULL REFERENCES content(content_id),\n call_id_content_id INTEGER NOT NULL REFERENCES content(content_id),\n arguments_content_id INTEGER NOT NULL REFERENCES content(content_id),\n description TEXT CHECK(description IS NULL OR length(CAST(description AS BLOB)) BETWEEN 1 AND 200),\n field_metadata BLOB NOT NULL CHECK(length(field_metadata)=120),\n rejection_code TEXT CHECK(rejection_code IS NULL OR rejection_code IN ('unknown_tool','invalid_arguments')),\n rejection_content_id INTEGER REFERENCES content(content_id),\n acceptance_position INTEGER CHECK(acceptance_position IS NULL OR acceptance_position>0),\n action_kind INTEGER CHECK(action_kind IS NULL OR action_kind=1),\n PRIMARY KEY(operation_id,call_ordinal),\n UNIQUE(operation_id,item_ordinal),\n UNIQUE(operation_id,call_id_content_id),\n UNIQUE(operation_id,call_ordinal,action_kind),\n FOREIGN KEY(operation_id,session_ref) REFERENCES model_operation(operation_id,session_ref),\n CHECK((rejection_code IS NULL AND rejection_content_id IS NULL AND acceptance_position IS NULL AND (action_kind IS 1)) OR (rejection_code IS NOT NULL AND rejection_content_id IS NOT NULL AND acceptance_position IS NOT NULL AND action_kind IS NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_tool_call(operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,description,field_metadata,rejection_code,rejection_content_id,acceptance_position,action_kind) SELECT operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,description,field_metadata,rejection_code,rejection_content_id,acceptance_position,action_kind FROM model_tool_call_60",
            "DROP TABLE model_tool_call_60",
            "CREATE INDEX model_tool_call_session_order ON model_tool_call(session_ref,operation_id,call_ordinal)",
            "CREATE INDEX model_tool_call_session_results ON model_tool_call(session_ref,operation_id,acceptance_position) WHERE acceptance_position IS NOT NULL",
            "CREATE INDEX model_tool_call_acceptance ON model_tool_call(session_ref,acceptance_position) WHERE acceptance_position IS NOT NULL",
        },
        .mysql = &.{
            "ALTER TABLE model_output_item DROP CHECK model_output_item_chk_10, ADD CHECK(description IS NULL OR (OCTET_LENGTH(description) BETWEEN 1 AND 200 AND (description IS NOT NULL)=(item_kind=5)))",
            "ALTER TABLE model_tool_call DROP CHECK model_tool_call_chk_3, ADD CHECK(description IS NULL OR OCTET_LENGTH(description) BETWEEN 1 AND 200)",
        },
    },
    .{
        .from = 61,
        .sqlite = &.{
            "ALTER TABLE tool_record RENAME TO tool_record_61",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_record_id>0),\n name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 64 AND (name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(name)=length(CAST(name AS BLOB)))),\n owner TEXT NOT NULL CHECK((owner='rui' OR owner='provider' OR owner='mcp')),\n server TEXT NOT NULL CHECK(length(CAST(server AS BLOB))<=64 AND (server NOT GLOB '*[^A-Za-z0-9_-]*' AND length(server)=length(CAST(server AS BLOB))) AND (owner='mcp' AND length(CAST(server AS BLOB))>0 OR owner<>'mcp' AND length(CAST(server AS BLOB))=0)),\n read_only INTEGER NOT NULL DEFAULT 0 CHECK(read_only IN (0,1) AND (read_only=0 OR owner='mcp')),\n description_content_id INTEGER NOT NULL REFERENCES content(content_id),\n input_schema_content_id INTEGER NOT NULL REFERENCES content(content_id),\n UNIQUE(name,owner,server,read_only,description_content_id,input_schema_content_id)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,owner,server,read_only,description_content_id,input_schema_content_id) SELECT tool_record_id,name,owner,server,0,description_content_id,input_schema_content_id FROM tool_record_61",
            "DROP TABLE tool_record_61",
        },
        .mysql = &.{
            "ALTER TABLE tool_record ADD COLUMN read_only TINYINT NOT NULL DEFAULT 0 AFTER server",
            "ALTER TABLE tool_record DROP INDEX name, ADD UNIQUE(name,owner,server,read_only,description_content_id,input_schema_content_id)",
            "ALTER TABLE tool_record ADD CHECK(read_only IN (0,1) AND (read_only=0 OR owner='mcp'))",
        },
    },
    .{
        .from = 62,
        .sqlite = &.{
            "ALTER TABLE model_operation RENAME TO model_operation_62",
            "CREATE TABLE model_operation(\n operation_id INTEGER PRIMARY KEY NOT NULL CHECK(operation_id>0),\n turn_id INTEGER NOT NULL REFERENCES turn(turn_id),\n session_ref TEXT NOT NULL,\n settings_revision INTEGER NOT NULL CHECK(settings_revision>0),\n input_cutoff INTEGER NOT NULL CHECK(input_cutoff>0),\n admission_position INTEGER NOT NULL CHECK(admission_position>0),\n purpose INTEGER NOT NULL DEFAULT 0 CHECK(purpose IN (0,1)),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER NOT NULL CHECK(output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n output_item_count INTEGER CHECK(output_item_count IS NULL OR output_item_count>=0),\n attempt_ordinal INTEGER NOT NULL CHECK(attempt_ordinal BETWEEN 1 AND 4),\n auth_refresh_claimed INTEGER NOT NULL DEFAULT 0 CHECK(auth_refresh_claimed IN (0,1)),\n retry_due_at_ms INTEGER CHECK(retry_due_at_ms IS NULL OR retry_due_at_ms>=0),\n last_failure_code TEXT CHECK(last_failure_code IS NULL OR length(CAST(last_failure_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_code TEXT CHECK(resolution_code IS NULL OR length(CAST(resolution_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_content_id INTEGER REFERENCES content(content_id),\n response_id TEXT CHECK(response_id IS NULL OR length(CAST(response_id AS BLOB))<=256),\n model_evidence BLOB CHECK(model_evidence IS NULL OR length(model_evidence) BETWEEN 7 AND 775),\n request_id TEXT CHECK(request_id IS NULL OR length(CAST(request_id AS BLOB))<=256),\n usage_uncached_tokens INTEGER CHECK(usage_uncached_tokens IS NULL OR usage_uncached_tokens>=0),\n usage_cache_read_tokens INTEGER CHECK(usage_cache_read_tokens IS NULL OR usage_cache_read_tokens>=0),\n usage_cache_write_tokens INTEGER CHECK(usage_cache_write_tokens IS NULL OR usage_cache_write_tokens>=0),\n usage_output_tokens INTEGER CHECK(usage_output_tokens IS NULL OR usage_output_tokens>=0),\n interrupted_by_command_key TEXT REFERENCES core_command(command_key),\n attempt_at INTEGER CHECK(attempt_at IS NULL OR attempt_at>0),\n retry_scheduled_at INTEGER CHECK(retry_scheduled_at IS NULL OR retry_scheduled_at>0),\n resolved_at INTEGER CHECK(resolved_at IS NULL OR resolved_at>0),\n history_floor INTEGER CHECK(history_floor IS NULL OR history_floor>0),\n history_level INTEGER CHECK(history_level IS NULL OR history_level BETWEEN 1 AND 3),\n history_dropped INTEGER CHECK(history_dropped IS NULL OR history_dropped>=0),\n UNIQUE(operation_id,session_ref),\n FOREIGN KEY(session_ref,settings_revision) REFERENCES session_revision(session_ref,revision),\n CHECK((usage_uncached_tokens IS NULL AND usage_cache_read_tokens IS NULL AND usage_cache_write_tokens IS NULL AND usage_output_tokens IS NULL) OR (usage_uncached_tokens IS NOT NULL AND usage_cache_read_tokens IS NOT NULL AND usage_cache_write_tokens IS NOT NULL AND usage_output_tokens IS NOT NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms IS NOT NULL) OR (resolution_code IS NOT NULL AND retry_due_at_ms IS NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_at IS NOT NULL AND retry_scheduled_at IS NULL AND resolved_at IS NULL) OR (resolution_code IS NULL AND retry_due_at_ms>0 AND attempt_at IS NULL AND retry_scheduled_at IS NOT NULL AND resolved_at IS NULL) OR (resolution_code IS NOT NULL AND attempt_at IS NULL AND retry_scheduled_at IS NULL AND resolved_at IS NOT NULL)),\n CHECK(((resolution_code IS 'interrupted') AND interrupted_by_command_key IS NOT NULL) OR (coalesce(resolution_code,'')!='interrupted' AND interrupted_by_command_key IS NULL)),\n CHECK((history_floor IS NULL AND history_level IS NULL AND history_dropped IS NULL) OR (history_floor IS NOT NULL AND purpose=1 AND ((history_level IS NULL AND history_dropped IS NULL) OR (history_level IS NOT NULL AND history_dropped IS NOT NULL))))\n) STRICT",
            "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped) SELECT operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped FROM model_operation_62",
            "DELETE FROM content WHERE content_id IN (SELECT usage_content_id FROM model_operation_62) AND content_id NOT IN (SELECT description_content_id FROM tool_record WHERE description_content_id IS NOT NULL) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record WHERE input_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT instructions_content_id FROM session WHERE instructions_content_id IS NOT NULL) AND content_id NOT IN (SELECT output_schema_content_id FROM session WHERE output_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT primary_content_id FROM core_command WHERE primary_content_id IS NOT NULL) AND content_id NOT IN (SELECT secondary_content_id FROM core_command WHERE secondary_content_id IS NOT NULL) AND content_id NOT IN (SELECT instructions_content_id FROM session_revision WHERE instructions_content_id IS NOT NULL) AND content_id NOT IN (SELECT output_schema_content_id FROM session_revision WHERE output_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM message_admission WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL) AND content_id NOT IN (SELECT resolution_content_id FROM model_operation WHERE resolution_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM message_skill WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT catalog_content_id FROM session_skill_catalog WHERE catalog_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM conversation_entry WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT message_content_id FROM model_output_item WHERE message_content_id IS NOT NULL) AND content_id NOT IN (SELECT extras_content_id FROM model_output_item WHERE extras_content_id IS NOT NULL) AND content_id NOT IN (SELECT text_content_id FROM model_output_part WHERE text_content_id IS NOT NULL) AND content_id NOT IN (SELECT extras_content_id FROM model_output_part WHERE extras_content_id IS NOT NULL) AND content_id NOT IN (SELECT name_content_id FROM model_tool_call WHERE name_content_id IS NOT NULL) AND content_id NOT IN (SELECT call_id_content_id FROM model_tool_call WHERE call_id_content_id IS NOT NULL) AND content_id NOT IN (SELECT arguments_content_id FROM model_tool_call WHERE arguments_content_id IS NOT NULL) AND content_id NOT IN (SELECT rejection_content_id FROM model_tool_call WHERE rejection_content_id IS NOT NULL) AND content_id NOT IN (SELECT resolution_content_id FROM action_operation WHERE resolution_content_id IS NOT NULL)",
            "DROP TABLE model_operation_62",
            "CREATE INDEX model_operation_retry_due ON model_operation(retry_due_at_ms,operation_id) WHERE resolution_code IS NULL AND attempt_ordinal<4",
            "CREATE INDEX model_operation_retry_exhausted ON model_operation(operation_id) WHERE resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=4",
            "CREATE INDEX model_operation_session_history ON model_operation(session_ref,operation_id)",
            "CREATE INDEX model_operation_turn_history ON model_operation(turn_id,operation_id)",
            "CREATE INDEX model_operation_admission ON model_operation(session_ref,admission_position)",
            "CREATE INDEX model_operation_context_history ON model_operation(session_ref,admission_position) WHERE (resolution_code='answer' OR resolution_code='compacted' OR resolution_code='tool_proposals')",
            "CREATE INDEX model_operation_compaction_bases ON model_operation(session_ref,admission_position) WHERE purpose=1 AND resolution_code='compacted'",
        },
        .mysql = &.{
            "ALTER TABLE model_operation DROP FOREIGN KEY model_operation_ibfk_3, DROP CHECK model_operation_chk_28, ADD CHECK((usage_uncached_tokens IS NULL AND usage_cache_read_tokens IS NULL AND usage_cache_write_tokens IS NULL AND usage_output_tokens IS NULL) OR (usage_uncached_tokens IS NOT NULL AND usage_cache_read_tokens IS NOT NULL AND usage_cache_write_tokens IS NOT NULL AND usage_output_tokens IS NOT NULL))",
            "DELETE FROM content_chunk WHERE content_id IN (SELECT usage_content_id FROM model_operation) AND content_id NOT IN (SELECT description_content_id FROM tool_record WHERE description_content_id IS NOT NULL) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record WHERE input_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT instructions_content_id FROM session WHERE instructions_content_id IS NOT NULL) AND content_id NOT IN (SELECT output_schema_content_id FROM session WHERE output_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT primary_content_id FROM core_command WHERE primary_content_id IS NOT NULL) AND content_id NOT IN (SELECT secondary_content_id FROM core_command WHERE secondary_content_id IS NOT NULL) AND content_id NOT IN (SELECT instructions_content_id FROM session_revision WHERE instructions_content_id IS NOT NULL) AND content_id NOT IN (SELECT output_schema_content_id FROM session_revision WHERE output_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM message_admission WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL) AND content_id NOT IN (SELECT resolution_content_id FROM model_operation WHERE resolution_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM message_skill WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT catalog_content_id FROM session_skill_catalog WHERE catalog_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM conversation_entry WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT message_content_id FROM model_output_item WHERE message_content_id IS NOT NULL) AND content_id NOT IN (SELECT extras_content_id FROM model_output_item WHERE extras_content_id IS NOT NULL) AND content_id NOT IN (SELECT text_content_id FROM model_output_part WHERE text_content_id IS NOT NULL) AND content_id NOT IN (SELECT extras_content_id FROM model_output_part WHERE extras_content_id IS NOT NULL) AND content_id NOT IN (SELECT name_content_id FROM model_tool_call WHERE name_content_id IS NOT NULL) AND content_id NOT IN (SELECT call_id_content_id FROM model_tool_call WHERE call_id_content_id IS NOT NULL) AND content_id NOT IN (SELECT arguments_content_id FROM model_tool_call WHERE arguments_content_id IS NOT NULL) AND content_id NOT IN (SELECT rejection_content_id FROM model_tool_call WHERE rejection_content_id IS NOT NULL) AND content_id NOT IN (SELECT resolution_content_id FROM action_operation WHERE resolution_content_id IS NOT NULL)",
            "DELETE FROM content WHERE content_id IN (SELECT usage_content_id FROM model_operation) AND content_id NOT IN (SELECT description_content_id FROM tool_record WHERE description_content_id IS NOT NULL) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record WHERE input_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT instructions_content_id FROM session WHERE instructions_content_id IS NOT NULL) AND content_id NOT IN (SELECT output_schema_content_id FROM session WHERE output_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT primary_content_id FROM core_command WHERE primary_content_id IS NOT NULL) AND content_id NOT IN (SELECT secondary_content_id FROM core_command WHERE secondary_content_id IS NOT NULL) AND content_id NOT IN (SELECT instructions_content_id FROM session_revision WHERE instructions_content_id IS NOT NULL) AND content_id NOT IN (SELECT output_schema_content_id FROM session_revision WHERE output_schema_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM message_admission WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL) AND content_id NOT IN (SELECT resolution_content_id FROM model_operation WHERE resolution_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM message_skill WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT catalog_content_id FROM session_skill_catalog WHERE catalog_content_id IS NOT NULL) AND content_id NOT IN (SELECT content_id FROM conversation_entry WHERE content_id IS NOT NULL) AND content_id NOT IN (SELECT message_content_id FROM model_output_item WHERE message_content_id IS NOT NULL) AND content_id NOT IN (SELECT extras_content_id FROM model_output_item WHERE extras_content_id IS NOT NULL) AND content_id NOT IN (SELECT text_content_id FROM model_output_part WHERE text_content_id IS NOT NULL) AND content_id NOT IN (SELECT extras_content_id FROM model_output_part WHERE extras_content_id IS NOT NULL) AND content_id NOT IN (SELECT name_content_id FROM model_tool_call WHERE name_content_id IS NOT NULL) AND content_id NOT IN (SELECT call_id_content_id FROM model_tool_call WHERE call_id_content_id IS NOT NULL) AND content_id NOT IN (SELECT arguments_content_id FROM model_tool_call WHERE arguments_content_id IS NOT NULL) AND content_id NOT IN (SELECT rejection_content_id FROM model_tool_call WHERE rejection_content_id IS NOT NULL) AND content_id NOT IN (SELECT resolution_content_id FROM action_operation WHERE resolution_content_id IS NOT NULL)",
            "ALTER TABLE model_operation DROP COLUMN usage_content_id",
        },
    },
    .{
        .from = 63,
        .sqlite = &.{
            "ALTER TABLE host_catalog RENAME TO host_catalog_63",
            "CREATE TABLE host_tool_set(\n slot INTEGER PRIMARY KEY NOT NULL CHECK(slot=1),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id)\n) STRICT",
            "INSERT INTO host_tool_set(slot,tool_set_id) SELECT slot,tool_set_id FROM host_catalog_63",
            "DROP TABLE host_catalog_63",
            "ALTER TABLE action_operation RENAME COLUMN bash_timeout_ms TO attempt_timeout_ms",
        },
        .mysql = &.{
            "RENAME TABLE host_catalog TO host_tool_set",
            "ALTER TABLE action_operation DROP CHECK action_operation_chk_8, DROP CHECK action_operation_chk_17",
            "ALTER TABLE action_operation RENAME COLUMN bash_timeout_ms TO attempt_timeout_ms",
            "ALTER TABLE action_operation ADD CHECK(attempt_timeout_ms IS NULL OR attempt_timeout_ms>0), ADD CHECK((attempt_ordinal=0 AND attempt_timeout_ms IS NULL) OR (attempt_ordinal=1 AND attempt_timeout_ms IS NOT NULL))",
        },
    },
    .{
        .from = 64,
        .sqlite = &.{
            "ALTER TABLE model_operation RENAME TO model_operation_64",
            "CREATE TABLE model_operation(\n operation_id INTEGER PRIMARY KEY NOT NULL CHECK(operation_id>0),\n turn_id INTEGER NOT NULL REFERENCES turn(turn_id),\n session_ref TEXT NOT NULL,\n settings_revision INTEGER NOT NULL CHECK(settings_revision>0),\n input_cutoff INTEGER NOT NULL CHECK(input_cutoff>0),\n admission_position INTEGER NOT NULL CHECK(admission_position>0),\n purpose INTEGER NOT NULL DEFAULT 0 CHECK(purpose IN (0,1)),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER NOT NULL CHECK(output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n output_item_count INTEGER CHECK(output_item_count IS NULL OR output_item_count>=0),\n attempt_ordinal INTEGER NOT NULL CHECK(attempt_ordinal BETWEEN 1 AND 4),\n auth_refresh_claimed INTEGER NOT NULL DEFAULT 0 CHECK(auth_refresh_claimed IN (0,1)),\n retry_due_at_ms INTEGER CHECK(retry_due_at_ms IS NULL OR retry_due_at_ms>=0),\n last_failure_code TEXT CHECK(last_failure_code IS NULL OR length(CAST(last_failure_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_code TEXT CHECK(resolution_code IS NULL OR length(CAST(resolution_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_content_id INTEGER REFERENCES content(content_id),\n response_id TEXT CHECK(response_id IS NULL OR length(CAST(response_id AS BLOB))<=256),\n model_evidence BLOB CHECK(model_evidence IS NULL OR length(model_evidence) BETWEEN 7 AND 775),\n request_id TEXT CHECK(request_id IS NULL OR length(CAST(request_id AS BLOB))<=256),\n usage_uncached_tokens INTEGER CHECK(usage_uncached_tokens IS NULL OR usage_uncached_tokens>=0),\n usage_cache_read_tokens INTEGER CHECK(usage_cache_read_tokens IS NULL OR usage_cache_read_tokens>=0),\n usage_cache_write_tokens INTEGER CHECK(usage_cache_write_tokens IS NULL OR usage_cache_write_tokens>=0),\n usage_output_tokens INTEGER CHECK(usage_output_tokens IS NULL OR usage_output_tokens>=0),\n interrupted_by_command_key TEXT REFERENCES core_command(command_key),\n attempt_at INTEGER CHECK(attempt_at IS NULL OR attempt_at>0),\n retry_scheduled_at INTEGER CHECK(retry_scheduled_at IS NULL OR retry_scheduled_at>0),\n resolved_at INTEGER CHECK(resolved_at IS NULL OR resolved_at>0),\n history_floor INTEGER CHECK(history_floor IS NULL OR history_floor>0),\n history_level INTEGER CHECK(history_level IS NULL OR history_level BETWEEN 1 AND 3),\n history_dropped INTEGER CHECK(history_dropped IS NULL OR history_dropped>=0),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n UNIQUE(operation_id,session_ref),\n FOREIGN KEY(session_ref,settings_revision) REFERENCES session_revision(session_ref,revision),\n CHECK((usage_uncached_tokens IS NULL AND usage_cache_read_tokens IS NULL AND usage_cache_write_tokens IS NULL AND usage_output_tokens IS NULL) OR (usage_uncached_tokens IS NOT NULL AND usage_cache_read_tokens IS NOT NULL AND usage_cache_write_tokens IS NOT NULL AND usage_output_tokens IS NOT NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms IS NOT NULL) OR (resolution_code IS NOT NULL AND retry_due_at_ms IS NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_at IS NOT NULL AND retry_scheduled_at IS NULL AND resolved_at IS NULL) OR (resolution_code IS NULL AND retry_due_at_ms>0 AND attempt_at IS NULL AND retry_scheduled_at IS NOT NULL AND resolved_at IS NULL) OR (resolution_code IS NOT NULL AND attempt_at IS NULL AND retry_scheduled_at IS NULL AND resolved_at IS NOT NULL)),\n CHECK(((resolution_code IS 'interrupted') AND interrupted_by_command_key IS NOT NULL) OR (coalesce(resolution_code,'')!='interrupted' AND interrupted_by_command_key IS NULL)),\n CHECK((history_floor IS NULL AND history_level IS NULL AND history_dropped IS NULL) OR (history_floor IS NOT NULL AND purpose=1 AND ((history_level IS NULL AND history_dropped IS NULL) OR (history_level IS NOT NULL AND history_dropped IS NOT NULL))))\n) STRICT",
            "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id) SELECT operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped, (SELECT coalesce(r.loaded_tool_set_id,r.tool_set_id) FROM session_revision r WHERE r.session_ref=model_operation_64.session_ref AND r.revision=model_operation_64.settings_revision) FROM model_operation_64",
            "DROP TABLE model_operation_64",
            "CREATE INDEX model_operation_retry_due ON model_operation(retry_due_at_ms,operation_id) WHERE resolution_code IS NULL AND attempt_ordinal<4",
            "CREATE INDEX model_operation_retry_exhausted ON model_operation(operation_id) WHERE resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=4",
            "CREATE INDEX model_operation_session_history ON model_operation(session_ref,operation_id)",
            "CREATE INDEX model_operation_turn_history ON model_operation(turn_id,operation_id)",
            "CREATE INDEX model_operation_admission ON model_operation(session_ref,admission_position)",
            "CREATE INDEX model_operation_context_history ON model_operation(session_ref,admission_position) WHERE (resolution_code='answer' OR resolution_code='compacted' OR resolution_code='tool_proposals')",
            "CREATE INDEX model_operation_compaction_bases ON model_operation(session_ref,admission_position) WHERE purpose=1 AND resolution_code='compacted'",
        },
        .mysql = &.{
            "ALTER TABLE model_operation ADD COLUMN tool_set_id BIGINT AFTER history_dropped",
            "UPDATE model_operation o JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision SET o.tool_set_id=coalesce(r.loaded_tool_set_id,r.tool_set_id)",
            "ALTER TABLE model_operation MODIFY tool_set_id BIGINT NOT NULL,ADD CHECK(tool_set_id>0),ADD FOREIGN KEY(tool_set_id) REFERENCES tool_set(tool_set_id)",
        },
    },
    .{
        .from = 65,
        .sqlite = &.{
            "CREATE TABLE revision_effort_before_66 AS SELECT r.session_ref,r.revision,(SELECT choice.revision FROM session_revision choice LEFT JOIN session_revision before_choice ON before_choice.session_ref=choice.session_ref AND before_choice.revision=choice.revision-1 WHERE choice.session_ref=r.session_ref AND choice.revision<=r.revision AND (choice.revision=1 OR choice.model<>before_choice.model OR NOT (choice.reasoning_effort IS before_choice.reasoning_effort) OR EXISTS(SELECT 1 FROM session_change changed WHERE changed.session_ref=choice.session_ref AND changed.revision=choice.revision AND changed.field IN ('reasoning_effort','model'))) ORDER BY choice.revision DESC LIMIT 1) AS effort_source_revision FROM session_revision r",
            "ALTER TABLE session_revision RENAME TO session_revision_before_66",
            "CREATE TABLE session_revision(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n revision INTEGER NOT NULL CHECK(revision>0),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n workspace TEXT NOT NULL,\n provider TEXT NOT NULL CHECK(length(CAST(provider AS BLOB)) BETWEEN 1 AND 16 AND provider GLOB '[a-z]*' AND (provider NOT GLOB '*[^a-z0-9_-]*' AND length(provider)=length(CAST(provider AS BLOB)))),\n model TEXT NOT NULL,\n instructions_content_id INTEGER NOT NULL REFERENCES content(content_id),\n instructions_updated INTEGER NOT NULL CHECK(instructions_updated IN (0,1)),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n loaded_tool_set_id INTEGER REFERENCES tool_set(tool_set_id),\n permission_mode INTEGER NOT NULL CHECK(permission_mode BETWEEN 0 AND 1),\n output_schema_content_id INTEGER REFERENCES content(content_id),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER CHECK(output_reservation IS NULL OR output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n label TEXT CHECK(label IS NULL OR length(CAST(label AS BLOB)) BETWEEN 1 AND 100),\n effort_source_revision INTEGER NOT NULL DEFAULT 1 CHECK(effort_source_revision>0 AND effort_source_revision<=revision),\n PRIMARY KEY(session_ref,revision),\n FOREIGN KEY(session_ref,effort_source_revision) REFERENCES session_revision(session_ref,revision)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision) SELECT r.session_ref,r.revision,r.command_key,r.workspace,r.provider,r.model,r.instructions_content_id,r.instructions_updated,r.tool_set_id,r.loaded_tool_set_id,r.permission_mode,r.output_schema_content_id,r.compaction_trigger,r.output_reservation,r.reasoning_effort,r.label,frozen.effort_source_revision FROM session_revision_before_66 r JOIN revision_effort_before_66 frozen ON frozen.session_ref=r.session_ref AND frozen.revision=r.revision",
            "DROP TABLE session_revision_before_66",
            "CREATE INDEX session_revision_instructions ON session_revision(session_ref,instructions_content_id)",
            "CREATE INDEX session_revision_output_schema ON session_revision(session_ref,output_schema_content_id)",
            "DROP TABLE revision_effort_before_66",
            "CREATE TABLE model_effort_before_66 AS SELECT o.operation_id,r.effort_source_revision AS effort_source_revision,(SELECT prior_effort.reasoning_effort FROM model_operation prior_effort JOIN session_revision prior_model ON prior_model.session_ref=prior_effort.session_ref AND prior_model.revision=prior_effort.settings_revision WHERE prior_effort.session_ref=o.session_ref AND prior_effort.admission_position<o.admission_position AND prior_model.model=r.model ORDER BY prior_effort.admission_position DESC LIMIT 1) AS previous_reasoning_effort,(SELECT earlier_model.reasoning_effort FROM model_operation earlier JOIN session_revision earlier_model ON earlier_model.session_ref=earlier.session_ref AND earlier_model.revision=earlier.settings_revision WHERE earlier.session_ref=o.session_ref AND earlier.admission_position<o.admission_position AND earlier_model.model=r.model ORDER BY earlier.admission_position DESC LIMIT 1) AS previous_effort_override,(s.codec='openai-responses/2' AND o.reasoning_effort IS NOT NULL AND NOT (o.reasoning_effort IS (SELECT CASE WHEN retained.operation_id IS NOT NULL THEN retained.reasoning_effort WHEN first_effort.operation_id IS NOT NULL THEN first_effort.reasoning_effort ELSE o.reasoning_effort END FROM session effort_seed LEFT JOIN model_operation effort_base ON effort_base.operation_id=(SELECT selected.operation_id FROM model_operation selected WHERE selected.session_ref=o.session_ref AND selected.purpose=1 AND selected.resolution_code='compacted' AND selected.admission_position<o.admission_position ORDER BY selected.admission_position DESC LIMIT 1) LEFT JOIN session_revision effort_base_model ON effort_base_model.session_ref=effort_base.session_ref AND effort_base_model.revision=effort_base.settings_revision LEFT JOIN model_operation retained ON retained.operation_id=(SELECT earlier.operation_id FROM model_operation earlier JOIN session_revision earlier_model ON earlier_model.session_ref=earlier.session_ref AND earlier_model.revision=earlier.settings_revision WHERE earlier.session_ref=o.session_ref AND earlier.admission_position<o.admission_position AND earlier_model.model=r.model AND earlier.admission_position>max(coalesce(o.history_floor,0),CASE WHEN effort_base_model.model=r.model THEN coalesce(effort_base.history_floor,0) ELSE 0 END) AND earlier.admission_position>=CASE WHEN effort_base_model.model=r.model THEN coalesce((SELECT min(anchor.session_position) FROM model_output_item anchor WHERE anchor.operation_id=effort_base.operation_id AND anchor.item_kind=4),0) ELSE 0 END ORDER BY earlier.admission_position DESC LIMIT 1) LEFT JOIN model_operation first_effort ON first_effort.operation_id=(SELECT first.operation_id FROM model_operation first JOIN session_revision first_model ON first_model.session_ref=first.session_ref AND first_model.revision=first.settings_revision WHERE first.session_ref=o.session_ref AND first_model.model=r.model AND first.admission_position<o.admission_position ORDER BY first.admission_position LIMIT 1) WHERE effort_seed.session_ref=o.session_ref))) AS effort_update FROM model_operation o JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision JOIN session s ON s.session_ref=o.session_ref",
            "CREATE UNIQUE INDEX model_effort_before_66_key ON model_effort_before_66(operation_id)",
            "ALTER TABLE model_operation RENAME TO model_operation_before_66",
            "CREATE TABLE model_operation(\n operation_id INTEGER PRIMARY KEY NOT NULL CHECK(operation_id>0),\n turn_id INTEGER NOT NULL REFERENCES turn(turn_id),\n session_ref TEXT NOT NULL,\n settings_revision INTEGER NOT NULL CHECK(settings_revision>0),\n input_cutoff INTEGER NOT NULL CHECK(input_cutoff>0),\n admission_position INTEGER NOT NULL CHECK(admission_position>0),\n purpose INTEGER NOT NULL DEFAULT 0 CHECK(purpose IN (0,1)),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER NOT NULL CHECK(output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n output_item_count INTEGER CHECK(output_item_count IS NULL OR output_item_count>=0),\n attempt_ordinal INTEGER NOT NULL CHECK(attempt_ordinal BETWEEN 1 AND 4),\n auth_refresh_claimed INTEGER NOT NULL DEFAULT 0 CHECK(auth_refresh_claimed IN (0,1)),\n retry_due_at_ms INTEGER CHECK(retry_due_at_ms IS NULL OR retry_due_at_ms>=0),\n last_failure_code TEXT CHECK(last_failure_code IS NULL OR length(CAST(last_failure_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_code TEXT CHECK(resolution_code IS NULL OR length(CAST(resolution_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_content_id INTEGER REFERENCES content(content_id),\n response_id TEXT CHECK(response_id IS NULL OR length(CAST(response_id AS BLOB))<=256),\n model_evidence BLOB CHECK(model_evidence IS NULL OR length(model_evidence) BETWEEN 7 AND 775),\n request_id TEXT CHECK(request_id IS NULL OR length(CAST(request_id AS BLOB))<=256),\n usage_uncached_tokens INTEGER CHECK(usage_uncached_tokens IS NULL OR usage_uncached_tokens>=0),\n usage_cache_read_tokens INTEGER CHECK(usage_cache_read_tokens IS NULL OR usage_cache_read_tokens>=0),\n usage_cache_write_tokens INTEGER CHECK(usage_cache_write_tokens IS NULL OR usage_cache_write_tokens>=0),\n usage_output_tokens INTEGER CHECK(usage_output_tokens IS NULL OR usage_output_tokens>=0),\n interrupted_by_command_key TEXT REFERENCES core_command(command_key),\n attempt_at INTEGER CHECK(attempt_at IS NULL OR attempt_at>0),\n retry_scheduled_at INTEGER CHECK(retry_scheduled_at IS NULL OR retry_scheduled_at>0),\n resolved_at INTEGER CHECK(resolved_at IS NULL OR resolved_at>0),\n history_floor INTEGER CHECK(history_floor IS NULL OR history_floor>0),\n history_level INTEGER CHECK(history_level IS NULL OR history_level BETWEEN 1 AND 3),\n history_dropped INTEGER CHECK(history_dropped IS NULL OR history_dropped>=0),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n effort_source_revision INTEGER NOT NULL DEFAULT 1 CHECK(effort_source_revision>0 AND effort_source_revision<=settings_revision),\n previous_reasoning_effort TEXT CHECK(previous_reasoning_effort IS NULL OR (previous_reasoning_effort='none' OR previous_reasoning_effort='low' OR previous_reasoning_effort='medium' OR previous_reasoning_effort='high' OR previous_reasoning_effort='xhigh' OR previous_reasoning_effort='max')),\n effort_update INTEGER NOT NULL DEFAULT 0 CHECK(effort_update IN (0,1) AND (effort_update=0 OR reasoning_effort IS NOT NULL)),\n previous_effort_override TEXT CHECK(previous_effort_override IS NULL OR (previous_effort_override='none' OR previous_effort_override='low' OR previous_effort_override='medium' OR previous_effort_override='high' OR previous_effort_override='xhigh' OR previous_effort_override='max')),\n UNIQUE(operation_id,session_ref),\n FOREIGN KEY(session_ref,settings_revision) REFERENCES session_revision(session_ref,revision),\n CHECK((usage_uncached_tokens IS NULL AND usage_cache_read_tokens IS NULL AND usage_cache_write_tokens IS NULL AND usage_output_tokens IS NULL) OR (usage_uncached_tokens IS NOT NULL AND usage_cache_read_tokens IS NOT NULL AND usage_cache_write_tokens IS NOT NULL AND usage_output_tokens IS NOT NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms IS NOT NULL) OR (resolution_code IS NOT NULL AND retry_due_at_ms IS NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_at IS NOT NULL AND retry_scheduled_at IS NULL AND resolved_at IS NULL) OR (resolution_code IS NULL AND retry_due_at_ms>0 AND attempt_at IS NULL AND retry_scheduled_at IS NOT NULL AND resolved_at IS NULL) OR (resolution_code IS NOT NULL AND attempt_at IS NULL AND retry_scheduled_at IS NULL AND resolved_at IS NOT NULL)),\n CHECK(((resolution_code IS 'interrupted') AND interrupted_by_command_key IS NOT NULL) OR (coalesce(resolution_code,'')!='interrupted' AND interrupted_by_command_key IS NULL)),\n CHECK((history_floor IS NULL AND history_level IS NULL AND history_dropped IS NULL) OR (history_floor IS NOT NULL AND purpose=1 AND ((history_level IS NULL AND history_dropped IS NULL) OR (history_level IS NOT NULL AND history_dropped IS NOT NULL))))\n) STRICT",
            "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override) SELECT old.operation_id,old.turn_id,old.session_ref,old.settings_revision,old.input_cutoff,old.admission_position,old.purpose,old.compaction_trigger,old.output_reservation,old.reasoning_effort,old.output_item_count,old.attempt_ordinal,old.auth_refresh_claimed,old.retry_due_at_ms,old.last_failure_code,old.resolution_code,old.resolution_content_id,old.response_id,old.model_evidence,old.request_id,old.usage_uncached_tokens,old.usage_cache_read_tokens,old.usage_cache_write_tokens,old.usage_output_tokens,old.interrupted_by_command_key,old.attempt_at,old.retry_scheduled_at,old.resolved_at,old.history_floor,old.history_level,old.history_dropped,old.tool_set_id,frozen.effort_source_revision,frozen.previous_reasoning_effort,frozen.effort_update,frozen.previous_effort_override FROM model_operation_before_66 old JOIN model_effort_before_66 frozen ON frozen.operation_id=old.operation_id",
            "DROP TABLE model_operation_before_66",
            "DROP TABLE model_effort_before_66",
            "CREATE INDEX model_operation_retry_due ON model_operation(retry_due_at_ms,operation_id) WHERE resolution_code IS NULL AND attempt_ordinal<4",
            "CREATE INDEX model_operation_retry_exhausted ON model_operation(operation_id) WHERE resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=4",
            "CREATE INDEX model_operation_session_history ON model_operation(session_ref,operation_id)",
            "CREATE INDEX model_operation_turn_history ON model_operation(turn_id,operation_id)",
            "CREATE INDEX model_operation_admission ON model_operation(session_ref,admission_position)",
            "CREATE INDEX model_operation_context_history ON model_operation(session_ref,admission_position) WHERE (resolution_code='answer' OR resolution_code='compacted' OR resolution_code='tool_proposals')",
            "CREATE INDEX model_operation_compaction_bases ON model_operation(session_ref,admission_position) WHERE purpose=1 AND resolution_code='compacted'",
            "CREATE UNIQUE INDEX model_operation_effort_source ON model_operation(operation_id,session_ref,effort_source_revision)",
            "ALTER TABLE session_change RENAME TO session_change_before_66",
            "CREATE TABLE session_change(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n position INTEGER NOT NULL CHECK(position>0),\n ordinal INTEGER NOT NULL CHECK(ordinal>=0),\n revision INTEGER NOT NULL CHECK(revision>1),\n field TEXT NOT NULL CHECK((field='provider' OR field='model' OR field='instructions' OR field='tools' OR field='loaded_tools' OR field='permission_mode' OR field='output_schema' OR field='compaction_trigger' OR field='output_reservation' OR field='reasoning_effort' OR field='label' OR field='reasoning_effort_refused')),\n changed_at INTEGER NOT NULL CHECK(changed_at>0),\n provider_text TEXT CHECK(provider_text IS NULL OR length(CAST(provider_text AS BLOB))<=520),\n refused_operation_id INTEGER,\n PRIMARY KEY(session_ref,position,ordinal),\n UNIQUE(session_ref,revision,field),\n FOREIGN KEY(session_ref,revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(refused_operation_id,session_ref,revision) REFERENCES model_operation(operation_id,session_ref,effort_source_revision),\n CHECK((field='reasoning_effort_refused')=(provider_text IS NOT NULL)),\n CHECK((field='reasoning_effort_refused')=(refused_operation_id IS NOT NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at) SELECT session_ref,position,ordinal,revision,field,changed_at FROM session_change_before_66",
            "DROP TABLE session_change_before_66",
            "CREATE INDEX session_change_refused_operation ON session_change(refused_operation_id,session_ref,revision)",
            "UPDATE store_meta SET meta_value='13' WHERE meta_key='wire_version' AND meta_value='12'",
        },
        .mysql = &.{
            "CREATE TABLE revision_effort_before_66 AS SELECT r.session_ref,r.revision,(SELECT choice.revision FROM session_revision choice LEFT JOIN session_revision before_choice ON before_choice.session_ref=choice.session_ref AND before_choice.revision=choice.revision-1 WHERE choice.session_ref=r.session_ref AND choice.revision<=r.revision AND (choice.revision=1 OR choice.model<>before_choice.model OR NOT (choice.reasoning_effort<=>before_choice.reasoning_effort) OR EXISTS(SELECT 1 FROM session_change changed WHERE changed.session_ref=choice.session_ref AND changed.revision=choice.revision AND changed.field IN ('reasoning_effort','model'))) ORDER BY choice.revision DESC LIMIT 1) AS effort_source_revision FROM session_revision r",
            "ALTER TABLE session_revision ADD COLUMN effort_source_revision BIGINT NOT NULL DEFAULT 1,ADD CHECK(effort_source_revision>0 AND effort_source_revision<=revision),ADD FOREIGN KEY(session_ref,effort_source_revision) REFERENCES session_revision(session_ref,revision)",
            "UPDATE session_revision r JOIN revision_effort_before_66 frozen ON frozen.session_ref=r.session_ref AND frozen.revision=r.revision SET r.effort_source_revision=frozen.effort_source_revision",
            "DROP TABLE revision_effort_before_66",
            "CREATE TABLE model_effort_before_66 AS SELECT o.operation_id,r.effort_source_revision AS effort_source_revision,(SELECT prior_effort.reasoning_effort FROM model_operation prior_effort JOIN session_revision prior_model ON prior_model.session_ref=prior_effort.session_ref AND prior_model.revision=prior_effort.settings_revision WHERE prior_effort.session_ref=o.session_ref AND prior_effort.admission_position<o.admission_position AND prior_model.model=r.model ORDER BY prior_effort.admission_position DESC LIMIT 1) AS previous_reasoning_effort,(SELECT earlier_model.reasoning_effort FROM model_operation earlier JOIN session_revision earlier_model ON earlier_model.session_ref=earlier.session_ref AND earlier_model.revision=earlier.settings_revision WHERE earlier.session_ref=o.session_ref AND earlier.admission_position<o.admission_position AND earlier_model.model=r.model ORDER BY earlier.admission_position DESC LIMIT 1) AS previous_effort_override,(s.codec='openai-responses/2' AND o.reasoning_effort IS NOT NULL AND NOT (o.reasoning_effort<=>(SELECT CASE WHEN retained.operation_id IS NOT NULL THEN retained.reasoning_effort WHEN first_effort.operation_id IS NOT NULL THEN first_effort.reasoning_effort ELSE o.reasoning_effort END FROM session effort_seed LEFT JOIN model_operation effort_base ON effort_base.operation_id=(SELECT selected.operation_id FROM model_operation selected WHERE selected.session_ref=o.session_ref AND selected.purpose=1 AND selected.resolution_code='compacted' AND selected.admission_position<o.admission_position ORDER BY selected.admission_position DESC LIMIT 1) LEFT JOIN session_revision effort_base_model ON effort_base_model.session_ref=effort_base.session_ref AND effort_base_model.revision=effort_base.settings_revision LEFT JOIN model_operation retained ON retained.operation_id=(SELECT earlier.operation_id FROM model_operation earlier JOIN session_revision earlier_model ON earlier_model.session_ref=earlier.session_ref AND earlier_model.revision=earlier.settings_revision WHERE earlier.session_ref=o.session_ref AND earlier.admission_position<o.admission_position AND earlier_model.model=r.model AND earlier.admission_position>greatest(coalesce(o.history_floor,0),CASE WHEN effort_base_model.model=r.model THEN coalesce(effort_base.history_floor,0) ELSE 0 END) AND earlier.admission_position>=CASE WHEN effort_base_model.model=r.model THEN coalesce((SELECT min(anchor.session_position) FROM model_output_item anchor WHERE anchor.operation_id=effort_base.operation_id AND anchor.item_kind=4),0) ELSE 0 END ORDER BY earlier.admission_position DESC LIMIT 1) LEFT JOIN model_operation first_effort ON first_effort.operation_id=(SELECT first.operation_id FROM model_operation first JOIN session_revision first_model ON first_model.session_ref=first.session_ref AND first_model.revision=first.settings_revision WHERE first.session_ref=o.session_ref AND first_model.model=r.model AND first.admission_position<o.admission_position ORDER BY first.admission_position LIMIT 1) WHERE effort_seed.session_ref=o.session_ref))) AS effort_update FROM model_operation o JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision JOIN session s ON s.session_ref=o.session_ref",
            "CREATE UNIQUE INDEX model_effort_before_66_key ON model_effort_before_66(operation_id)",
            "ALTER TABLE model_operation ADD COLUMN effort_source_revision BIGINT NOT NULL DEFAULT 1 AFTER tool_set_id,ADD CHECK(effort_source_revision>0 AND effort_source_revision<=settings_revision),ADD COLUMN previous_reasoning_effort VARCHAR(6) AFTER effort_source_revision,ADD CHECK(previous_reasoning_effort IS NULL OR (previous_reasoning_effort='none' OR previous_reasoning_effort='low' OR previous_reasoning_effort='medium' OR previous_reasoning_effort='high' OR previous_reasoning_effort='xhigh' OR previous_reasoning_effort='max')),ADD COLUMN effort_update TINYINT NOT NULL DEFAULT 0 AFTER previous_reasoning_effort,ADD CHECK(effort_update IN (0,1) AND (effort_update=0 OR reasoning_effort IS NOT NULL)),ADD COLUMN previous_effort_override VARCHAR(6) AFTER effort_update,ADD CHECK(previous_effort_override IS NULL OR (previous_effort_override='none' OR previous_effort_override='low' OR previous_effort_override='medium' OR previous_effort_override='high' OR previous_effort_override='xhigh' OR previous_effort_override='max'))",
            "UPDATE model_operation o JOIN model_effort_before_66 frozen ON frozen.operation_id=o.operation_id SET o.effort_source_revision=frozen.effort_source_revision,o.previous_reasoning_effort=frozen.previous_reasoning_effort,o.effort_update=frozen.effort_update,o.previous_effort_override=frozen.previous_effort_override",
            "DROP TABLE model_effort_before_66",
            "CREATE UNIQUE INDEX model_operation_effort_source ON model_operation(operation_id,session_ref,effort_source_revision)",
            "CREATE TABLE session_change_66(\n session_ref VARCHAR(6) NOT NULL,\n position BIGINT NOT NULL,\n ordinal BIGINT NOT NULL,\n revision BIGINT NOT NULL,\n field VARCHAR(24) NOT NULL,\n changed_at BIGINT NOT NULL,\n provider_text TEXT,\n refused_operation_id BIGINT,\n PRIMARY KEY(session_ref,position,ordinal),\n UNIQUE(session_ref,revision,field),\n INDEX session_change_refused_operation(refused_operation_id,session_ref,revision),\n FOREIGN KEY(session_ref) REFERENCES session(session_ref),\n FOREIGN KEY(session_ref,revision) REFERENCES session_revision(session_ref,revision),\n CHECK(position>0),\n CHECK(ordinal>=0),\n CHECK(revision>1),\n CHECK((field='provider' OR field='model' OR field='instructions' OR field='tools' OR field='loaded_tools' OR field='permission_mode' OR field='output_schema' OR field='compaction_trigger' OR field='output_reservation' OR field='reasoning_effort' OR field='label' OR field='reasoning_effort_refused')),\n CHECK(changed_at>0),\n CHECK(provider_text IS NULL OR OCTET_LENGTH(provider_text)<=520),\n FOREIGN KEY(refused_operation_id,session_ref,revision) REFERENCES model_operation(operation_id,session_ref,effort_source_revision),\n CHECK((field='reasoning_effort_refused')=(provider_text IS NOT NULL)),\n CHECK((field='reasoning_effort_refused')=(refused_operation_id IS NOT NULL))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO session_change_66(session_ref,position,ordinal,revision,field,changed_at) SELECT session_ref,position,ordinal,revision,field,changed_at FROM session_change",
            "DROP TABLE session_change",
            "RENAME TABLE session_change_66 TO session_change",
            "UPDATE store_meta SET meta_value='13' WHERE meta_key='wire_version' AND meta_value='12'",
        },
    },
    .{
        .from = 66,
        .sqlite = &.{
            "ALTER TABLE session_forward RENAME TO session_forward_before_67",
            "CREATE TABLE session_forward(\n forward_id INTEGER PRIMARY KEY NOT NULL CHECK(forward_id>0),\n target_ref TEXT NOT NULL REFERENCES session(session_ref),\n child_ref TEXT NOT NULL REFERENCES session(session_ref),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 2),\n source_id INTEGER NOT NULL CHECK(source_id>0),\n position INTEGER CHECK(position IS NULL OR position>0),\n ordinal INTEGER NOT NULL CHECK(ordinal=0),\n delivered_at INTEGER CHECK(delivered_at IS NULL OR delivered_at>0),\n message_delivered INTEGER CHECK(message_delivered IS NULL OR message_delivered IN (0,1)),\n suppress_message INTEGER NOT NULL DEFAULT 0 CHECK(suppress_message IN (0,1)),\n UNIQUE(target_ref,kind,source_id),\n CHECK((position IS NULL)=(delivered_at IS NULL)),\n CHECK(target_ref<>child_ref)\n) STRICT",
            "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) SELECT f.forward_id,f.target_ref,f.child_ref,f.kind,f.source_id,f.position,f.ordinal,f.delivered_at,e.delivered,COALESCE(e.suppress_message,0) FROM session_forward_before_67 f JOIN session child ON child.session_ref=f.child_ref LEFT JOIN session_ending_owed e ON f.kind=2 AND e.turn_id=f.source_id AND f.target_ref=child.parent_ref",
            "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) SELECT COALESCE((SELECT max(forward_id) FROM session_forward_before_67),0)+ROW_NUMBER() OVER(ORDER BY e.turn_id),child.parent_ref,t.session_ref,2,e.turn_id,NULL,0,NULL,e.delivered,e.suppress_message FROM session_ending_owed e JOIN turn t ON t.turn_id=e.turn_id JOIN session child ON child.session_ref=t.session_ref WHERE child.parent_ref IS NOT NULL AND NOT EXISTS(SELECT 1 FROM session_forward_before_67 f WHERE f.target_ref=child.parent_ref AND f.kind=2 AND f.source_id=e.turn_id)",
            "DROP TABLE session_forward_before_67",
            "DROP TABLE session_ending_owed",
            "CREATE INDEX session_forward_message ON session_forward(message_delivered,source_id)",
            "CREATE INDEX session_forward_open ON session_forward(forward_id) WHERE position IS NULL",
            "CREATE INDEX session_forward_feed ON session_forward(target_ref,position)",
        },
        .mysql = &.{
            "ALTER TABLE session_forward ADD COLUMN message_delivered TINYINT AFTER delivered_at, ADD COLUMN suppress_message TINYINT NOT NULL DEFAULT 0 AFTER message_delivered",
            "ALTER TABLE session_forward ADD CHECK(message_delivered IS NULL OR message_delivered IN (0,1)), ADD CHECK(suppress_message IN (0,1))",
            "UPDATE session_forward f JOIN session child ON child.session_ref=f.child_ref JOIN session_ending_owed e ON f.kind=2 AND e.turn_id=f.source_id AND f.target_ref=child.parent_ref SET f.message_delivered=e.delivered,f.suppress_message=e.suppress_message",
            "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) SELECT COALESCE((SELECT max(forward_id) FROM session_forward),0)+ROW_NUMBER() OVER(ORDER BY e.turn_id),child.parent_ref,t.session_ref,2,e.turn_id,NULL,0,NULL,e.delivered,e.suppress_message FROM session_ending_owed e JOIN turn t ON t.turn_id=e.turn_id JOIN session child ON child.session_ref=t.session_ref WHERE child.parent_ref IS NOT NULL AND NOT EXISTS(SELECT 1 FROM session_forward f WHERE f.target_ref=child.parent_ref AND f.kind=2 AND f.source_id=e.turn_id)",
            "DROP TABLE session_ending_owed",
            "CREATE INDEX session_forward_message ON session_forward(message_delivered,source_id)",
        },
    },
    .{
        .from = 67,
        .sqlite = &.{
            "ALTER TABLE model_operation ADD COLUMN latency_ms INTEGER CHECK(latency_ms IS NULL OR latency_ms>=0)",
            "ALTER TABLE model_operation ADD COLUMN first_event_ms INTEGER CHECK(first_event_ms IS NULL OR first_event_ms>=0)",
        },
        .mysql = &.{
            "ALTER TABLE model_operation ADD COLUMN latency_ms BIGINT CHECK(latency_ms IS NULL OR latency_ms>=0) AFTER previous_effort_override, ADD COLUMN first_event_ms BIGINT CHECK(first_event_ms IS NULL OR first_event_ms>=0) AFTER latency_ms",
        },
    },
    .{
        .from = 68,
        .sqlite = &.{
            "CREATE TEMP TABLE operation_window_backfill(model_id TEXT PRIMARY KEY NOT NULL,context_window INTEGER NOT NULL) STRICT, WITHOUT ROWID",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('@cf/deepseek-ai/deepseek-r1-distill-qwen-32b',80000),('@cf/deepseek-ai/deepseek-v4-flash-0731',1048576),('@cf/deepseek-ai/deepseek-v4-pro-0813',1048576),('@cf/deepseek-ai/deepseek-v4.1-flash-1017',1048576),('@cf/google/gemma-4-26b-a4b-it',256000),('@cf/ibm-granite/granite-4.0-h-micro',131000),('@cf/meta/llama-3.1-8b-instruct-fp8',32000),('@cf/meta/llama-3.2-1b-instruct',60000),('@cf/meta/llama-3.2-3b-instruct',80000),('@cf/meta/llama-3.3-70b-instruct-fp8-fast',24000),('@cf/meta/llama-4-scout-17b-16e-instruct',131000),('@cf/meta/llama-guard-3-8b',131072),('@cf/moonshotai/kimi-k2.6',262144),('@cf/moonshotai/kimi-k2.7-code',262144),('@cf/nvidia/nemotron-3-120b-a12b',256000),('@cf/qwen/qwen2.5-coder-32b-instruct',32768),('@cf/qwen/qwen3-30b-a3b-fp8',32768),('@cf/qwen/qwen3.8-27b',262144),('@cf/qwen/qwq-32b',24000),('@cf/zai-org/glm-4.7-flash',131072),('@cf/zai-org/glm-5.2',262144),('@cf/zai-org/glm-5.3',1048576),('@cf/zai-org/glm-5.3-flash',1048576),('Agents-A1',262000),('Beam-1.0-501B-A23B',1048576),('ByteDance-Seed/Seed-OSS-36B-Instruct',262000),('ByteDance/Seed-2.0-code',256000),('ByteDance/Seed-2.0-mini',256000),('ByteDance/Seed-2.0-pro',256000),('DeepSeek-V3.1',131072),('DeepSeek-V3.2',32768),('DeepSeek-V4-Flash',1048576),('DeepSeek-V4-Flash-0731',1000000),('DeepSeek-V4-Flash-Vision-Exp',1000000),('DeepSeek-V4-Pro',1000000),('DeepSeek-V4-Pro-0813',1000000),('DeepSeek-V4.1-Flash',1048576),('Doctor-Shotgun/MS3.2-24B-Magnum-Diamond',32768),('EVA-UNIT-01/EVA-LLaMA-3.33-70B-v0.0',32768),('EVA-UNIT-01/EVA-LLaMA-3.33-70B-v0.1',32768),('EVA-UNIT-01/EVA-Qwen2.5-32B-v0.2',16384),('EVA-UNIT-01/EVA-Qwen2.5-72B-v0.2',16384),('Envoid/Llama-3.05-NT-Storybreaker-Ministral-70B',16384),('Envoid/Llama-3.05-Nemotron-Tenyxchat-Storybreaker-70B',16384),('GLM-4.6-Derestricted-v5',131072),('GLM-4.7',204800),('GLM-5',204800),('GLM-5.1',202752),('GLM-5.2',1048576),('GLM-5.3',1000000),('GLM-5.3-Flash',262144),('GalrionSoftworks/MN-LooseCannon-12B-v1',16384),('Gemma-4-26B-A4B-MeroMero',262144),('Gemma-4-26B-A4B-MeroMero:thinking',262144),('Gemma-4-31B-Agares-v1',262144),('Gemma-4-31B-Animus-V14.1',262144),('Gemma-4-31B-AssGuard',262144),('Gemma-4-31B-Claude-4.6-Opus-Reasoning-Distilled',262144),('Gemma-4-31B-Cognitive-Unshackled',262144),('Gemma-4-31B-Dark-Gemistry',262144),('Gemma-4-31B-DarkIdol',262144),('Gemma-4-31B-Fabled',262144),('Gemma-4-31B-GarnetV2',262144),('Gemma-4-31B-Gembrain-X-Core',262144),('Gemma-4-31B-Gembrain-uncensored-heretic',262144),('Gemma-4-31B-IT',262144),('Gemma-4-31B-Isometry-RP',262144),('Gemma-4-31B-K1-v5',262144),('Gemma-4-31B-MeroMero',262144),('Gemma-4-31B-MeroMero-v2',262144),('Gemma-4-31B-MeroMero-v2:thinking',262144),('Gemma-4-31B-Novelist',262144),('Gemma-4-31B-Queen',262144),('Gemma-4-31B-SDFT-Heretic-RP',262144),('Gemma-4-31B-StyleTune',262144),('Gryphe/MythoMax-L2-13b',4096),('Hy3',202752),('Inferact/Qwen3.8-2.4T-A95B-NVFP4',262144),('Intel/Qwen3-Coder-480B-A35B-Instruct-int4-mixed-ar',106000),('KBLab/kb-whisper-large',448),('Kimi-K2.5',262144),('Kimi-K2.6',262144),('Kimi-K2.7-Code',262144),('Kimi-K3',1048576),('Kloker',200000),('Kloker-Integration-Architect',200000),('Kloker-Integration-Developer',200000),('LatitudeGames/Wayfarer-Large-70B-Llama-3.3',32768),('LiquidAI/LFM2-24B-A2B',32768),('LongCat-2.0',1048576),('LongCat-2.5-Preview',1048576),('MarinaraSpaghetti/NemoMix-Unleashed-12B',32768),('Meta-Llama-3.3-70B-Instruct',131072),('Meta-Llama-3_1-8B-Instruct-GGUF',131072),('MiMo-V2.6-Flash',1048576),('MiniCPM-V-4.7-1B',262144),('MiniCPM-V-4.7-35B-A3B',262144),('MiniCPM5-2B',131072),('MiniMax-M1',1000000),('MiniMax-M2',204800)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('MiniMax-M2.1',204800),('MiniMax-M2.5',204800),('MiniMax-M2.5-highspeed',204800),('MiniMax-M2.7',204800),('MiniMax-M2.7-highspeed',204800),('MiniMax-M3',1048576),('MiniMax-M3.1-Flash',1000000),('MiniMax-M3.1-Flash-Preview',1000000),('MiniMax/MiniMax-M2.7',204800),('MiniMaxAI/MiniMax-M1-80k',1000000),('MiniMaxAI/MiniMax-M2',204800),('MiniMaxAI/MiniMax-M2.1',204800),('MiniMaxAI/MiniMax-M2.5',197000),('MiniMaxAI/MiniMax-M2.7',196608),('MiniMaxAI/MiniMax-M3',1048576),('MiniMaxAI/MiniMax-M3.1-Flash',1048576),('NeverSleep/Lumimaid-v0.2-70B',16384),('NousResearch/Hermes-4-405B',131072),('Ornith-1.0-35B-FP8',262000),('PaddlePaddle/PaddleOCR-VL-1.5',16384),('Pro/deepseek-ai/DeepSeek-R1',164000),('Pro/deepseek-ai/DeepSeek-V3',164000),('Pro/deepseek-ai/DeepSeek-V3.1-Terminus',164000),('Pro/deepseek-ai/DeepSeek-V3.2',164000),('Pro/moonshotai/Kimi-K2.5',262000),('Pro/moonshotai/Kimi-K2.6',262000),('Pro/zai-org/GLM-5',205000),('Pro/zai-org/GLM-5.1',205000),('Qwen/QwQ-32B',32768),('Qwen/Qwen2.5-72B-Instruct',33000),('Qwen/Qwen2.5-7B-Instruct',33000),('Qwen/Qwen2.5-7B-Instruct-Turbo',32768),('Qwen/Qwen2.5-Coder-32B-Instruct',131072),('Qwen/Qwen2.5-VL-32B-Instruct',32000),('Qwen/Qwen3-14B',131000),('Qwen/Qwen3-235B-A22B',40960),('Qwen/Qwen3-235B-A22B-Instruct-2507',262144),('Qwen/Qwen3-235B-A22B-Instruct-2507-tput',262144),('Qwen/Qwen3-235B-A22B-Thinking-2507',262144),('Qwen/Qwen3-30B-A3B',40960),('Qwen/Qwen3-30B-A3B-Instruct-2507',262144),('Qwen/Qwen3-30B-A3B-Thinking-2507',262144),('Qwen/Qwen3-32B',131000),('Qwen/Qwen3-8B',131000),('Qwen/Qwen3-Coder-30B-A3B-Instruct',262144),('Qwen/Qwen3-Coder-480B-A35B-Instruct',262000),('Qwen/Qwen3-Coder-480B-A35B-Instruct-FP8',262144),('Qwen/Qwen3-Coder-480B-A35B-Instruct-Turbo',262144),('Qwen/Qwen3-Coder-Next',262144),('Qwen/Qwen3-Coder-Next-FP8',262144),('Qwen/Qwen3-Embedding-0.6B',32768),('Qwen/Qwen3-Embedding-4B',32768),('Qwen/Qwen3-Embedding-8B',32768),('Qwen/Qwen3-Max',256000),('Qwen/Qwen3-Next-80B-A3B-Instruct',262144),('Qwen/Qwen3-Reranker-0.6B',40960),('Qwen/Qwen3-Reranker-4B',32000),('Qwen/Qwen3-VL-235B-A22B-Instruct',131072),('Qwen/Qwen3-VL-235B-A22B-Instruct-FP8',218000),('Qwen/Qwen3-VL-235B-A22B-Thinking',131072),('Qwen/Qwen3-VL-30B-A3B-Instruct',16384),('Qwen/Qwen3-VL-30B-A3B-Thinking',262000),('Qwen/Qwen3-VL-32B-Instruct',262000),('Qwen/Qwen3-VL-32B-Thinking',262000),('Qwen/Qwen3-VL-8B-Instruct',262000),('Qwen/Qwen3-VL-Embedding-8B',32000),('Qwen/Qwen3.5-122B-A10B',262144),('Qwen/Qwen3.5-122B-A10B-FP8',200000),('Qwen/Qwen3.5-27B',262144),('Qwen/Qwen3.5-35B-A3B',262144),('Qwen/Qwen3.5-35B-A3B-Base',65536),('Qwen/Qwen3.5-397B-A17B',262144),('Qwen/Qwen3.5-397B-A17B-FP8',200000),('Qwen/Qwen3.5-397B-A17B-TEE',262144),('Qwen/Qwen3.5-397B-A17B:peft:262144',262144),('Qwen/Qwen3.5-4B',65536),('Qwen/Qwen3.5-4B:peft:262144',262144),('Qwen/Qwen3.5-9B',262144),('Qwen/Qwen3.5-9B-Base',65536),('Qwen/Qwen3.5-Plus',1000000),('Qwen/Qwen3.6-27B',262144),('Qwen/Qwen3.6-27B-TEE',262144),('Qwen/Qwen3.6-35B-A3B',262144),('Qwen/Qwen3.6-35B-A3B-FP8',262144),('Qwen/Qwen3.6-35B-A3B:peft:262144',262144),('Qwen/Qwen3.6-Plus',1000000),('Qwen/Qwen3.7-Max',1000000),('Qwen/Qwen3.8-2.4T-A95B',1049000),('Qwen/Qwen3.8-27B',262144),('Qwen/Qwen3.8-27B-FP8',262144),('Qwen/Qwen3.8-27B-TEE',262144),('Qwen/Qwen3.8-27B-abliterated',262144),('Qwen/Qwen3.8-27B:peft:262144',262144),('Qwen/Qwen3.8-Flash',1048575),('Qwen/Qwen3.8-Max',262144),('Qwen/Qwen3.8-Max-0902',1000000),('Qwen/Qwen3.8-Omni-Flash',1000000),('Qwen3-Coder-Next-FP8',256144),('Qwen3-Coder-Next-FP8-no-thinking',260000),('Qwen3-Embedding-8B',32768)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('Qwen3-Next-80B-A3B-Instruct',129024),('Qwen3-Next-80B-A3B-Thinking',262144),('Qwen3-VL-235B-A22B-Instruct',129024),('Qwen3-VL-235B-A22B-Thinking',131072),('Qwen3.5-122B-A10B',262144),('Qwen3.5-27B',262144),('Qwen3.5-27B-Blossom-V6.4-Derestricted',262144),('Qwen3.5-27B-BlueStar-v3-Derestricted',262144),('Qwen3.5-27B-Claude-4.6-Opus-Reasoning-Distilled-Derestricted',262144),('Qwen3.5-27B-Claude-4.6-Opus-Reasoning-Distilled-Derestricted-Lite',262144),('Qwen3.5-27B-Queen-Derestricted',262144),('Qwen3.5-35B-A3B',262144),('Qwen3.5-397B-A17B',262144),('Qwen3.6-27B-FP8',262144),('Qwen3.6-35B-A3B-FP8',262000),('Qwen3.6-35B-A3B-fp8-no-thinking',262000),('Qwen3.6-Flash',1000000),('Qwen3.8-27B',131072),('Qwen3.8-Flash',1000000),('Qwen3.8-Flash-Next',262144),('Qwen3.8-Max',1000000),('Qwen3_5-9B-MLX-4bit',32768),('Qwen3_5-9B-Q4_K_M',32768),('ReadyArt/MS3.2-The-Omega-Directive-24B-Unslop-v2.0',32768),('Sao10K/L3-8B-Stheno-v3.2',16384),('Sao10K/L3.1-70B-Euryale-v2.2',20480),('Sao10K/L3.1-70B-Hanami-x1',32768),('Sao10K/L3.3-70B-Euryale-v2.3',20480),('Steelskull/L3.3-Cu-Mai-R1-70b',32768),('Steelskull/L3.3-Electra-R1-70b',32768),('Steelskull/L3.3-MS-Nevoria-70b',32768),('Steelskull/L3.3-Nevoria-R1-70b',32768),('TEE/deepseek-v3.2',164000),('TEE/deepseek-v4.1-flash',1048576),('TEE/gemma-4-26b-a4b-uncensored',65536),('TEE/gemma-4-31b-it',262144),('TEE/gemma4-31b',262144),('TEE/gemma4-31b:thinking',262144),('TEE/glm-5.1',202752),('TEE/glm-5.1-thinking',202752),('TEE/glm-5.2',1048576),('TEE/glm-5.2:thinking',1048576),('TEE/glm-5.3',1048576),('TEE/glm-5.3-flash',1048576),('TEE/gpt-oss-120b',131072),('TEE/kimi-k2.6',262144),('TEE/kimi-k3',1048576),('TEE/qwen2.5-vl-72b-instruct',65536),('TEE/qwen3.5-27b',262144),('TEE/qwen3.5-397b-a17b',262144),('TEE/qwen3.6-27b',262144),('TEE/qwen3.6-35b-a3b',262144),('TEE/qwen3.8-27b',262144),('TheDrummer/Anubis-70B-v1',65536),('TheDrummer/Anubis-70B-v1.1',32000),('TheDrummer/Artemis-v1.1',262144),('TheDrummer/Cydonia-24B-v2',32768),('TheDrummer/Cydonia-24B-v4',32768),('TheDrummer/Cydonia-24B-v4.1',131072),('TheDrummer/Cydonia-24B-v4.3',131072),('TheDrummer/Magidonia-24B-v4.3',32768),('TheDrummer/Rocinante-12B-v1.1',16384),('TheDrummer/UnslopNemo-12B-v4.1',8192),('TheDrummer/skyfall-36b-v2',32768),('VongolaChouko/Starcannon-Unleashed-12B-v1.0',16384),('XiaomiMiMo/MiMo-V2-Flash',262144),('XiaomiMiMo/MiMo-V2.5',262144),('XiaomiMiMo/MiMo-V2.5-Pro',1048576),('XiaomiMiMo/MiMo-V2.6-Flash',1048576),('XiaomiMiMo/MiMo-V2.6-Pro',1048576),('ZhipuAI/GLM-4.5',131072),('ZhipuAI/GLM-4.6',202752),('abacusai/Dracarys-72B-Instruct',32768),('abliterated-model',150000),('abliterated-model-large',1000000),('abliterated-model-large-v2',1000000),('abliteration-abliterated-model-large-flash',1000000),('abliteration-abliterated-model-large-v2',1000000),('abliteration-ai/abliterated-model',262144),('abliteration-ai/abliterated-model-large',1000000),('abliteration-ai/abliterated-model-large-flash',1048576),('abliteration-ai/abliterated-model-large-v2',1048576),('accounts/fireworks/models/deepseek-v4p1-flash',1000000),('accounts/fireworks/models/deepseek-v4p1-flash-1017',1000000),('accounts/fireworks/models/ember-1',1048576),('accounts/fireworks/models/glm-5p3',1048573),('accounts/fireworks/models/glm-5p3-flash',1048573),('accounts/fireworks/models/gpt-oss-120b',131072),('accounts/fireworks/models/inkling',1048576),('accounts/fireworks/models/kimi-k3',1048576),('accounts/fireworks/models/minimax-m3',512000),('accounts/fireworks/models/minimax-m3p1-flash',1000000),('accounts/fireworks/models/muse-spark-open',1048576),('accounts/fireworks/models/nemotron-3-ultra-nvfp4',262144),('accounts/fireworks/models/nemotron-lightning-3p5-30b-a3b',262144),('accounts/fireworks/models/qwen3p8-2p4t-a95b',262144),('accounts/fireworks/models/qwen3p8-max',262144),('accounts/fireworks/routers/deepseek-flash-latest',1000000),('accounts/fireworks/routers/deepseek-v4p1-flash-1017-spot',1000000),('accounts/fireworks/routers/deepseek-v4p1-flash-spot',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('accounts/fireworks/routers/glm-5p3-fast',1048572),('accounts/fireworks/routers/glm-5p3-spot',1048573),('accounts/fireworks/routers/glm-fast-latest',1048572),('accounts/fireworks/routers/glm-flash-latest',1048573),('accounts/fireworks/routers/glm-latest',1048573),('accounts/fireworks/routers/kimi-fast-latest',1048576),('accounts/fireworks/routers/kimi-k3-fast',1048576),('accounts/fireworks/routers/kimi-k3-spot',1048576),('accounts/fireworks/routers/kimi-latest',1048576),('accounts/fireworks/routers/minimax-latest',512000),('accounts/fireworks/routers/qwen-max-latest',262144),('agent-max',1000000),('agent-prime',196608),('agnes-2.0-flash',512000),('agnes-2.5-flash',512000),('agnes-2.5-pro-alpha',1000000),('agnes-3.0-flash',512000),('aion-labs-aion-3-5',262144),('aion-labs-aion-3-5-mini',262144),('aion-labs/aion-2.0',131072),('aion-labs/aion-3.0',131072),('aion-labs/aion-3.0-mini',131072),('aion-labs/aion-3.5',262144),('aion-labs/aion-3.5-mini',262144),('aion-labs/aion-rp-llama-3.1-8b',32768),('aisingapore/gemma-sea-lion-v4-27b-it',131072),('aisingapore/qwen-sea-lion-v4-32b-it',131072),('aleph-alpha/kolibri-1',1048576),('alibaba/deepseek-v4-flash',1000000),('alibaba/deepseek-v4-pro',1000000),('alibaba/deepseek-v4.1-flash',1000000),('alibaba/deepseek-v4.1-flash-1017',1000000),('alibaba/glm-5',202752),('alibaba/glm-5.2',1000000),('alibaba/glm-5.3',1048576),('alibaba/kimi-k2.5',262144),('alibaba/kimi-k3',1048576),('alibaba/qwen-3-14b',40960),('alibaba/qwen-3-235b',262144),('alibaba/qwen-3-30b',40960),('alibaba/qwen-flash',1000000),('alibaba/qwen-max',32768),('alibaba/qwen-plus',131072),('alibaba/qwen-plus-latest',1000000),('alibaba/qwen3-coder',262144),('alibaba/qwen3-coder-30b-a3b',262144),('alibaba/qwen3-coder-480b-a35b-instruct',262000),('alibaba/qwen3-coder-flash',997952),('alibaba/qwen3-coder-next',256000),('alibaba/qwen3-embedding-0.6b',32768),('alibaba/qwen3-embedding-4b',32768),('alibaba/qwen3-embedding-8b',32768),('alibaba/qwen3-max',262144),('alibaba/qwen3-max-thinking',256000),('alibaba/qwen3-next-80b-a3b-instruct',262114),('alibaba/qwen3-next-80b-a3b-thinking',262144),('alibaba/qwen3-vl-instruct',262144),('alibaba/qwen3-vl-plus',262144),('alibaba/qwen3.5-122b-a10b',262144),('alibaba/qwen3.5-27b',262144),('alibaba/qwen3.5-35b-a3b',262144),('alibaba/qwen3.5-397b-a17b',262144),('alibaba/qwen3.5-flash',1000000),('alibaba/qwen3.5-plus',1000000),('alibaba/qwen3.6-27b',256000),('alibaba/qwen3.6-35b-a3b',262144),('alibaba/qwen3.6-flash',983616),('alibaba/qwen3.6-plus',983616),('alibaba/qwen3.7-flash',983616),('alibaba/qwen3.7-max',1000000),('alibaba/qwen3.7-plus',1000000),('alibaba/qwen3.8-2.4t-a95b',262144),('alibaba/qwen3.8-27b',1000000),('alibaba/qwen3.8-flash',983616),('alibaba/qwen3.8-max',1000000),('alibaba/qwen3.8-max-0902',991000),('alibaba/qwen3.8-max-prime',1000000),('alibaba/qwen3.8-omni-flash',983616),('alibaba/qwen35-397b-a17b',262144),('alibaba/wan-v2.5-t2v-preview',0),('alibaba/wan-v2.6-i2v',0),('alibaba/wan-v2.6-i2v-flash',0),('alibaba/wan-v2.6-r2v',0),('alibaba/wan-v2.6-r2v-flash',0),('alibaba/wan-v2.6-t2v',0),('alibaba/wan-v2.7-r2v',0),('alibaba/wan-v2.7-t2v',0),('alibaba/wan-v3.0-video',0),('alibaba/wan-v3.0-video-prime',0),('alicloud-deepseek-v4-flash',1000000),('alicloud-deepseek-v4-pro',1000000),('alicloud-glm-5.1',200000),('all-mini-lm-l6-v2',256),('allam-2-7b',4096),('amazon--nova-lite',1000000),('amazon--nova-pro',300000),('amazon--titan-embed-text',8192),('amazon.nova-2-lite-v1:0',1000000),('amazon.nova-lite-v1:0',300000),('amazon.nova-pro-v1:0',300000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('amazon/amazon.nova-lite-v1:0',300000),('amazon/amazon.nova-lite-v1:0@us',300000),('amazon/amazon.nova-pro-v1:0',300000),('amazon/amazon.nova-pro-v1:0@us',300000),('amazon/mistral.voxtral-mini-3b-2507',32768),('amazon/mistral.voxtral-mini-3b-2507@us',32768),('amazon/mistral.voxtral-small-24b-2507',32768),('amazon/mistral.voxtral-small-24b-2507@us',32768),('amazon/moonshot.kimi-k2-thinking',256000),('amazon/moonshotai.kimi-k2.5',262144),('amazon/nova-2-lite',1000000),('amazon/nova-2-lite-v1',1000000),('amazon/nova-lite',300000),('amazon/nova-lite-v1',300000),('amazon/nova-premier-v1',1000000),('amazon/nova-pro',300000),('amazon/nova-pro-v1',300000),('amazon/qwen.qwen3-coder-next',262144),('amazon/titan-embed-text-v2',8192),('amazon/zai.glm-4.7-flash',203000),('amazon/zai.glm-4.7-flash@us',203000),('ambient/large',202752),('ambient/small',101072),('anthracite-org/magnum-v2-72b',16384),('anthracite-org/magnum-v4-72b',32768),('anthropic--claude-3-haiku',200000),('anthropic--claude-4-opus',200000),('anthropic--claude-4-sonnet',200000),('anthropic--claude-4.5-haiku',200000),('anthropic--claude-4.5-opus',200000),('anthropic--claude-4.5-sonnet',200000),('anthropic--claude-4.6-opus',1000000),('anthropic--claude-4.6-sonnet',1000000),('anthropic--claude-4.7-opus',1000000),('anthropic--claude-4.8-opus',1000000),('anthropic-claude-4.5-sonnet',200000),('anthropic-claude-4.6-sonnet',200000),('anthropic-claude-5-sonnet',1000000),('anthropic-claude-5.5-haiku',1000000),('anthropic-claude-fable-5',1000000),('anthropic-claude-fable-5.1',1000000),('anthropic-claude-haiku-4.5',200000),('anthropic-claude-opus-4.5',200000),('anthropic-claude-opus-4.6',200000),('anthropic-claude-opus-4.7',200000),('anthropic-claude-opus-4.8',1000000),('anthropic-claude-opus-5',1000000),('anthropic-claude-opus-5.5',1000000),('anthropic-claude-sonnet-5.5',1000000),('anthropic.claude-fable-5',1000000),('anthropic.claude-fable-5-1',1000000),('anthropic.claude-haiku-4-5-20251001-v1:0',200000),('anthropic.claude-haiku-5-5',1000000),('anthropic.claude-opus-4-1-20250805-v1:0',200000),('anthropic.claude-opus-4-5-20251101-v1:0',200000),('anthropic.claude-opus-4-6-v1',1000000),('anthropic.claude-opus-4-7',1000000),('anthropic.claude-opus-4-8',1000000),('anthropic.claude-opus-5',1000000),('anthropic.claude-opus-5-5',1000000),('anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('anthropic.claude-sonnet-4-6',1000000),('anthropic.claude-sonnet-5',1000000),('anthropic.claude-sonnet-5-5',1000000),('anthropic/claude-fable-5',1000000),('anthropic/claude-fable-5-1',1000000),('anthropic/claude-fable-5.1',1000000),('anthropic/claude-fable-latest',1000000),('anthropic/claude-haiku-3',189096),('anthropic/claude-haiku-3.5',189096),('anthropic/claude-haiku-4-5',200000),('anthropic/claude-haiku-4-5-20251001',200000),('anthropic/claude-haiku-4.5',200000),('anthropic/claude-haiku-4.5:thinking',200000),('anthropic/claude-haiku-5-5',1000000),('anthropic/claude-haiku-5.5',1000000),('anthropic/claude-haiku-latest',1000000),('anthropic/claude-opus-4',192512),('anthropic/claude-opus-4-1-20250805',200000),('anthropic/claude-opus-4-5',200000),('anthropic/claude-opus-4-5-20251101',200000),('anthropic/claude-opus-4-6',200000),('anthropic/claude-opus-4-7',1000000),('anthropic/claude-opus-4-8',1000000),('anthropic/claude-opus-4.1',200000),('anthropic/claude-opus-4.1:thinking',200000),('anthropic/claude-opus-4.1:thinking:1024',200000),('anthropic/claude-opus-4.1:thinking:32768',200000),('anthropic/claude-opus-4.1:thinking:8192',200000),('anthropic/claude-opus-4.5',200000),('anthropic/claude-opus-4.5:thinking',200000),('anthropic/claude-opus-4.6',1000000),('anthropic/claude-opus-4.6:thinking',1000000),('anthropic/claude-opus-4.6:thinking:low',1000000),('anthropic/claude-opus-4.6:thinking:max',1000000),('anthropic/claude-opus-4.6:thinking:medium',1000000),('anthropic/claude-opus-4.7',1000000),('anthropic/claude-opus-4.7:thinking',1000000),('anthropic/claude-opus-4.8',1000000),('anthropic/claude-opus-4.8-fast',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('anthropic/claude-opus-4.8:thinking',1000000),('anthropic/claude-opus-5',1000000),('anthropic/claude-opus-5-5',1000000),('anthropic/claude-opus-5-fast',1000000),('anthropic/claude-opus-5.5',1000000),('anthropic/claude-opus-5.5-fast',1000000),('anthropic/claude-opus-latest',1000000),('anthropic/claude-sonnet-3.5',189096),('anthropic/claude-sonnet-3.5-june',189096),('anthropic/claude-sonnet-3.7',196608),('anthropic/claude-sonnet-4',983040),('anthropic/claude-sonnet-4-5',200000),('anthropic/claude-sonnet-4-5-20250929',200000),('anthropic/claude-sonnet-4-6',200000),('anthropic/claude-sonnet-4.5',1000000),('anthropic/claude-sonnet-4.5:thinking',200000),('anthropic/claude-sonnet-4.6',1000000),('anthropic/claude-sonnet-4.6:thinking',1000000),('anthropic/claude-sonnet-5',1000000),('anthropic/claude-sonnet-5-5',1000000),('anthropic/claude-sonnet-5.5',1000000),('anthropic/claude-sonnet-5.5:thinking',1000000),('anthropic/claude-sonnet-5:thinking',1000000),('anthropic/claude-sonnet-latest',1000000),('apac.amazon.nova-lite-v1:0',300000),('apac.amazon.nova-pro-v1:0',300000),('apac.anthropic.claude-sonnet-4-20250514-v1:0',200000),('apertus-70b',30000),('apodex/apodex-1.1-mini',262144),('arcee-ai/trinity-large-thinking',262144),('arcee_ai/AFM/models/trinity-mini',131072),('arkanecloud/Qwen/Qwen3-235B-A22B-Instruct-2507',262000),('arkanecloud/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('arkanecloud/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('arkanecloud/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('arkanecloud/meta-llama/Llama-3.1-70B-Instruct',131072),('arkanecloud/meta-llama/Llama-3.1-8B-Instruct',131072),('arkanecloud/ministral-14b',32768),('arkanecloud/nvidia/nemotron-3-super-120b-a12b',256000),('arkanecloud/nvidia/nemotron-3-ultra-550b-a55b',512288),('arkanecloud/openai/gpt-oss-120b',131072),('arkanecloud/openai/gpt-oss-20b',131072),('au.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('au.anthropic.claude-haiku-5-5',1000000),('au.anthropic.claude-opus-4-6-v1',1000000),('au.anthropic.claude-opus-4-7',1000000),('au.anthropic.claude-opus-4-8',1000000),('au.anthropic.claude-opus-5',1000000),('au.anthropic.claude-opus-5-5',1000000),('au.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('au.anthropic.claude-sonnet-4-6',1000000),('au.anthropic.claude-sonnet-5',1000000),('au.anthropic.claude-sonnet-5-5',1000000),('auto',1000000),('auto-model',1000000),('auto-model-basic',1000000),('auto-model-premium',1000000),('auto-model-standard',1000000),('auto/mistralai/ministral-14b-2512',262144),('auto/mistralai/ministral-3b-2512',262144),('auto/mistralai/ministral-8b-2512',262144),('auto/mistralai/mistral-large-2512',262144),('auto/mistralai/mistral-large-4',524288),('auto/mistralai/mistral-medium-3.5',262144),('auto/mistralai/mistral-small-2603',256000),('auto/openai/gpt-4.1',1047576),('auto/openai/gpt-4.1-mini',1047576),('auto/openai/gpt-5',400000),('auto/openai/gpt-5-mini',400000),('auto/openai/gpt-5-nano',400000),('auto/openai/gpt-5.2',400000),('auto/openai/gpt-5.4',1050000),('auto/openai/gpt-5.4-mini',400000),('auto/openai/gpt-5.5',1050000),('auto/openai/gpt-5.6-luna',1050000),('auto/openai/gpt-5.6-sol',1050000),('auto/openai/gpt-5.6-terra',1050000),('auto/openai/gpt-6-astra',1050000),('auto/openai/gpt-6-luna',1050000),('auto/openai/gpt-6-sol',1050000),('auto/openai/gpt-6.1-sol',1050000),('auto/openai/gpt-6.1-terra',1050000),('auto/openai/gpt-oss-120b',131072),('auto/openai/gpt-oss-20b',131072),('auto/openai/gpt-oss-safeguard-120b',131072),('auto/openai/gpt-oss-safeguard-20b',131072),('auto/openai/o3',200000),('aws-bedrock/claude-fable-5',1000000),('aws-bedrock/claude-fable-5-1',1000000),('aws-bedrock/claude-haiku-4-5',200000),('aws-bedrock/claude-haiku-4-5-20251001',200000),('aws-bedrock/claude-haiku-5-5',1000000),('aws-bedrock/claude-opus-4-5-20251101',200000),('aws-bedrock/claude-opus-4-6',1000000),('aws-bedrock/claude-opus-4-7',1000000),('aws-bedrock/claude-opus-4-8',1000000),('aws-bedrock/claude-opus-5',1000000),('aws-bedrock/claude-opus-5-5',1000000),('aws-bedrock/claude-sonnet-4-5',200000),('aws-bedrock/claude-sonnet-4-5-20250929',200000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('aws-bedrock/claude-sonnet-4-6',1000000),('aws-bedrock/claude-sonnet-5',1000000),('aws-bedrock/claude-sonnet-5-5',1000000),('aws-bedrock/grok-4-3',1000000),('aws-bedrock/grok-4-6',500000),('aws-bedrock/grok-4-7',524288),('aws-bedrock/kimi-k3',1048576),('aws-bedrock/llama-4-maverick-17b-instruct',8192),('aws-bedrock/llama-4-scout-17b-instruct',8192),('aws-mantle/gpt-5.6-luna',921600),('aws-mantle/gpt-5.6-sol',921600),('aws-mantle/gpt-5.6-terra',921600),('aws-mantle/gpt-6-astra',1050000),('azure-ai-foundry/grok-4-3',20000),('azure-anthropic/claude-fable-5',1000000),('azure-anthropic/claude-fable-5-1',1000000),('azure-anthropic/claude-opus-4-6',1000000),('azure-anthropic/claude-opus-4-7',1000000),('azure-anthropic/claude-opus-4-8',1000000),('azure-anthropic/claude-opus-5',1000000),('azure-anthropic/claude-opus-5-5',1000000),('azure-anthropic/claude-sonnet-5',1000000),('azure-anthropic/claude-sonnet-5-5',1000000),('azure/gpt-4.1',1000000),('azure/gpt-4.1-mini',1000000),('azure/gpt-4.1-nano',1047576),('azure/gpt-4.1-nano@eu',1047576),('azure/gpt-5',400000),('azure/gpt-5-mini',400000),('azure/gpt-5-nano',400000),('azure/gpt-5-pro',400000),('azure/gpt-5.1',400000),('azure/gpt-5.1-codex',400000),('azure/gpt-5.1-codex-max',272000),('azure/gpt-5.1-codex-mini',400000),('azure/gpt-5.2',400000),('azure/gpt-5.2-codex',400000),('azure/gpt-5.3-codex',400000),('azure/gpt-5.4',1050000),('azure/gpt-5.4-mini',400000),('azure/gpt-5.4-nano',400000),('azure/gpt-5.4-pro',1050000),('azure/gpt-5.5',1050000),('azure/gpt-5.6-luna',1050000),('azure/gpt-5.6-sol',1050000),('azure/gpt-5.6-terra',1050000),('azure/gpt-6-astra',1050000),('azure/gpt-6-luna',1050000),('azure/gpt-6-sol',1050000),('azure/gpt-6.1-sol',1050000),('azure/gpt-6.1-terra',1050000),('azure/gpt-oss-120b',131072),('azure/grok-4-3',200000),('baai/bge-m3',8192),('baai/bge-reranker-v2-m3',8000),('baichuan/baichuan-m2-32b',131072),('baidu/cobuddy',131072),('baidu/deepseek-v4-flash',1048576),('baidu/deepseek-v4-pro',1048576),('baidu/deepseek-v4.1-flash',1048576),('baidu/deepseek-v4.1-flash-1017',1048576),('baidu/ernie-4.5-21B-a3b',120000),('baidu/ernie-4.5-300b-a47b-paddle',123000),('baidu/ernie-4.5-vl-424b-a47b',123000),('baidu/glm-5.1',202752),('baidu/glm-5.2',1048576),('baidu/glm-5.3',1048576),('baidu/glm-5.3-flash',1048576),('baidu/kimi-k3',1048576),('bailian/qwen-flash',1000000),('bailian/qwen-max',32768),('bailian/qwen-plus',1000000),('bailian/qwen-vl-max',131072),('bailian/qwen3-coder-flash',1000000),('bailian/qwen3-coder-next',262144),('bailian/qwen3-coder-plus',1048576),('bailian/qwen3-max',262144),('bailian/qwen3.5-122b-a10b',256000),('bailian/qwen3.5-27b',262144),('bailian/qwen3.5-35b-a3b',262144),('bailian/qwen3.5-397b-a17b',256000),('bailian/qwen3.5-flash',1000000),('bailian/qwen3.5-plus',1000000),('bailian/qwen3.6-27b',256000),('bailian/qwen3.6-flash',1000000),('bailian/qwen3.6-max-preview',262144),('bailian/qwen3.6-plus',1000000),('bailian/qwen3.7-max',1000000),('bailian/qwen3.7-plus',1000000),('bailian/qwen3.8-27b',1131072),('bailian/qwen3.8-flash',1000000),('bailian/qwen3.8-max',1000000),('bailian/qwen3.8-max-0902',1000000),('baseten/Kimi-K2-Instruct-FP4',131072),('beam',1048576),('beam-free',1048576),('bee-brood',262144),('bee-buzz',262144),('bee-cell',131072),('bee-comb',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('bee-hive',262144),('bee-swarm',1000000),('bfl/flux-2-flex',0),('bfl/flux-2-klein-4b',0),('bfl/flux-2-klein-9b',0),('bfl/flux-2-max',67300),('bfl/flux-2-pro',67300),('bfl/flux-3-image',0),('bfl/flux-3-image-klein',0),('bfl/flux-3-video',0),('bfl/flux-kontext-max',512),('bfl/flux-kontext-pro',512),('bfl/flux-pro-1.0-fill',512),('bfl/flux-pro-1.1',512),('bfl/flux-pro-1.1-ultra',512),('bge-m3',8192),('bge-multilingual-gemma2',8191),('bge-reranker-v2-m3',8192),('bge_multilingual_gemma2',8000),('big-pickle',200000),('black-forest-labs/FLUX.2-klein-4B',0),('black-forest-labs/flux.1-dev',0),('black-forest-labs/flux_1-kontext-dev',0),('black-forest-labs/flux_1-schnell',0),('black-forest-labs/flux_2-klein-4b',0),('brick-complexity-pro',100000),('brick-v1-beta',100000),('bytedance-pro-latest',262144),('bytedance-seed/seed-1.6',262144),('bytedance-seed/seed-1.6-flash',262144),('bytedance-seed/seed-2-1-turbo',262144),('bytedance-seed/seed-2.0-code',262144),('bytedance-seed/seed-2.0-lite',262144),('bytedance-seed/seed-2.0-mini',262144),('bytedance/deepseek-v3.2',131072),('bytedance/deepseek-v4-flash',1048576),('bytedance/deepseek-v4-pro',1048576),('bytedance/dola-seed-2.0-code',256000),('bytedance/dola-seed-2.0-code-preview',131072),('bytedance/dola-seed-2.0-lite',256000),('bytedance/dola-seed-2.0-mini',256000),('bytedance/dola-seed-2.0-pro',256000),('bytedance/doubao-seed-1.8',256000),('bytedance/doubao-seed-2.0-code',256000),('bytedance/doubao-seed-2.0-lite',256000),('bytedance/doubao-seed-2.0-mini',256000),('bytedance/doubao-seed-2.0-pro',256000),('bytedance/doubao-seed-2.1-pro',256000),('bytedance/doubao-seed-2.1-turbo',256000),('bytedance/doubao-seed-code',256000),('bytedance/glm-4.7',200000),('bytedance/glm-5.2',1024000),('bytedance/seed-1-6-250615',256000),('bytedance/seed-1-6-250915',256000),('bytedance/seed-1-6-flash-250715',256000),('bytedance/seed-1-8-251228',256000),('bytedance/seed-1.6',256000),('bytedance/seed-1.8',256000),('bytedance/seed-2-0-code-preview-260328',262144),('bytedance/seed-2-0-lite-260428',262144),('bytedance/seed-2-0-mini-260428',262144),('bytedance/seed-2-0-pro-260328',262144),('bytedance/seed-2.1-turbo',262144),('bytedance/seedance-2',4096),('bytedance/seedance-2.0',0),('bytedance/seedance-2.0-fast',0),('bytedance/seedance-2.0-mini',0),('bytedance/seedance-2.5',0),('bytedance/seedance-v1.0-pro',0),('bytedance/seedance-v1.0-pro-fast',0),('bytedance/seedance-v1.5-pro',0),('bytedance/seedream-4.0',0),('bytedance/seedream-4.5',0),('bytedance/seedream-5.0-lite',0),('bytedance/seedream-5.0-pro',0),('c4ai-aya-vision-32b',16000),('ca.amazon.nova-lite-v1:0',300000),('callstack/apex',262144),('canopylabs/orpheus-arabic-saudi',4000),('canopylabs/orpheus-v1-english',4000),('canopywave/deepseek-v4-flash',1000000),('canopywave/deepseek-v4-pro',1000000),('canopywave/glm-5.2',200000),('canopywave/kimi-k2.6',262144),('canopywave/kimi-k3',1048576),('cat-jam-free',1048576),('celeris-1',8192),('cerebras/gpt-oss-120b',131072),('cerebras/llama-3.3-70b-cs',0),('cerebras/qwen-3.8-27b',131072),('cerebras/qwen3-235b-2507-cs',0),('cerebras/qwen3-32b-cs',0),('chatgpt-image-latest',0),('clarifai/main/models/mm-poly-8b',32768),('claude-3-5-haiku',200000),('claude-3-7-sonnet-20250219',200000),('claude-3-haiku-20240307',200000),('claude-3.5-haiku',200000),('claude-3.5-sonnet',200000),('claude-3.5-sonnet-v2',200000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('claude-3.7-sonnet',200000),('claude-4-5-sonnet',200000),('claude-4-6-sonnet',1000000),('claude-4.0-opus',200000),('claude-4.0-sonnet',200000),('claude-4.1-opus',200000),('claude-4.5-haiku',200000),('claude-4.5-opus',200000),('claude-4.5-sonnet',200000),('claude-fable-5',1000000),('claude-fable-5-1',1000000),('claude-fable-5-1@default',1000000),('claude-fable-5.1',1000000),('claude-fable-5.1@eu',1000000),('claude-fable-5@default',1000000),('claude-fable-5@eu',1000000),('claude-haiku-4-5',200000),('claude-haiku-4-5-20251001',200000),('claude-haiku-4-5@20251001',200000),('claude-haiku-4-5@eu',200000),('claude-haiku-4.5',200000),('claude-haiku-5-5',1000000),('claude-haiku-5-5@default',1000000),('claude-haiku-5-5@eu',1000000),('claude-haiku-5.5',1000000),('claude-mythos-5',1000000),('claude-opus-4',200000),('claude-opus-4-1',200000),('claude-opus-4-1-20250805',200000),('claude-opus-4-1-20250805-thinking',200000),('claude-opus-4-1@20250805',200000),('claude-opus-4-20250514',200000),('claude-opus-4-5',200000),('claude-opus-4-5-20251101',200000),('claude-opus-4-5-think',200000),('claude-opus-4-5@20251101',200000),('claude-opus-4-5@eu',200000),('claude-opus-4-6',1000000),('claude-opus-4-6-think',1000000),('claude-opus-4-6@default',1000000),('claude-opus-4-6@eu',1000000),('claude-opus-4-7',1000000),('claude-opus-4-7-think',1000000),('claude-opus-4-7-thinking',1000000),('claude-opus-4-7@default',1000000),('claude-opus-4-7@eu',1000000),('claude-opus-4-8',1000000),('claude-opus-4-8-fast',1000000),('claude-opus-4-8-think',1000000),('claude-opus-4-8@default',1000000),('claude-opus-4-8@eu',1000000),('claude-opus-4.7',200000),('claude-opus-4.8',1000000),('claude-opus-4@20250514',200000),('claude-opus-5',1000000),('claude-opus-5-5',1000000),('claude-opus-5-5-fast',1000000),('claude-opus-5-5@default',1000000),('claude-opus-5-5@eu',1000000),('claude-opus-5-fast',1000000),('claude-opus-5-thinking',1000000),('claude-opus-5.5',1000000),('claude-opus-5@default',1000000),('claude-opus-5@eu',1000000),('claude-opus-latest',1000000),('claude-opus4-5',200000),('claude-opus4-6',1000000),('claude-opus4-7',1000000),('claude-opus4-8',1000000),('claude-sonnet-4',1000000),('claude-sonnet-4-20250514',200000),('claude-sonnet-4-5',200000),('claude-sonnet-4-5-20250929',200000),('claude-sonnet-4-5-20250929-thinking',200000),('claude-sonnet-4-5-think',200000),('claude-sonnet-4-5@20250929',200000),('claude-sonnet-4-5@eu',1000000),('claude-sonnet-4-6',1000000),('claude-sonnet-4-6-think',1000000),('claude-sonnet-4-6-thinking',1000000),('claude-sonnet-4-6@default',1000000),('claude-sonnet-4-6@eu',1000000),('claude-sonnet-4.6',200000),('claude-sonnet-4@20250514',200000),('claude-sonnet-4@eu',1000000),('claude-sonnet-5',1000000),('claude-sonnet-5-5',1000000),('claude-sonnet-5-5@default',1000000),('claude-sonnet-5-5@eu',1000000),('claude-sonnet-5.5',1000000),('claude-sonnet-5@default',1000000),('claude-sonnet-5@eu',1000000),('claudinio',256000),('claudius',256000),('claw-high',1048576),('claw-low',1048576),('claw-medium',1048576),('cline-pass/deepseek-v4-flash',1000000),('cline-pass/deepseek-v4-pro',1000000),('cline-pass/deepseek-v4.1-flash',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('cline-pass/glm-5.2',1000000),('cline-pass/glm-5.3',1000000),('cline-pass/glm-5.3-flash',1000000),('cline-pass/kimi-k2.6',262144),('cline-pass/kimi-k2.7-code',262144),('cline-pass/kimi-k3',1048576),('cline-pass/mimo-v2.5',1048576),('cline-pass/mimo-v2.5-pro',1048576),('cline-pass/mimo-v2.6-flash',1048576),('cline-pass/mimo-v2.6-pro',1048576),('cline-pass/minimax-m3',1048576),('cline-pass/muse-spark-1.3-contributor',1048576),('cline-pass/qwen3.7-max',1000000),('cline-pass/qwen3.7-plus',1000000),('cline-pass/qwen3.8-max',1000000),('cloudflare/@cf/deepseek-ai/deepseek-v4-flash-0731',1048576),('cloudflare/@cf/deepseek-ai/deepseek-v4-pro-0813',1048576),('cloudflare/@cf/deepseek-ai/deepseek-v4.1-flash-1017',1048576),('cloudflare/@cf/meta/llama-3.2-1b-instruct',60000),('cloudflare/@cf/meta/llama-3.2-3b-instruct',80000),('cloudflare/@cf/meta/llama-guard-3-8b',131072),('cloudflare/@cf/qwen/qwen2.5-coder-32b-instruct',32768),('cloudflare/@cf/zai-org/glm-4.7-flash',131072),('cloudflare/deepseek-v4-flash',1048576),('cloudflare/deepseek-v4-pro',1048576),('cloudflare/deepseek-v4.1-flash-1017',1048576),('cloudflare/glm-5.3',1048576),('cloudflare/glm-5.3-flash',1048576),('code-max',1000000),('code-prime',196608),('codestral-2501',256000),('codestral-2508',256000),('codestral-latest',256000),('codex-mini',200000),('coding-glm-5.1',200000),('coding-glm-5.1-free',200000),('coding-glm-5.2-free',1000000),('coding-glm-5.3-flash-free',1000000),('coding-glm-5.3-free',1000000),('coding-minimax-m2.7',204800),('coding-minimax-m2.7-free',204800),('coding-minimax-m2.7-highspeed',204800),('coding-xiaomi-mimo-v2.5',1048576),('coding-xiaomi-mimo-v2.5-pro',1048576),('cohere--command-a-reasoning',256000),('cohere-command-a',131072),('cohere-embed-v3-english',512),('cohere-embed-v3-multilingual',512),('cohere/command-a',256000),('cohere/command-a-03-2025',288000),('cohere/command-a-plus',192000),('cohere/north-mini-code:free',256000),('cohere/rerank-v3.5',4096),('cohere/rerank-v4-fast',32000),('cohere/rerank-v4-pro',32000),('cohere/rerank-v5-fast',32768),('cohere/rerank-v5-pro',32768),('command-a-03-2025',256000),('command-a-reasoning-08-2025',256000),('command-a-translate-08-2025',8000),('consensusprotocol/Qwen3.8-27B',262000),('consensusprotocol/deepseek-v4-flash',1000000),('consensusprotocol/deepseek-v4.1-flash',1048576),('consensusprotocol/gemma-4-31b-it',262144),('consensusprotocol/glm-5.3-flash',1048576),('consensusprotocol/mimo-v2.6-flash',1048576),('consensusprotocol/minimax-m3',1048576),('crouton-alpha-free',1048576),('databricks-claude-haiku-4-5',200000),('databricks-claude-opus-4-1',200000),('databricks-claude-opus-4-5',200000),('databricks-claude-opus-4-6',1000000),('databricks-claude-opus-4-7',1000000),('databricks-claude-sonnet-4',200000),('databricks-claude-sonnet-4-5',200000),('databricks-claude-sonnet-4-6',1000000),('databricks-gemini-2-5-flash',1048576),('databricks-gemini-2-5-pro',1048576),('databricks-gemini-3-1-flash-lite',1048576),('databricks-gemini-3-1-pro',1048576),('databricks-gemini-3-5-flash',1048576),('databricks-gemini-3-flash',1048576),('databricks-gemini-3-pro',1048576),('databricks-glm-5-2',1000000),('databricks-gpt-5',400000),('databricks-gpt-5-1',400000),('databricks-gpt-5-2',400000),('databricks-gpt-5-4',1050000),('databricks-gpt-5-4-mini',400000),('databricks-gpt-5-4-nano',400000),('databricks-gpt-5-5',1050000),('databricks-gpt-5-6-luna',1050000),('databricks-gpt-5-6-sol',1050000),('databricks-gpt-5-6-terra',1050000),('databricks-gpt-5-mini',400000),('databricks-gpt-5-nano',400000),('databricks-gpt-oss-120b',131072),('databricks-gpt-oss-20b',131072),('databricks-kimi-k2-7-code',262144),('databricks/databricks-deepseek-v4-flash-0731',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('databricks/databricks-gpt-oss-120b',131072),('databricks/databricks-gpt-oss-120b@eu',131072),('databricks/databricks-gpt-oss-20b',131072),('databricks/databricks-gpt-oss-20b@eu',131072),('databricks/databricks-qwen3-next-80b-a3b-instruct',262144),('databricks/databricks-qwen3-next-80b-a3b-instruct@eu',262144),('deep-deepseek-v4-flash',1000000),('deep-deepseek-v4-pro',1000000),('deep-research-max-preview-04-2026',131072),('deep-research-preview-04-2026',131072),('deepinfra/ByteDance/Seed-2.0-code',256000),('deepinfra/ByteDance/Seed-2.0-mini',256000),('deepinfra/Gryphe/MythoMax-L2-13b',4096),('deepinfra/NousResearch/Hermes-3-Llama-3.1-405B',131072),('deepinfra/NousResearch/Hermes-3-Llama-3.1-70B',131072),('deepinfra/Qwen/Qwen2.5-7B-Instruct',32768),('deepinfra/Qwen/Qwen3-235B-A22B-Instruct-2507',262144),('deepinfra/Qwen/Qwen3-235B-A22B-Thinking-2507',262144),('deepinfra/Qwen/Qwen3-Coder-480B-A35B-Instruct',262144),('deepinfra/Qwen/Qwen3-Max',256000),('deepinfra/Qwen/Qwen3-Next-80B-A3B-Instruct',262144),('deepinfra/Qwen/Qwen3-VL-235B-A22B-Instruct',262144),('deepinfra/Qwen/Qwen3-VL-30B-A3B-Instruct',262144),('deepinfra/deepseek-ai/DeepSeek-R1',163840),('deepinfra/deepseek-ai/DeepSeek-R1-0528',163840),('deepinfra/deepseek-ai/DeepSeek-V3',163840),('deepinfra/deepseek-ai/DeepSeek-V3-0324',163840),('deepinfra/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('deepinfra/deepseek-ai/DeepSeek-V4-Pro-0813',1048576),('deepinfra/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('deepinfra/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('deepinfra/deepseek-v3.2',160000),('deepinfra/deepseek-v4-flash',1000000),('deepinfra/deepseek-v4-pro',1048576),('deepinfra/deepseek-v4.1-flash',1048576),('deepinfra/deepseek-v4.1-flash-1017',1048576),('deepinfra/gemma-4-26b-a4b-it',262144),('deepinfra/gemma-4-31b-it',262144),('deepinfra/google/gemma-3-12b-it',131072),('deepinfra/google/gemma-3-27b-it',131072),('deepinfra/google/gemma-3-4b-it',131072),('deepinfra/granite-4.2-8b',131072),('deepinfra/ibm-granite/granite-4.2-8b',131072),('deepinfra/ling-3.0-flash',262144),('deepinfra/ling-3.0-flash-vl',131072),('deepinfra/meta-llama/Llama-3.2-11B-Vision-Instruct',131072),('deepinfra/meta-llama/Llama-3.2-3B-Instruct',131072),('deepinfra/meta-llama/Llama-3.3-70B-Instruct',131072),('deepinfra/meta-llama/Llama-Guard-3-8B',131072),('deepinfra/meta-llama/Llama-Guard-4-12B',163840),('deepinfra/meta-models/Muse-Glimmer-30B',131072),('deepinfra/microsoft/WizardLM-2-8x22B',65536),('deepinfra/mimo-v2.6-flash',1048576),('deepinfra/mimo-v2.6-pro',1048576),('deepinfra/mistralai/Mistral-Small-24B-Instruct-2501',32768),('deepinfra/mistralai/Mixtral-8x7B-Instruct-v0.1',32768),('deepinfra/moonshotai/Kimi-K2-Instruct',131072),('deepinfra/moonshotai/Kimi-K2.5',262144),('deepinfra/muse-glimmer-30b',131072),('deepinfra/nemotron-3-super-120b-a12b',262144),('deepinfra/nemotron-3-ultra-550b',262144),('deepinfra/nemotron-3-ultra-550b-a55b',262144),('deepinfra/nvidia/Llama-3.1-Nemotron-70B-Instruct',131072),('deepinfra/nvidia/Nemotron-3-Nano-30B-A3B',262144),('deepinfra/openai/gpt-oss-120b',131072),('deepinfra/openai/gpt-oss-20b',131072),('deepinfra/qwen3-vl-235b-a22b-instruct',262144),('deepinfra/qwen3-vl-30b-a3b-instruct',262144),('deepinfra/qwen3.5-9b',262144),('deepinfra/stepfun-ai/Step-3.5-Flash',262144),('deepinfra/stepfun-ai/Step-3.7-Flash',262144),('deepinfra/stepfun-ai/Step-5-Preview',1048576),('deepinfra/tencent/Hy3',262144),('deepinfra/tencent/Hy4-preview',1048576),('deepinfra/thinkingmachines/Inkling',524288),('deepinfra/thinkingmachines/Inkling-Small',524288),('deepinfra/zai-org/GLM-4.7-Flash',202752),('deepseek-3.2',163840),('deepseek-4-flash',1048576),('deepseek-ai/DeepSeek-OCR',8192),('deepseek-ai/DeepSeek-R1',164000),('deepseek-ai/DeepSeek-V3',164000),('deepseek-ai/DeepSeek-V3-0324',163840),('deepseek-ai/DeepSeek-V3-1',131072),('deepseek-ai/DeepSeek-V3.1',164000),('deepseek-ai/DeepSeek-V3.1-Terminus',164000),('deepseek-ai/DeepSeek-V3.2',164000),('deepseek-ai/DeepSeek-V3.2-Exp',164000),('deepseek-ai/DeepSeek-V3.2-TEE',131072),('deepseek-ai/DeepSeek-V4-Flash',1048575),('deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('deepseek-ai/DeepSeek-V4-Flash-0731-TEE',1048576),('deepseek-ai/DeepSeek-V4-Flash-Vision-Exp',1000000),('deepseek-ai/DeepSeek-V4-Pro',1048576),('deepseek-ai/DeepSeek-V4-Pro-0813',1000000),('deepseek-ai/DeepSeek-V4.1-Flash',1048576),('deepseek-ai/DeepSeek-V4.1-Flash-1017',1000000),('deepseek-ai/DeepSeek-V4.1-Flash-1017-Fast',1048576),('deepseek-ai/DeepSeek-V4.1-Flash-1017-abliterated',1048576),('deepseek-ai/DeepSeek-V4.1-Flash-1017:peft:262144',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('deepseek-ai/DeepSeek-V4.1-Flash-Fast',1048576),('deepseek-ai/DeepSeek-V4.1-Flash:peft:262144',262144),('deepseek-ai/deepseek-ocr/models/DeepSeek-OCR',8192),('deepseek-ai/deepseek-v3.1-maas',163840),('deepseek-ai/deepseek-v3.2-exp',163840),('deepseek-ai/deepseek-v3.2-exp-thinking',163840),('deepseek-ai/deepseek-v3.2-maas',163840),('deepseek-ai/deepseek-v4-flash',1048576),('deepseek-ai/deepseek-v4-flash-0731',1000000),('deepseek-ai/deepseek-v4-pro',1048576),('deepseek-ai/deepseek-v4.1-flash',1048576),('deepseek-ai/deepseek-v4.1-flash-1017',1048576),('deepseek-flash',1048576),('deepseek-ocr-2',8192),('deepseek-pro-latest',1000000),('deepseek-r1-distill-llama-8b',32768),('deepseek-r1-distill-qwen-1-5b',32768),('deepseek-r1-distill-qwen-14b',32768),('deepseek-r1-distill-qwen-32b',32768),('deepseek-r1-distill-qwen-7b',32768),('deepseek-tng-r1t2-chimera',130000),('deepseek-v3-1',131072),('deepseek-v3-2-exp',131072),('deepseek-v3.2',163840),('deepseek-v4-1-flash',1000000),('deepseek-v4-1-flash-1017',1000000),('deepseek-v4-1-flash-1017-uncensored',1000000),('deepseek-v4-1-flash-uncensored',1000000),('deepseek-v4-flash',1000000),('deepseek-v4-flash-0731',1048576),('deepseek-v4-flash-0731-fast',1000000),('deepseek-v4-flash-0731@eu',1048576),('deepseek-v4-flash-flex',1048560),('deepseek-v4-flash-free',200000),('deepseek-v4-flash-ga-260731',1000000),('deepseek-v4-flash-speed',1048560),('deepseek-v4-flash-vision-exp',1000000),('deepseek-v4-flash:free',1000000),('deepseek-v4-pro',1000000),('deepseek-v4-pro-0813',1000000),('deepseek-v4-pro-0813@eu',1048576),('deepseek-v4-pro-fast',1048576),('deepseek-v4-pro-ga-260813',1000000),('deepseek-v4-pro:0813',1048576),('deepseek-v4-pro:free',1000000),('deepseek-v4-pro@eu',1048576),('deepseek-v4.1-flash',1000000),('deepseek-v4.1-flash-1017',1050000),('deepseek-v4.1-flash-1017-abliterated',1048576),('deepseek-v4.1-flash-1017@eu',1048576),('deepseek-v4.1-flash-552b',1048576),('deepseek-v4.1-flash-cyber',1040000),('deepseek-v4.1-flash-fast',1048576),('deepseek-v4.1-flash-flex',1048560),('deepseek-v4.1-flash-free',200000),('deepseek-v4.1-flash:1017',1048576),('deepseek-v4.1-flash:fast',1000000),('deepseek-v4.1-flash@eu',1048576),('deepseek.v3-v1:0',163840),('deepseek.v3.2',163840),('deepseek/deepseek-chat',163840),('deepseek/deepseek-chat-v3-0324',163840),('deepseek/deepseek-chat-v3.1',163840),('deepseek/deepseek-flash',1000000),('deepseek/deepseek-latest',1048576),('deepseek/deepseek-math-v2',160000),('deepseek/deepseek-ocr-2',8192),('deepseek/deepseek-r1-0528',163840),('deepseek/deepseek-r1-turbo',64000),('deepseek/deepseek-reasoner',1000000),('deepseek/deepseek-v3',163840),('deepseek/deepseek-v3-0324',163840),('deepseek/deepseek-v3.1-terminus',163840),('deepseek/deepseek-v3.2',163840),('deepseek/deepseek-v3.2-exp',163840),('deepseek/deepseek-v3.2:thinking',163000),('deepseek/deepseek-v4-flash',1048576),('deepseek/deepseek-v4-flash-0423',1000000),('deepseek/deepseek-v4-flash-0423:thinking',1048576),('deepseek/deepseek-v4-flash-0731',1048576),('deepseek/deepseek-v4-flash-0731-fast',1000000),('deepseek/deepseek-v4-flash-0731:thinking',1048576),('deepseek/deepseek-v4-flash-fast',1000000),('deepseek/deepseek-v4-flash-free',1000000),('deepseek/deepseek-v4-flash-latest',1048576),('deepseek/deepseek-v4-flash-vision-exp',1048576),('deepseek/deepseek-v4-flash:thinking',1048576),('deepseek/deepseek-v4-pro',1048576),('deepseek/deepseek-v4-pro-0423',1000000),('deepseek/deepseek-v4-pro-0813',1048576),('deepseek/deepseek-v4-pro-0813:thinking',1048576),('deepseek/deepseek-v4-pro:thinking',1048576),('deepseek/deepseek-v4.1-flash',1048576),('deepseek/deepseek-v4.1-flash-0910-uncensored',524288),('deepseek/deepseek-v4.1-flash-0910-uncensored:thinking',524288),('deepseek/deepseek-v4.1-flash-1017',1048576),('deepseek/deepseek-v4.1-flash-1017-fast',1048576),('deepseek/deepseek-v4.1-flash-1017-uncensored',1048576),('deepseek/deepseek-v4.1-flash-1017-uncensored:thinking',1048576),('deepseek/deepseek-v4.1-flash-1017:thinking',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('deepseek/deepseek-v4.1-flash-fast',1048576),('deepseek/deepseek-v4.1-flash-uncensored',1048576),('deepseek/deepseek-v4.1-flash-uncensored:thinking',1048576),('deepseek/deepseek-v4.1-flash:thinking',1048576),('deepseek/deepseek_v3',64000),('devstral-2-123b-instruct-2512',200000),('devstral-2512',262144),('devstral-latest',256000),('devstral-latest@eu',256000),('devstral-medium-latest',262144),('dots-studio/dots-3-note-preview:free',512000),('doubao-seed-1-6-251015',256000),('doubao-seed-1-6-flash-250828',256000),('doubao-seed-1-6-thinking-250715',256000),('doubao-seed-1-6-vision-250815',256000),('doubao-seed-1-8-251215',224000),('doubao-seed-1-8-251228',256000),('doubao-seed-1.6',256000),('doubao-seed-1.6-flash',256000),('doubao-seed-1.6-thinking',256000),('doubao-seed-2-0-code-preview',256000),('doubao-seed-2-0-code-preview-260215',262144),('doubao-seed-2-0-lite-260215',256000),('doubao-seed-2-0-lite-260428',256000),('doubao-seed-2-0-mini-260215',256000),('doubao-seed-2-0-mini-260428',256000),('doubao-seed-2-0-pro',256000),('doubao-seed-2-0-pro-260215',256000),('doubao-seed-2-1-pro-260628',256000),('doubao-seed-2-1-turbo-260628',256000),('doubao-seed-2.0-code',256000),('doubao-seed-2.0-lite',256000),('doubao-seed-2.0-mini',256000),('doubao-seed-2.0-pro',256000),('doubao-seed-2.1-turbo',256000),('doubao-seed-character-260628',256000),('doubao-seed-evolving',256000),('dsv4',1048576),('duo-chat-fable-5',1000000),('duo-chat-fable-5-1',1000000),('duo-chat-gpt-5-1',400000),('duo-chat-gpt-5-2',400000),('duo-chat-gpt-5-2-codex',400000),('duo-chat-gpt-5-3-codex',400000),('duo-chat-gpt-5-4',1050000),('duo-chat-gpt-5-4-mini',400000),('duo-chat-gpt-5-4-nano',400000),('duo-chat-gpt-5-5',1050000),('duo-chat-gpt-5-6-luna',1050000),('duo-chat-gpt-5-6-sol',1050000),('duo-chat-gpt-5-6-terra',1050000),('duo-chat-gpt-5-codex',400000),('duo-chat-gpt-5-mini',400000),('duo-chat-gpt-6-1-sol',1050000),('duo-chat-gpt-6-astra',1050000),('duo-chat-gpt-6-luna',1050000),('duo-chat-gpt-6-sol',1050000),('duo-chat-haiku-4-5',200000),('duo-chat-haiku-5-5',1000000),('duo-chat-opus-4-5',200000),('duo-chat-opus-4-6',1000000),('duo-chat-opus-4-7',1000000),('duo-chat-opus-4-8',1000000),('duo-chat-opus-5',1000000),('duo-chat-opus-5-5',1000000),('duo-chat-sonnet-4-5',200000),('duo-chat-sonnet-4-6',1000000),('duo-chat-sonnet-5',1000000),('duo-chat-sonnet-5-5',1000000),('e5-large-v2',512),('echo',262144),('elevenlabs/elevenlabs-music',2000),('elorian/glimpse',262144),('empiriolabs/deepseek-v4-flash-el',1000000),('empiriolabs/deepseek-v4-pro-el',1000000),('entrim/deepseek-v4.1-flash-1017',1048576),('entrim/glm-5.3',1048576),('entrim/glm-5.3-flash',1048576),('ernie-5.1',119000),('ernie-5.1:thinking',119000),('essentialai/Rnj-1-Instruct',32768),('eu.amazon.nova-2-lite-v1:0',1000000),('eu.amazon.nova-lite-v1:0',300000),('eu.amazon.nova-pro-v1:0',300000),('eu.anthropic.claude-fable-5',1000000),('eu.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('eu.anthropic.claude-haiku-5-5',1000000),('eu.anthropic.claude-opus-4-5-20251101-v1:0',200000),('eu.anthropic.claude-opus-4-6-v1',1000000),('eu.anthropic.claude-opus-4-7',1000000),('eu.anthropic.claude-opus-4-8',1000000),('eu.anthropic.claude-opus-5',1000000),('eu.anthropic.claude-opus-5-5',1000000),('eu.anthropic.claude-sonnet-4-20250514-v1:0',200000),('eu.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('eu.anthropic.claude-sonnet-4-6',1000000),('eu.anthropic.claude-sonnet-5',1000000),('eu.anthropic.claude-sonnet-5-5',1000000),('evroc/roc',262144),('exo-free',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('failspy/Meta-Llama-3-70B-Instruct-abliterated-v3.5',8192),('fal-ai/elevenlabs/tts/multilingual-v2',0),('fal-ai/fast-sdxl',0),('fal-ai/flux/schnell',0),('fal-ai/stable-audio-25/text-to-audio',0),('faster-whisper-large-v3',448),('fastgpt',32768),('fastino/GLiNER-2.5-Decide',8192),('fastino/gliguard-LLMGuardrails-300M',8192),('fastino/gliguard-PII-multi',8192),('fastino/gliner2-base-v1',2048),('fastino/gliner2-large-v1',8192),('fastino/gliner2-multi-large-v1',8192),('fastino/gliner2-multi-v1',8192),('fastino/gliner2-privacy-filter-PII-multi',8192),('fastino/gliner2.5-base-v1',4096),('fastino/gliner2.5-multi-v1',4096),('featherless-ai/Qwerky-72B',32000),('fireworks-ai/kimi-k2.5-fw',262144),('fireworks/deepseek-v4.1-flash',1048576),('fireworks/ember-1',1048576),('fireworks/glm-5.2',1000000),('fireworks/glm-5.3',1048576),('fireworks/glm-5.3-flash',1048576),('fireworks/gpt-oss-120b',131072),('fireworks/gpt-oss-20b',131072),('fireworks/kimi-k3',1040384),('fireworks/kimi-k3-fast',1040384),('fireworks_ai/accounts/fireworks/models/ember-1',1048576),('fireworks_ai/accounts/fireworks/models/gpt-oss-120b',131072),('fireworks_ai/accounts/fireworks/models/inkling',1048576),('fireworks_ai/accounts/fireworks/models/muse-spark-open',1048576),('fireworks_ai/gpt-oss-120b',131072),('fish-audio/drama-3',0),('fish-audio/s1',0),('fish-audio/s2-pro',0),('fish-audio/s2.1-pro',0),('fish-audio/transcribe-1',0),('fledge-alpha-free',1048576),('flexai/DeepSeek-V4-Flash-0731',1048576),('flexai/DeepSeek-V4-Flash-0731@eu',1048576),('flexai/DeepSeek-V4.1-Flash-1017',1048576),('flexai/Muse-Glimmer-30B',131072),('flexai/Step-3.7-Flash',262144),('flexai/deepseek-v4-flash',1048576),('flexai/deepseek-v4.1-flash-1017',1048576),('flexai/glm-5.2',1048576),('flexai/glm-5.3-flash',1048576),('flexai/gpt-oss-120b',131072),('flexai/gpt-oss-20b',131072),('flint-40b-free',262144),('fugu',1000000),('fugu-max',1000000),('fugu-ultra',1000000),('fugu-ultra-20260615',1000000),('fugu-ultra-v1-0',1000000),('fugu-ultra-v1-1',1000000),('fugu-ultra-v2-0',1000000),('fugu-ultra-v2.0',1000000),('gemini-2-5-flash',1048576),('gemini-2-5-flash-lite',1048576),('gemini-2.0-flash',1048576),('gemini-2.0-flash-lite',1048576),('gemini-2.0-pro-exp-02-05',2097152),('gemini-2.5-flash',1048576),('gemini-2.5-flash-image',32768),('gemini-2.5-flash-lite',1048576),('gemini-2.5-flash-lite-preview-06-17',1048576),('gemini-2.5-flash-lite-preview-09-2025',1000000),('gemini-2.5-flash-lite-preview-09-2025-thinking',1048576),('gemini-2.5-flash-lite@eu',1048576),('gemini-2.5-flash-nothink',1000000),('gemini-2.5-flash-nothinking',1048576),('gemini-2.5-flash-preview-04-17',1048576),('gemini-2.5-flash-preview-04-17:thinking',1048576),('gemini-2.5-flash-preview-05-20',1048576),('gemini-2.5-flash-preview-05-20:thinking',1048000),('gemini-2.5-flash-preview-09-2025',1000000),('gemini-2.5-flash-preview-09-2025-thinking',1048576),('gemini-2.5-flash-preview-tts',8192),('gemini-2.5-flash-tts',32768),('gemini-2.5-flash@eu',1048576),('gemini-2.5-pro',1048576),('gemini-2.5-pro-exp-03-25',1048576),('gemini-2.5-pro-preview-03-25',1048576),('gemini-2.5-pro-preview-05-06',1048576),('gemini-2.5-pro-preview-06-05',1048576),('gemini-2.5-pro-preview-tts',8192),('gemini-2.5-pro-tts',32768),('gemini-2.5-pro@eu',1048576),('gemini-3-1-flash-lite',1048576),('gemini-3-1-flash-tts',8192),('gemini-3-1-pro',1048576),('gemini-3-1-pro-preview',1000000),('gemini-3-5-flash',1048576),('gemini-3-5-flash-lite',1048576),('gemini-3-6-flash',1048576),('gemini-3-7-flash',1048576),('gemini-3-8-flash',1048576),('gemini-3-flash',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('gemini-3-flash-preview',1048576),('gemini-3-pro',1048576),('gemini-3-pro-image',65536),('gemini-3-pro-image-preview',65536),('gemini-3-pro-preview',1000000),('gemini-3.0-flash-preview',1000000),('gemini-3.0-pro-image-preview',32768),('gemini-3.0-pro-preview',1000000),('gemini-3.1-flash-image',1048576),('gemini-3.1-flash-image-preview',1048576),('gemini-3.1-flash-lite',1048576),('gemini-3.1-flash-lite-image',65536),('gemini-3.1-flash-lite-preview',1048576),('gemini-3.1-flash-lite@eu',1048576),('gemini-3.1-flash-live-preview',131072),('gemini-3.1-flash-tts-preview',8192),('gemini-3.1-pro',1048576),('gemini-3.1-pro-preview',1048576),('gemini-3.1-pro-preview-customtools',1048576),('gemini-3.5-flash',200000),('gemini-3.5-flash-lite',1048576),('gemini-3.5-flash-lite@eu',1048576),('gemini-3.5-flash-thinking',1048576),('gemini-3.5-flash@eu',1048576),('gemini-3.5-live-translate-preview',16384),('gemini-3.6-flash',1000000),('gemini-3.7-flash',1000000),('gemini-3.7-flash@eu',1048576),('gemini-3.8-flash',1000000),('gemini-3.8-flash@eu',1048576),('gemini-4-argon',1048576),('gemini-4-argon-contributor',1048576),('gemini-4-argon@eu',1048576),('gemini-embedding',2048),('gemini-embedding-001',2048),('gemini-embedding-2',8192),('gemini-exp-1206',2097152),('gemini-flash-latest',1048576),('gemini-flash-lite-latest',1048576),('gemini-nano-banana-2.1',131072),('gemini-omni-flash-preview',131072),('gemini-pro-latest',1048576),('gemini/gemini-2.5-flash',1048576),('gemini/gemini-2.5-flash-lite',1048576),('gemini/gemini-2.5-pro',1048576),('gemini/gemini-3-flash-preview',1048576),('gemini/gemini-3.1-pro-preview',1048576),('gemini/gemini-3.5-flash',1048576),('gemini/gemini-3.5-flash-lite',1048576),('gemini/gemini-3.6-flash',1048576),('gemini/gemini-3.7-flash',1048576),('gemini/gemini-3.8-flash',1048576),('gemini/gemini-4-argon',1048576),('gemma-3-12b',131072),('gemma-3-12b-it',131072),('gemma-3-27b',131072),('gemma-3-27b-it',40000),('gemma-4',131072),('gemma-4-12b-it',131072),('gemma-4-12b-it-semancer',131072),('gemma-4-12b-it-starry-ocean',131072),('gemma-4-12b-it-station-keeper',131072),('gemma-4-26b-a4b',262144),('gemma-4-26b-a4b-it',262144),('gemma-4-26b-a4b-it-chimerax',262144),('gemma-4-26b-a4b-it-chimeraxheretic',262144),('gemma-4-26b-a4b-it-darksoul',262144),('gemma-4-26b-a4b-it-luminous',262144),('gemma-4-26b-a4b-it-moonlight',262144),('gemma-4-26b-a4b-it-musica',262144),('gemma-4-26b-a4b-it-opusdistill',262144),('gemma-4-26b-a4b-it-shadowsiren',262144),('gemma-4-31B-it',256000),('gemma-4-31B-it-fp8',262144),('gemma-4-31b',262128),('gemma-4-31b-it',262144),('gemma-4-31b-it-darkidol',262144),('gemma-4-31b-it-fabled',262144),('gemma-4-31b-it-garnet',262144),('gemma-4-31b-it-gembrain',262144),('gemma-4-31b-it-gemsicle',262144),('gemma-4-31b-it-isometry',262144),('gemma-4-31b-it-novelist',262144),('gemma-4-31b-it-scarlet',262144),('gemma-4-31b-it:free',262144),('gemma-4-E4B-it-IQ4_XS',32768),('gemma-4-E4B-it-MLX-4bit',32768),('gemma-4-uncensored',256000),('gemma2-9b-it',8192),('gemma4',262144),('gemma4-26b',256000),('gemma4-31b',100000),('gemma4:31b',262144),('glm-4-5-flash',131072),('glm-4-6v-flash',131072),('glm-4-7-flash',202752),('glm-4-7-flash:free',200000),('glm-4-7-flashx',202752),('glm-4-long',1000000),('glm-4.5-flash',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('glm-4.5-flash:free',131072),('glm-4.6',204800),('glm-4.6v',131072),('glm-4.7',204800),('glm-4.7-flash',200000),('glm-4.7-flash-free',200000),('glm-4.7-flashx',200000),('glm-4.7-free',204800),('glm-5',204800),('glm-5-1',202745),('glm-5-2',1000000),('glm-5-2-260617',1000000),('glm-5-3',1048576),('glm-5-3-flash',1048576),('glm-5-3-flash-260828',1000000),('glm-5-free',204800),('glm-5-turbo',200000),('glm-5.1',204800),('glm-5.1@eu',200000),('glm-5.2',1000000),('glm-5.2-caveman',1000000),('glm-5.2-caveman-lite',1000000),('glm-5.2-caveman-ultra',1000000),('glm-5.2-fast',1000000),('glm-5.2-highspeed',1000000),('glm-5.2-honey',1000000),('glm-5.2-honey-lite',1000000),('glm-5.2-honey-ultra',1000000),('glm-5.2-nitro',200000),('glm-5.2-ponytail',1000000),('glm-5.2-ponytail-lite',1000000),('glm-5.2-ponytail-ultra',1000000),('glm-5.2:free',1000000),('glm-5.2@eu',1048576),('glm-5.3',1000000),('glm-5.3-fast',1048576),('glm-5.3-flash',1000000),('glm-5.3-flash-flex',1048560),('glm-5.3-flash-free',200000),('glm-5.3-flash:fast',1000000),('glm-5.3-flash@eu',1000000),('glm-5.3-flashx',1000000),('glm-5.3-flex',1048560),('glm-5.3-highspeed',1000000),('glm-5.3:fast',1000000),('glm-5.3@eu',1048576),('glm-5.x-menthol',202752),('glm-5v-turbo',200000),('glm-flash-latest',1000000),('glm-latest',1000000),('glm5.2',96000),('glm5.2-fast',1048576),('glm5.3',1000000),('glm5.3-754b',524288),('glm5.3-flash',1000000),('global.amazon.nova-2-lite-v1:0',1000000),('global.anthropic.claude-fable-5',1000000),('global.anthropic.claude-fable-5-1',1000000),('global.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('global.anthropic.claude-haiku-5-5',1000000),('global.anthropic.claude-opus-4-5-20251101-v1:0',200000),('global.anthropic.claude-opus-4-6-v1',1000000),('global.anthropic.claude-opus-4-7',1000000),('global.anthropic.claude-opus-4-8',1000000),('global.anthropic.claude-opus-5',1000000),('global.anthropic.claude-opus-5-5',1000000),('global.anthropic.claude-sonnet-4-20250514-v1:0',200000),('global.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('global.anthropic.claude-sonnet-4-6',1000000),('global.anthropic.claude-sonnet-5',1000000),('global.anthropic.claude-sonnet-5-5',1000000),('global.moonshotai.kimi-k3',1048576),('global.openai.gpt-5.6-luna',1050000),('global.openai.gpt-5.6-sol',1050000),('global.openai.gpt-5.6-terra',1050000),('global.openai.gpt-6-astra',1050000),('global.openai.gpt-6-luna',1050000),('global.openai.gpt-6-sol',1050000),('global.openai.gpt-6.1-sol',1050000),('global.openai.gpt-6.1-terra',1050000),('global.xai.grok-4.6',500000),('global.xai.grok-4.7',500000),('global.zai.glm-5.3',1000000),('google-ai-studio/gemini-3-flash-preview',1048576),('google-ai-studio/gemini-3.1-flash-lite',1048576),('google-ai-studio/gemini-3.1-pro-preview',1048576),('google-ai-studio/gemini-3.5-flash-lite',1048576),('google-ai-studio/gemini-3.6-flash',1048576),('google-ai-studio/gemini-3.8-flash',1048576),('google-ai-studio/gemini-4-argon',1048576),('google-ai-studio/gemini-pro-latest',1048576),('google-gemma-3-27b-it',198000),('google-gemma-4-26b-a4b-it',256000),('google-gemma-4-31b-it',256000),('google-vertex/gemini-3-flash-preview',1048576),('google-vertex/gemini-3.1-flash-lite',1048576),('google-vertex/gemini-3.1-pro-preview',1048576),('google-vertex/gemini-3.5-flash',1048576),('google-vertex/gemini-3.5-flash-lite',1048576),('google-vertex/gemini-3.6-flash',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('google-vertex/gemini-3.7-flash',1048576),('google-vertex/gemini-3.8-flash',1048576),('google-vertex/gemini-4-argon',1048576),('google.gemma-3-12b-it',131072),('google.gemma-3-27b-it',131072),('google.gemma-3-4b-it',131072),('google.gemma-4-26b-a4b',262144),('google.gemma-4-31b',262144),('google.gemma-4-e2b',131072),('google/deep-research-max-preview-04-2026',1048576),('google/deep-research-preview-04-2026',1048576),('google/diffusiongemma',262144),('google/diffusiongemma-26b-a4b-it',250000),('google/gemini-2.0-flash',990000),('google/gemini-2.0-flash-lite',990000),('google/gemini-2.5-flash',1048576),('google/gemini-2.5-flash-image',32768),('google/gemini-2.5-flash-lite',1048576),('google/gemini-2.5-pro',1048576),('google/gemini-2.5-pro-preview',1048576),('google/gemini-3-8-flash',1048576),('google/gemini-3-flash',1000000),('google/gemini-3-flash-preview',1048576),('google/gemini-3-flash-preview-thinking',1048576),('google/gemini-3-pro-image',131072),('google/gemini-3-pro-image-preview',65536),('google/gemini-3-pro-preview',1048576),('google/gemini-3.1-flash-image',131072),('google/gemini-3.1-flash-image-preview',65536),('google/gemini-3.1-flash-lite',1048576),('google/gemini-3.1-flash-lite-image',65536),('google/gemini-3.1-flash-lite-preview',1048576),('google/gemini-3.1-pro',1000000),('google/gemini-3.1-pro-preview',1048576),('google/gemini-3.1-pro-preview-customtools',1048576),('google/gemini-3.1-pro-preview-high',1048576),('google/gemini-3.1-pro-preview-low',1048576),('google/gemini-3.5-flash',1048576),('google/gemini-3.5-flash-lite',1048576),('google/gemini-3.5-flash-thinking',1048576),('google/gemini-3.5-transcribe',98304),('google/gemini-3.5-transcribe-live',0),('google/gemini-3.6-flash',1048576),('google/gemini-3.7-flash',1048576),('google/gemini-3.8-flash',1048576),('google/gemini-3.8-flash-lite-tts',8192),('google/gemini-3.8-flash-tts',8192),('google/gemini-3.8-live',131072),('google/gemini-3.8-live-extended-thinking',131072),('google/gemini-4-argon',1048576),('google/gemini-deep-research',1048576),('google/gemini-embedding-001',2048),('google/gemini-embedding-2',8192),('google/gemini-flash-latest',1048576),('google/gemini-flash-lite-latest',1048576),('google/gemini-nano-banana-2.1',65536),('google/gemini-omni-1.1-flash',131072),('google/gemini-omni-flash-preview',1000000),('google/gemini-pro-latest',1048576),('google/gemini-robotics-er-1.6-preview',131072),('google/gemini-robotics-er-2-preview',131072),('google/gemma-2-27b-it',8192),('google/gemma-3',125000),('google/gemma-3-12b-it',131072),('google/gemma-3-27b-it',131072),('google/gemma-3-4b-it',131072),('google/gemma-4-12B-it',262144),('google/gemma-4-26B-A4B-it',262144),('google/gemma-4-26b-a4b-it',262144),('google/gemma-4-26b-a4b-it-cybersecurity',262144),('google/gemma-4-26b-a4b-it-maas',262144),('google/gemma-4-26b-a4b-it:free',262144),('google/gemma-4-26b-a4b-it:thinking',262144),('google/gemma-4-31B-it',262144),('google/gemma-4-31B-turbo-TEE',131072),('google/gemma-4-31b',262144),('google/gemma-4-31b-it',262144),('google/gemma-4-31b-it:free',262144),('google/gemma-4-31b-it:thinking',262144),('google/gemma-4-E4B-it',131072),('google/gemma4-31b-splituntied',262144),('google/imagen-3',480),('google/imagen-3-fast',480),('google/imagen-4',480),('google/imagen-4-fast',480),('google/imagen-4-ultra',480),('google/lyria',0),('google/lyria-3-clip-preview',1048576),('google/lyria-3-pro-preview',1048576),('google/nano-banana',65536),('google/nano-banana-pro',65536),('google/text-embedding-005',8192),('google/text-multilingual-embedding-002',8192),('google/veo-2',480),('google/veo-3',480),('google/veo-3-fast',480),('google/veo-3.0-fast-generate-001',0),('google/veo-3.0-generate-001',0),('google/veo-3.1',480),('google/veo-3.1-fast',480)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('google/veo-3.1-fast-generate-001',0),('google/veo-3.1-generate-001',0),('google/veo-3.1-lite-generate-001',0),('google/veo3.1',400000),('google/veo3.1-fast',400000),('google/veo3.1-lite',400000),('gpt-3.5-turbo',16385),('gpt-3.5-turbo-0125',16384),('gpt-3.5-turbo-1106',16384),('gpt-3.5-turbo-instruct',4096),('gpt-4',8192),('gpt-4.1',1047576),('gpt-4.1-mini',1047576),('gpt-4.1-mini-2025-04-14',1047576),('gpt-4.1-mini@eu',1047576),('gpt-4.1-nano',1047576),('gpt-4.1-nano@eu',1047576),('gpt-4.1@eu',1047576),('gpt-4o-mini-transcribe',16000),('gpt-4o-transcribe',16000),('gpt-5',400000),('gpt-5-1',400000),('gpt-5-2',400000),('gpt-5-3-codex',400000),('gpt-5-4',1050000),('gpt-5-4-mini',400000),('gpt-5-4-nano',400000),('gpt-5-5',1050000),('gpt-5-5-pro',1050000),('gpt-5-6-luna',1050000),('gpt-5-6-sol',1050000),('gpt-5-6-terra',1050000),('gpt-5-chat-latest',400000),('gpt-5-codex',400000),('gpt-5-mini',400000),('gpt-5-mini@eu',200000),('gpt-5-nano',400000),('gpt-5-nano@eu',200000),('gpt-5-pro',400000),('gpt-5-thinking',400000),('gpt-5.1',400000),('gpt-5.1-chat-latest',400000),('gpt-5.1-codex',400000),('gpt-5.1-codex-max',400000),('gpt-5.1-codex-mini',400000),('gpt-5.1@eu',400000),('gpt-5.2',400000),('gpt-5.2-chat-latest',400000),('gpt-5.2-codex',400000),('gpt-5.2-pro',400000),('gpt-5.3-chat-latest',400000),('gpt-5.3-codex',400000),('gpt-5.3-codex-xhigh',400000),('gpt-5.4',1050000),('gpt-5.4-mini',400000),('gpt-5.4-nano',400000),('gpt-5.4-pro',1050000),('gpt-5.4:free',1050000),('gpt-5.4@eu',1050000),('gpt-5.5',1050000),('gpt-5.5-pro',1050000),('gpt-5.5:free',1050000),('gpt-5.5@eu',1050000),('gpt-5.6',1050000),('gpt-5.6-luna',1050000),('gpt-5.6-luna-pro',1050000),('gpt-5.6-luna@eu',1050000),('gpt-5.6-sol',1050000),('gpt-5.6-sol-pro',1050000),('gpt-5.6-sol@eu',1050000),('gpt-5.6-terra',1050000),('gpt-5.6-terra-pro',1050000),('gpt-5.6-terra@eu',1050000),('gpt-5@eu',400000),('gpt-6-1-sol',1050000),('gpt-6-astra',1050000),('gpt-6-luna',1050000),('gpt-6-luna@eu',1050000),('gpt-6-sol',1050000),('gpt-6-sol@eu',1050000),('gpt-6.1-sol',1050000),('gpt-6.1-sol@eu',1050000),('gpt-6.1-terra',1050000),('gpt-6.1-terra@eu',1050000),('gpt-chat-latest',400000),('gpt-daybreak-blue-latest',1050000),('gpt-daybreak-red-latest',400000),('gpt-image-1',0),('gpt-image-1-mini',0),('gpt-image-1.5',0),('gpt-image-2',0),('gpt-image-2.5-flare',0),('gpt-image-2.5-sunburst',0),('gpt-live-transcribe',0),('gpt-oss-120b',131072),('gpt-oss-20b',131072),('gpt-oss:120b',131072),('gpt-oss:20b',131072),('gpt-sol-latest',1000000),('gpt-transcribe',0)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('granite-4.2-8b',131072),('green-r',131072),('green-r-raw',131072),('green-s',0),('green-s-pro',0),('greenference/glm-5.3-flash',1048576),('greenference/gpt-oss-20b',131072),('greenference/qwen3-14b',16384),('greenference/qwen3-30b-a3b',8192),('greenference/qwen3.6-27b',16384),('greenpt/deepseek-v4-flash-0731',1000000),('greenpt/deepseek-v4.1-flash',1000000),('greenpt/qwen3-235b-a22b-instruct-2507',250000),('grok-3',131072),('grok-3-mini',131072),('grok-4',256000),('grok-4-0709',256000),('grok-4-1-fast-non-reasoning',2000000),('grok-4-1-fast-reasoning',2000000),('grok-4-20',2000000),('grok-4-20-beta-0309-non-reasoning',2000000),('grok-4-20-beta-0309-reasoning',2000000),('grok-4-20-multi-agent',2000000),('grok-4-20-non-reasoning',2000000),('grok-4-20-reasoning',2000000),('grok-4-3',1000000),('grok-4-5',500000),('grok-4-6',500000),('grok-4-7',500000),('grok-4-fast-non-reasoning',2000000),('grok-4-fast-reasoning',2000000),('grok-4.1',200000),('grok-4.2-beta',2000000),('grok-4.20-0309-non-reasoning',1000000),('grok-4.20-0309-reasoning',1000000),('grok-4.20-beta-0309-reasoning',2000000),('grok-4.20-multi-agent-0309',1000000),('grok-4.3',1000000),('grok-4.5',500000),('grok-4.6',500000),('grok-4.7',500000),('grok-build-0-1',256000),('grok-build-0.1',256000),('grok-code',256000),('grok-code-fast-1',256000),('grok-imagine-image',16000),('grok-imagine-image-2-0',64000),('grok-imagine-video',1024),('grok-imagine-video-1.5',1024),('grok-imagine-video-1.5-lite',1024),('grok/grok-4.3',1000000),('grok/grok-4.5',500000),('grok/grok-4.6',500000),('groq/allam-2-7b',4096),('groq/gpt-oss-120b',131072),('groq/gpt-oss-20b',131072),('groq/meta-llama/llama-prompt-guard-2-22m',512),('groq/meta-llama/llama-prompt-guard-2-86m',512),('groq/openai/gpt-oss-120b',131072),('groq/openai/gpt-oss-20b',131072),('groq/openai/gpt-oss-safeguard-20b',131072),('groq/qwen/qwen3.8-27b',131042),('gryphe/mythomax-l2-13b',8192),('gte-large-en-v1.5',8192),('happyhorse-1.1-i2v',0),('happyhorse-1.1-r2v',0),('happyhorse-1.1-t2v',0),('heabsy/cyberheabsy',1048576),('heabsy/qwen3.8-27b-uncensored-fast',524288),('hermes-2-pro-llama-3-8b',131072),('hermes-high',1048576),('hermes-low',1048576),('hermes-medium',1048576),('heygen/heygen-video-1',0),('hf:MiniMaxAI/MiniMax-M3',524288),('hf:Qwen/Qwen3.6-27B',262144),('hf:deepseek-ai/DeepSeek-V4.1-Flash',524288),('hf:deepseek-ai/DeepSeek-V4.1-Flash-1017',524288),('hf:moonshotai/Kimi-K2.7-Code',262144),('hf:moonshotai/Kimi-K3',524288),('hf:nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-NVFP4',262144),('hf:openai/gpt-oss-120b',131072),('hf:zai-org/GLM-4.7-Flash',196608),('hf:zai-org/GLM-5.2',524288),('hf:zai-org/GLM-5.3',524288),('hf:zai-org/GLM-5.3-Flash',524288),('holo2-30b-a3b',22016),('holo3-35b-a3b',65536),('holo3-35b-a3b:thinking',65536),('huihui-ai/DeepSeek-R1-Distill-Llama-70B-abliterated',16384),('huihui-ai/DeepSeek-R1-Distill-Qwen-32B-abliterated',16384),('huihui-ai/Llama-3.3-70B-Instruct-abliterated',32768),('huihui-ai/Qwen2.5-32B-Instruct-abliterated',32768),('hunyuan-2.0-instruct',131072),('hunyuan-2.0-thinking',131072),('hunyuan-t1',131072),('hunyuan-turbos',131072),('hy-mt2-plus',8192),('hy3',256000),('hy3-free',190000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('hy3-preview',256000),('hy3-preview-free',256000),('hy3:free',256000),('hy4',1048576),('hy4-preview',1024000),('ibm-granite/granite-4.2-8b',131072),('ibm/granite-4-h-small',131072),('iceman-contributor-free',262144),('ideogramai/ideogram',150),('ideogramai/ideogram-v2',150),('ideogramai/ideogram-v2a',150),('ideogramai/ideogram-v2a-turbo',150),('in.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('in.anthropic.claude-opus-5',1000000),('in.anthropic.claude-sonnet-5',1000000),('in.openai.gpt-5.6-luna',1050000),('in.openai.gpt-5.6-terra',1050000),('inception/mercury-2.5',260000),('inception/mercury-2.5-preview',260000),('inception/mercury-3',1000000),('inception/mercury-coder-small',32000),('inclusionAI/Ling-flash-2.0',131000),('inclusionai/ling-3.0-flash',262144),('inclusionai/ling-3.0-flash-fin',256000),('inclusionai/ling-3.0-flash-sante',256000),('inclusionai/ling-3.0-flash-vl',131072),('inclusionai/ling-3.0-flash:thinking',262144),('inclusionai/ling-3.1-flash',1000000),('inclusionai/ling-3.1-flash-1019',1000000),('inclusionai/ling-3.1-flash:free',262144),('inclusionai/ring-2.6-1t',262000),('infer/gpt-5.6-sol:official',271999),('infer/gpt-6-astra:official',271999),('inference.net/deepseek-v4.1-flash-1017',262144),('inference.net/deepseek-v4.1-flash-cyber',1040000),('inference.net/glm-5.3',1048576),('inference.net/glm-5.3-flash',1048576),('inference.net/minimax-m3.1-flash',1000000),('inflatebot/MN-12B-Mag-Mell-R1',16384),('infomaniak/mistralai/Ministral-3-14B-Instruct-2512',100000),('inkling',1048576),('inkling-256k',262144),('interfaze/interfaze-beta',1000000),('intfloat/e5-mistral-7b-instruct',4096),('intfloat/multilingual-e5-large-instruct',512),('jamba-large',256000),('jamba-mini',256000),('jp.amazon.nova-2-lite-v1:0',1000000),('jp.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('jp.anthropic.claude-haiku-5-5',1000000),('jp.anthropic.claude-opus-4-7',1000000),('jp.anthropic.claude-opus-4-8',1000000),('jp.anthropic.claude-opus-5',1000000),('jp.anthropic.claude-opus-5-5',1000000),('jp.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('jp.anthropic.claude-sonnet-4-6',1000000),('jp.anthropic.claude-sonnet-5',1000000),('k3',1048576),('k3-256k',262144),('k3.1-pro',1048576),('k3.1-pro-highspeed',1048576),('kat-coder-pro',256000),('kilo-auto/balanced',1000000),('kilo-auto/efficient',1000000),('kilo-auto/free',256000),('kilo-auto/frontier',1000000),('kilo-auto/small',262144),('kimi-for-coding',1048576),('kimi-for-coding-highspeed',262144),('kimi-k2',262144),('kimi-k2-0711',131072),('kimi-k2-0905',262144),('kimi-k2-0905-preview',262144),('kimi-k2-5',256000),('kimi-k2-6',262144),('kimi-k2-6:free',262144),('kimi-k2-7-code',262144),('kimi-k2-7-code-highspeed',262144),('kimi-k2-7-code:free',262144),('kimi-k2-instruct-fast',131072),('kimi-k2-thinking',262144),('kimi-k2-turbo-preview',256000),('kimi-k2.5',262144),('kimi-k2.5-free',262144),('kimi-k2.6',262144),('kimi-k2.6-fast',262144),('kimi-k2.6-nitro',200000),('kimi-k2.6@eu',256000),('kimi-k2.7-code',262144),('kimi-k2.7-code-fast',262128),('kimi-k2.7-code-flex',262128),('kimi-k2.7-code-highspeed',262144),('kimi-k2.7-code-nitro',200000),('kimi-k2.7-code@eu',262144),('kimi-k2.8-preview',1000000),('kimi-k3',1048576),('kimi-k3-1-pro',1000000),('kimi-k3-1-pro-highspeed',1000000),('kimi-k3-fast',1040384),('kimi-k3-fast-api',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('kimi-k3-flex',1048560),('kimi-k3.1-pro',1048576),('kimi-k3.1-pro-highspeed',1048576),('kimi-k3:fast',1048576),('kimi-k3@eu',1048576),('kimi-latest',256000),('kimi/kimi-k2.5',262144),('kimi/kimi-k2.6',262144),('kimi/kimi-k2.7-code',262144),('kimi/kimi-k3',1048576),('kling-v2-6',99999999),('klingai/kling-v2.5-turbo-i2v',0),('klingai/kling-v2.5-turbo-t2v',0),('klingai/kling-v2.6-i2v',0),('klingai/kling-v2.6-motion-control',0),('klingai/kling-v2.6-t2v',0),('klingai/kling-v3.0-i2v',0),('klingai/kling-v3.0-motion-control',0),('klingai/kling-v3.0-t2v',0),('kolibri-1',262144),('labs-devstral-small-2512',256000),('labs-leanstral-1-5-1',262144),('laguna-m.1',32768),('laguna-s-2.1',1048576),('laguna-s-2.1-free',256000),('laguna-xs.2',32768),('leanstral-1-5',262144),('leanstral-1-5@eu',262144),('leonardo-ai/lucid-origin',4096),('leonardo-ai/lucid-realism',4096),('lightonai/LightOnOCR-2-1B',32768),('lightonocr-3-0.8b',262144),('ling-2.6-1t',262144),('ling-2.6-flash',262144),('ling-2.6-flash-free',262100),('ling-3.0-flash',262144),('ling-3.0-flash-fin-free',262144),('ling-3.0-flash-free',262144),('ling-3.0-flash-vl',131072),('ling-3.0-tiny',262144),('ling-3.0-tiny-free',262144),('ling-3.1-flash-free',262144),('liquid.auto',10000000),('liquid/lfm-2.5-2.6b:free',65536),('ll-alpha-free',262144),('llama-3.1-8b-instant',131072),('llama-3.1-8b-instruct',16384),('llama-3.3-70b-instruct',131072),('llama-4-maverick',1000000),('llama-4-maverick-17b-128e-instruct-fp8',1000000),('llama-4-maverick-17b-instruct',1048576),('llama-4-scout',131072),('llama-4-scout-17b-instruct',131072),('llama-guard-4',131072),('llama-prompt-guard-2-22m',512),('llama-prompt-guard-2-86m',512),('llama3-3-70b',131072),('longcat-2.0',1000000),('longcat-2.0-free',1000000),('longcat-2.0:thinking',1000000),('longcat-2.5-preview-free',1000000),('lucidnova-rf1-100b',120000),('lucidquery-agi-01-frontier',300000),('lucidquery-agi-01-swift',300000),('lucidquery-nexus-coder',250000),('lumalabs/ray2',5000),('luminal/deepseek-v4.1-flash',1000000),('lyria-3-clip-preview',1048576),('lyria-3-pro-preview',1048576),('magibu-11b-v8',8192),('magistral-medium-latest',262144),('mai-code-1.1-flash',256000),('mancer/weaver',8000),('medgemma-4b',8192),('meganova-ai/manta-flash-1.0',16384),('meganova-ai/manta-mini-1.0',8192),('meganova-ai/manta-pro-1.0',65536),('meituan-longcat/LongCat-2.0',1049000),('meituan/longcat-2.0',1048756),('meituan/longcat-2.5',1048576),('meituan/longcat-2.5-preview',1000000),('meituan/longcat-flash-chat',131072),('meituan/longcat-flash-lite',256000),('mercury-2-5',260000),('mercury-2.5',260000),('mercury-3',1000000),('mercury-coder-small',32768),('mercury-edit-2',32000),('meta-contributor/muse-spark-1.2-contributor',1048576),('meta-contributor/muse-spark-1.3-contributor',1048576),('meta-llama-3-1-8b-instruct',131072),('meta-llama-3_3-70b-instruct',131072),('meta-llama/Llama-3.1-8B-Instruct',131072),('meta-llama/Llama-3.2-90B-Vision-Instruct',16000),('meta-llama/Llama-3.3-70B-Instruct-Turbo',131072),('meta-llama/Llama-4-Maverick-17B-128E-Instruct-FP8',430000),('meta-llama/Llama-4-Scout-17B-16E-Instruct',327680),('meta-llama/Llama-Guard-4-12B',163840),('meta-llama/Meta-Llama-3.3-70B-Instruct',131072),('meta-llama/llama-3-3-70b-instruct',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('meta-llama/llama-3.1-70b-instruct',131072),('meta-llama/llama-3.1-8b-instruct',131072),('meta-llama/llama-3.2-1b-instruct',60000),('meta-llama/llama-3.2-3b-instruct',131072),('meta-llama/llama-3.3-70b-instruct',131072),('meta-llama/llama-4-maverick',524288),('meta-llama/llama-4-maverick-17b-128e-instruct-fp8',1048576),('meta-llama/llama-4-scout',327680),('meta-llama/llama-4-scout-17b-16e-instruct',131072),('meta-llama/llama-guard-4-12b',163840),('meta-llama/llama-prompt-guard-2-22m',512),('meta-llama/llama-prompt-guard-2-86m',512),('meta-models/Muse-Spark-Open-816B-A42B',1048576),('meta-models/muse-spark-open',1048576),('meta.llama-4-maverick-17b-128e-instruct-fp8',512000),('meta.llama-4-scout-17b-16e-instruct',192000),('meta.llama4-maverick-17b-instruct-v1:0',1000000),('meta.llama4-scout-17b-instruct-v1:0',10000000),('meta/llama-3.2-1b-instruct',16000),('meta/llama-3.2-3b-instruct',16000),('meta/llama-3.3-70b-instruct',131072),('meta/llama-4-maverick-17b-128e-instruct-maas',524288),('meta/llama-4-scout-17b-16e-instruct-maas',1310720),('meta/llama-guard-4-12b',163840),('meta/muse-glimmer-30b',131072),('meta/muse-image-1.0',0),('meta/muse-spark-1.1',1048576),('meta/muse-spark-1.2',1048576),('meta/muse-spark-1.2-contributor',1048576),('meta/muse-spark-1.3',1048576),('meta/muse-spark-1.3-contributor',1048576),('meta/muse-spark-open',1048576),('meta/muse-wonder',1048576),('meta/muse-wonder-1.0',1048576),('microsoft/gpt-4',8191),('microsoft/mai-image-2.6',0),('microsoft/mai-image-2.6-flash',0),('microsoft/mai-transcribe-2',0),('microsoft/mai-transcribe-2-streaming',0),('microsoft/mai-voice-2',0),('microsoft/mai-voice-2-flash',0),('microsoft/mai-voice-2.1',0),('microsoft/mai-voice-2.1-flash',0),('microsoft/o3-mini',200000),('microsoft/phi-4',16384),('microsoft/wizardlm-2-8x22b',65535),('mimo-v2-5',1048576),('mimo-v2-5-pro',1048576),('mimo-v2-5:free',1048576),('mimo-v2-6-flash',1048576),('mimo-v2-6-pro',1048576),('mimo-v2-6-pro-ultraspeed',1048576),('mimo-v2-flash',256000),('mimo-v2-flash-free',262144),('mimo-v2-omni-free',262144),('mimo-v2-pro',1048576),('mimo-v2-pro-free',1048576),('mimo-v2.5',1000000),('mimo-v2.5-free',200000),('mimo-v2.5-pro',1048576),('mimo-v2.5-pro-ultraspeed',1048576),('mimo-v2.5-tts',8192),('mimo-v2.5-tts-voiceclone',8192),('mimo-v2.5-tts-voicedesign',8192),('mimo-v2.6-flash',1048576),('mimo-v2.6-flash-free',200000),('mimo-v2.6-flash-rl',1048576),('mimo-v2.6-pro',1048576),('mimo-v2.6-pro-flex',1048560),('mimo-v2.6-pro-rl',1048576),('mimo-v2.6-pro-ultraspeed',1048576),('mimo-v25',1000000),('mimo/mimo-v2.5',1000000),('mimo/mimo-v2.5-pro',1000000),('mindai/macaron-v1-tall',262144),('mindai/macaron-v1-venti',1048576),('mini_lm_l12_v2',128),('minicpm-v-4.5',32000),('minimax-latest',1000000),('minimax-m2',196608),('minimax-m2-5',192000),('minimax-m2-7',204800),('minimax-m2-7-highspeed',204800),('minimax-m2.1',204800),('minimax-m2.1-free',204800),('minimax-m2.1-lightning',196608),('minimax-m2.5',204800),('minimax-m2.5-free',204800),('minimax-m2.5-highspeed',204800),('minimax-m2.7',204800),('minimax-m2.7-highspeed',204800),('minimax-m2.7:free',204800),('minimax-m25',198000),('minimax-m27',198000),('minimax-m3',1000000),('minimax-m3-1-flash',1048576),('minimax-m3-free',200000),('minimax-m3-preview',524288),('minimax-m3.1-flash',1000000),('minimax-m3.1-flash-free',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('minimax-m3.1-flash@eu',1048576),('minimax-m3:fast',1048576),('minimax-m3@eu',1048576),('minimax-text-01',1000000),('minimax.minimax-m2',204608),('minimax.minimax-m2.1',196608),('minimax.minimax-m2.5',196608),('minimax/MiniMax-M2',204800),('minimax/MiniMax-M2.1',204800),('minimax/MiniMax-M2.5',204800),('minimax/MiniMax-M2.7',204800),('minimax/MiniMax-M2.7-highspeed',204800),('minimax/MiniMax-M3',524288),('minimax/MiniMax-M3.1-Flash',1048576),('minimax/m2-her',65536),('minimax/m3.1-flash',1000000),('minimax/minimax-01',1000192),('minimax/minimax-h3',0),('minimax/minimax-h3-max',0),('minimax/minimax-latest',512000),('minimax/minimax-m1',1000000),('minimax/minimax-m2',204800),('minimax/minimax-m2-her',65536),('minimax/minimax-m2.1',204800),('minimax/minimax-m2.1-lightning',196608),('minimax/minimax-m2.5',204800),('minimax/minimax-m2.5-highspeed',204800),('minimax/minimax-m2.5-lightning',204800),('minimax/minimax-m2.7',204800),('minimax/minimax-m2.7-highspeed',204800),('minimax/minimax-m2.7-turbo',204800),('minimax/minimax-m3',1048576),('minimax/minimax-m3.1-flash',1048576),('minimax/minimax-m3:thinking',512000),('minimax/minimax-text-01',1000000),('minimaxai/chat-completion/models/MiniMax-M2_5-high-throughput',204800),('minimaxai/minimax-m1-80k',1000000),('minimaxai/minimax-m3',1048576),('minimaxai/minimax-m3.1-flash',262144),('ministral-14b-2512',262144),('ministral-3b-2512',131072),('ministral-3b-latest',131072),('ministral-8b-2512',262144),('ministral-8b-latest',262144),('mistral-3-14B',262144),('mistral-7b-instruct-v0.2',32000),('mistral-code-agent-latest',262144),('mistral-code-latest',256000),('mistral-embed',8000),('mistral-large-2402',32000),('mistral-large-2512',262144),('mistral-large-3:675b',262144),('mistral-large-4',524288),('mistral-large-4-0',1000000),('mistral-large-4-0-8',1048576),('mistral-large-4@eu',524288),('mistral-large:free',262144),('mistral-medium-2508',262144),('mistral-medium-2604',262144),('mistral-medium-3',131072),('mistral-medium-3-5',262144),('mistral-medium-3-5:free',262144),('mistral-medium-3-5@eu',262144),('mistral-medium-3.5',256000),('mistral-medium-3.5-128b',262144),('mistral-medium-latest',131072),('mistral-medium-latest@eu',131072),('mistral-nemo-instruct-2407',118000),('mistral-small-2603',262144),('mistral-small-2603@eu',256000),('mistral-small-3-2-24b-instruct',256000),('mistral-small-3.2-24b-instruct-2506',131072),('mistral-small-4',262144),('mistral-small-4-119b',256000),('mistral-small-latest',262144),('mistral.devstral-2-123b',262144),('mistral.ministral-3-3b-instruct',256000),('mistral.mistral-large-3-675b-instruct',262144),('mistral.voxtral-mini-3b-2507',32768),('mistral.voxtral-small-24b-2507',32768),('mistral/codestral-2508',256000),('mistral/codestral-2508@eu',256000),('mistral/codestral-embed',8192),('mistral/codestral-latest',256000),('mistral/codestral-latest@eu',256000),('mistral/devstral-2512',262144),('mistral/devstral-2512@eu',262144),('mistral/devstral-medium-latest',262144),('mistral/devstral-medium-latest@eu',262144),('mistral/glm-5.3',1048576),('mistral/magistral-medium-latest',262144),('mistral/magistral-medium-latest@eu',262144),('mistral/ministral-14b',262144),('mistral/ministral-14b-2512',262144),('mistral/ministral-14b-2512@eu',262144),('mistral/ministral-3b',131072),('mistral/ministral-3b-2512',131072),('mistral/ministral-3b-2512@eu',131072),('mistral/ministral-8b',262144),('mistral/ministral-8b-2512',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('mistral/ministral-8b-2512@eu',262144),('mistral/mistral-embed',8000),('mistral/mistral-large-2407',131072),('mistral/mistral-large-2407@eu',131072),('mistral/mistral-large-2512',262144),('mistral/mistral-large-2512@eu',262144),('mistral/mistral-large-3',262144),('mistral/mistral-large-4',1000000),('mistral/mistral-large-4@eu',524288),('mistral/mistral-large-latest@eu',262144),('mistral/mistral-medium-2505',131072),('mistral/mistral-medium-2505@eu',131072),('mistral/mistral-medium-2604',262144),('mistral/mistral-medium-2604@eu',262144),('mistral/mistral-medium-3',262144),('mistral/mistral-medium-3-5',262144),('mistral/mistral-medium-3-5@eu',262144),('mistral/mistral-medium-3.5',262144),('mistral/mistral-medium-3@eu',262144),('mistral/mistral-medium-latest',262144),('mistral/mistral-medium-latest@eu',262144),('mistral/mistral-nemo',131072),('mistral/mistral-nemo-12b-instruct',16000),('mistral/mistral-small',262144),('mistral/mistral-small-2603',262144),('mistral/mistral-small-2603@eu',262144),('mistral/mistral-small-latest',262144),('mistral/mistral-small-latest@eu',262144),('mistral/voxtral-mini-transcribe-3',0),('mistral/voxtral-mini-tts-3',0),('mistral/voxtral-small-latest',32768),('mistral/voxtral-small-latest@eu',32768),('mistral/voxtral-small-transcribe-3',0),('mistral/zai-glm-5-2',1000000),('mistral/zai-glm-5-3',1000000),('mistral4-119b',262144),('mistralai--mistral-medium',262144),('mistralai/Ministral-3-14B-Instruct-2512',100000),('mistralai/Mistral-Medium-3.5-128B',262144),('mistralai/Mistral-Small-24B-Instruct-2501',32768),('mistralai/Mistral-Small-3.2-24B-Instruct-2506',32000),('mistralai/Mistral-Small-4-119B-2603',256000),('mistralai/Voxtral-Small-24B-2507',32000),('mistralai/codestral-2508',256000),('mistralai/completion/models/Ministral-3-14B-Reasoning-2512',262144),('mistralai/completion/models/Ministral-3-3B-Reasoning-2512',262144),('mistralai/devstral-2-123b-instruct-2512',262144),('mistralai/devstral-2512',262144),('mistralai/devstral-small-2505',32768),('mistralai/magistral-small-2506',32768),('mistralai/ministral-14b-2512',262144),('mistralai/ministral-14b-instruct-2512',262144),('mistralai/ministral-3b-2512',131072),('mistralai/ministral-8b-2512',262144),('mistralai/mistral-7b-instruct-v0.3',65536),('mistralai/mistral-large-2407',131072),('mistralai/mistral-large-2512',262144),('mistralai/mistral-large-4',524288),('mistralai/mistral-large-4-0',1048576),('mistralai/mistral-medium-3',131072),('mistralai/mistral-medium-3-5',262144),('mistralai/mistral-medium-3-instruct',131072),('mistralai/mistral-medium-3.1',131072),('mistralai/mistral-medium-3.5',256000),('mistralai/mistral-medium-3.5:thinking',256000),('mistralai/mistral-nemo',131072),('mistralai/mistral-nemo-instruct-2407',16384),('mistralai/mistral-saba',32768),('mistralai/mistral-small-24b-instruct-2501',32768),('mistralai/mistral-small-2603',262144),('mistralai/mistral-small-3-1-24b-instruct-2503',131072),('mistralai/mistral-small-3.2-24b-instruct',256000),('mistralai/mistral-small-4-119b-2603',262144),('mistralai/mistral-small-4-119b-2603:thinking',262144),('mistralai/mixtral-8x22b-instruct',65536),('mistralai/mixtral-8x22b-instruct-v0.1',65536),('mistralai/voxtral-small-24b-2507',32768),('mixedbread/toast-1',131000),('mixtral-8x7B-instruct-v0.1',32000),('mlabonne/NeuralDaredevil-8B-abliterated',8192),('model-router',200000),('moondream/moondream3-preview',32000),('moondream/moondream3.1-9b-a2b',32000),('moonshot-ai/kimi-k2.7-code',262144),('moonshot-ai/kimi-k3',1048576),('moonshot-kimi-k2-instruct',131072),('moonshot.kimi-k2-thinking',262144),('moonshot/kimi-k2.5',262144),('moonshot/kimi-k2.6',262144),('moonshot/kimi-k2.7-code',262144),('moonshot/kimi-k2.7-code-highspeed',262144),('moonshot/kimi-k3',1048576),('moonshot/kimi-k3.1-pro',1048576),('moonshot/kimi-k3.1-pro-highspeed',1048576),('moonshotai.kimi-k2.5',262144),('moonshotai/Kimi-K2-Instruct',131072),('moonshotai/Kimi-K2-Instruct-0905',32768),('moonshotai/Kimi-K2-Thinking',32768),('moonshotai/Kimi-K2.5',262000),('moonshotai/Kimi-K2.6',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('moonshotai/Kimi-K2.6-TEE',262144),('moonshotai/Kimi-K2.6:peft:131072',131072),('moonshotai/Kimi-K2.7-Code',262144),('moonshotai/Kimi-K2.7-Code-Highspeed',262000),('moonshotai/Kimi-K3',1048576),('moonshotai/Kimi-K3-Fast',1000000),('moonshotai/Kimi-K3-TEE',1048576),('moonshotai/Kimi-K3.1-Pro',1000000),('moonshotai/chat-completion/models/Kimi-K2_6',262144),('moonshotai/kimi-k2',131072),('moonshotai/kimi-k2-0905',262144),('moonshotai/kimi-k2-instruct',131072),('moonshotai/kimi-k2-thinking',262144),('moonshotai/kimi-k2-thinking-maas',262144),('moonshotai/kimi-k2.5',262144),('moonshotai/kimi-k2.5:thinking',262144),('moonshotai/kimi-k2.6',262144),('moonshotai/kimi-k2.6:thinking',262144),('moonshotai/kimi-k2.7-code',262144),('moonshotai/kimi-k2.7-code-highspeed',262144),('moonshotai/kimi-k3',1048576),('moonshotai/kimi-k3-fast',1000000),('moonshotai/kimi-k3.1-pro',1048576),('moonshotai/kimi-k3.1-pro-highspeed',1048576),('moonshotai/kimi-latest',1048576),('morph-dsv41flash',1048576),('morph-dsv41flash-1017',1048576),('morph-dsv4flash',1048576),('morph-glm52-744b',1048576),('morph-glm53-744b',1048576),('morph-glm53flash',1048576),('morph-kimik3',1048576),('morph-kimik3-fast',1048576),('morph-v3-fast',262144),('morph-v3-large',262144),('morph/morph-v3-fast',262144),('morph/morph-v3-large',262144),('motif-technologies/motif-3',262144),('multi-qa-mpnet-base-dot-v1',512),('muse-glimmer-30b',131072),('muse-glimmer-30b-tr',131072),('muse-spark-1-1',1048576),('muse-spark-1-2',1048576),('muse-spark-1-3',1048576),('muse-spark-1.1',1048576),('muse-spark-1.2',1048576),('muse-spark-1.2-contributor',1048576),('muse-spark-1.2-contributor-free',1048576),('muse-spark-1.3',1048576),('muse-spark-1.3-contributor',1048576),('muse-spark-1.3-contributor-free',1048576),('muse-spark-open',1048576),('muse-wonder',1048576),('muse-wonder-1.0',1048576),('nano-banana-2',131072),('nano-banana-2-lite',65536),('nano-banana-pro',65536),('nano-gpt-help',6000),('nanogpt/coding-router',1000000),('nanogpt/coding-router:high',1000000),('nanogpt/coding-router:low',1000000),('nanogpt/coding-router:max',1000000),('nanogpt/coding-router:medium',1000000),('nebius/Qwen/Qwen3-235B-A22B-Instruct-2507',262144),('nebius/Qwen/Qwen3-30B-A3B-Instruct-2507',262144),('nebius/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('nebius/deepseek-ai/DeepSeek-V4-Pro-0813',1048576),('nebius/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('nebius/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('nebius/google/gemma-3-27b-it',110000),('nebius/meta-models/muse-spark-open',1048576),('nebius/minimax-m3.1-flash',1048576),('nebius/nvidia/Nemotron-3-Ultra-550b-a55b',1048576),('nebius/nvidia/nemotron-3-super-120b-a12b',262144),('nebius/openai/gpt-oss-120b',131072),('nemotron-3-nano-30b-a3b',262144),('nemotron-3-nano-omni',65536),('nemotron-3-nano-omni-30b-a3b-reasoning',262144),('nemotron-3-nano-omni-30b-a3b-reasoning-free',256000),('nemotron-3-nano-omni@eu',300000),('nemotron-3-nano:30b',1048576),('nemotron-3-super',262144),('nemotron-3-super-120b-a12b',262144),('nemotron-3-super-120b-a12b-free',262144),('nemotron-3-super-120b-a12b:free',262144),('nemotron-3-super-free',204800),('nemotron-3-ultra',262144),('nemotron-3-ultra-550b',1048576),('nemotron-3-ultra-550b-a55b',1000000),('nemotron-3-ultra-550b-a55b-free',1000000),('nemotron-3-ultra-550b-a55b:free',1000000),('nemotron-3-ultra-free',1000000),('nemotron-3-ultra-nvfp4',262144),('nemotron-3.5-content-safety',131072),('nemotron-3.5-lightning-30b-a3b',1048576),('nemotron-3.5-lightning-free',262144),('nemotron-3.5-super-vl',1048576),('nemotron-3.5-super-vl-free',1048576),('nemotron-lightning-3.5-30b-a3b',262144),('nemotron3-super',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('neosmith.intelligent-basic',1000000),('neosmith.intelligent-maestro',1000000),('neosmith.intelligent-pro',1000000),('neosmith.neolite',512000),('nex-agi/Nex-N2-Pro',262144),('nex-agi/nex-n2.5-mini',262144),('nex-agi/nex-n2.5-pro',262144),('nomic-embed-text',8192),('north-mini-code-1-0',256000),('north-mini-code-free',256000),('north-small-translate-09-2026',32768),('nothingiisreal/L3.1-70B-Celeste-V0.1-BF16',32768),('nousresearch/hermes-2-pro-llama-3-8b',8192),('nousresearch/hermes-3-llama-3.1-405b',131072),('nousresearch/hermes-3-llama-3.1-70b',131072),('nousresearch/hermes-4-405b',131072),('nova-2-lite',1000000),('nova-2-lite-v1',1000000),('nova-2-pro-v1',1000000),('nova-lite-v1',300000),('nova-pro-v1',300000),('novita/deepseek-v4-flash',1050000),('novita/deepseek-v4.1-flash',1048576),('novita/deepseek-v4.1-flash-1017',1048576),('novita/gemma-4-26b-a4b-it',262144),('novita/gemma-4-31b-it',262144),('novita/glm-4.5v',65536),('novita/glm-4.6',204800),('novita/glm-4.6v',131072),('novita/glm-4.7',204800),('novita/glm-4.7-flash',200000),('novita/glm-4.7-n',205000),('novita/glm-5',202800),('novita/glm-5.1',204800),('novita/glm-5.2',1048576),('novita/glm-5.3',1048576),('novita/glm-5.3-flash',1048576),('novita/hy3',262144),('novita/kimi-k2',131072),('novita/kimi-k2-thinking',256000),('novita/kimi-k2.6',262144),('novita/kimi-k2.7-code',262144),('novita/kimi-k3',1048576),('novita/ling-3.0-flash',262144),('novita/llama-3.3-70b-instruct',131072),('novita/llama-4-maverick-17b-instruct',1048576),('novita/llama-4-scout-17b-instruct',131072),('novita/minimax-m2.1',205000),('novita/minimax-m2.5',204800),('novita/minimax-m2.7',204800),('novita/minimax-m3.1-flash',1000000),('novita/qwen3-vl-30b-a3b-instruct',131072),('novita/qwen3.5-122b-a10b',262144),('novita/qwen3.6-35b-a3b',262144),('novita/qwen3.7-max',1000000),('novita/qwen3.8-2.4t-a95b',1000000),('novita/qwen3.8-27b',1000000),('novita/qwen3.8-flash',1000000),('novita/qwen3.8-max',1000000),('novita/qwen35-397b-a17b',262144),('novita/step-3.7-flash',262144),('nvidia--llama-3.2-nv-embedqa-1b',8192),('nvidia--llama-nemotron-embed-1b',8192),('nvidia-nemotron-3-5-super-vl-120b-a12b',262144),('nvidia-nemotron-3-super-120b-a12b',262144),('nvidia-nemotron-3-ultra',262144),('nvidia-nemotron-3-ultra-550b-a55b',256000),('nvidia.nemotron-nano-12b-v2',131072),('nvidia.nemotron-nano-3-30b',262144),('nvidia.nemotron-nano-9b-v2',131072),('nvidia.nemotron-super-3-120b',262144),('nvidia/GLM-5.3-Flash-NVFP4',1000000),('nvidia/Llama-3.1-Nemotron-70B-Instruct-HF',16384),('nvidia/Llama-3.3-Nemotron-Super-49B-v1.5',131072),('nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B',262144),('nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B-BF16',65536),('nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B-FP8',1000000),('nvidia/NVIDIA-Nemotron-3-Super-120B-A12B',262144),('nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-BF16',65536),('nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B',262144),('nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B-BF16',65536),('nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B',262144),('nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16',65536),('nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3.5-Super-VL',262144),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B',1048576),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16',65536),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4',262144),('nvidia/Nemotron-3-Nano-30B-A3B',262144),('nvidia/Nemotron-3-Nano-Omni-30B-A3B-Reasoning',262144),('nvidia/Nemotron-3-Nano-Omni-Reasoning-30B-A3B',256000),('nvidia/Nemotron-3-Ultra-550b-a55b',1048576),('nvidia/Nemotron-3.5-Super-VL',1048576),('nvidia/Nemotron-3_5-Lightning',1048576),('nvidia/Qwen3.8-27B-NVFP4',262144),('nvidia/active-speaker-detection',0),('nvidia/cosmos-reason2-8b',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('nvidia/cosmos-transfer2_5-2b',0),('nvidia/llama-nemotron-embed-vl-1b-v2',8192),('nvidia/llama-nemotron-rerank-vl-1b-v2',10240),('nvidia/magpie-tts-zeroshot',0),('nvidia/nemotron-3-nano-30b-a3b',262144),('nvidia/nemotron-3-nano-omni-30b-a3b-reasoning',256000),('nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free',256000),('nvidia/nemotron-3-super-120b-a12b',1048576),('nvidia/nemotron-3-super-120b-a12b:thinking',262144),('nvidia/nemotron-3-ultra-550b-a55b',262144),('nvidia/nemotron-3-ultra-550b-a55b:free',1000000),('nvidia/nemotron-3-ultra-550b-a55b:thinking',1000000),('nvidia/nemotron-3.5-content-safety',131072),('nvidia/nemotron-3.5-lightning',262144),('nvidia/nemotron-3.5-lightning-30b-a3b',1000000),('nvidia/nemotron-3.5-lightning-free',1000000),('nvidia/nemotron-3.5-lightning:free',1000000),('nvidia/nemotron-3.5-lightning:thinking',1000000),('nvidia/nemotron-3.5-super-vl',1048576),('nvidia/nemotron-3.5-super-vl-120b-a12b',1048576),('nvidia/nemotron-3.5-super-vl:free',1000000),('nvidia/nemotron-nano-12b-v2-vl',131072),('nvidia/nemotron-nano-9b-v2',131072),('nvidia/studiovoice',0),('nvidia/synthetic-video-detector',0),('nvidia/usdvalidate',0),('o1',200000),('o1-pro',200000),('o3',200000),('o3-mini',200000),('o3-pro',200000),('o4-mini',200000),('o4-mini@eu',200000),('olafangensan-glm-4.7-flash-heretic',200000),('openai-gpt-4.1',1047576),('openai-gpt-5',400000),('openai-gpt-5-mini',400000),('openai-gpt-5-nano',400000),('openai-gpt-5.1',272000),('openai-gpt-5.2',400000),('openai-gpt-5.2-pro',400000),('openai-gpt-5.3-codex',400000),('openai-gpt-5.4',400000),('openai-gpt-5.4-mini',400000),('openai-gpt-5.4-nano',400000),('openai-gpt-5.4-pro',1050000),('openai-gpt-5.5',1000000),('openai-gpt-5.6-luna',1050000),('openai-gpt-5.6-sol',1050000),('openai-gpt-5.6-terra',1050000),('openai-gpt-52',256000),('openai-gpt-53-codex',400000),('openai-gpt-54',1000000),('openai-gpt-54-mini',400000),('openai-gpt-54-pro',1000000),('openai-gpt-55',1000000),('openai-gpt-55-pro',1000000),('openai-gpt-56-luna',1000000),('openai-gpt-56-luna-pro',1000000),('openai-gpt-56-sol',1000000),('openai-gpt-56-sol-pro',1000000),('openai-gpt-56-terra',1000000),('openai-gpt-56-terra-pro',1000000),('openai-gpt-6-1-sol',1050000),('openai-gpt-6-astra',1050000),('openai-gpt-6-astra-pro',1050000),('openai-gpt-6-luna',1050000),('openai-gpt-6-sol',1050000),('openai-gpt-6.1-terra',1050000),('openai-gpt-61-sol',1050000),('openai-gpt-61-sol-ultrafast',1050000),('openai-gpt-61-terra',1050000),('openai-gpt-image-1',0),('openai-gpt-image-1.5',0),('openai-gpt-image-2',0),('openai-o1',200000),('openai-o3',200000),('openai-o3-mini',200000),('openai.gpt-5.4',1000000),('openai.gpt-5.5',1000000),('openai.gpt-5.6-luna',1050000),('openai.gpt-5.6-sol',1050000),('openai.gpt-5.6-terra',1050000),('openai.gpt-6-astra',1050000),('openai.gpt-6-luna',1050000),('openai.gpt-6-sol',1050000),('openai.gpt-6.1-sol',1050000),('openai.gpt-6.1-terra',1050000),('openai.gpt-oss-120b',131072),('openai.gpt-oss-120b-1:0',131072),('openai.gpt-oss-20b',131072),('openai.gpt-oss-20b-1:0',131072),('openai/chat-completion/models/gpt-oss-120b-high-throughput',131072),('openai/chat-completion/models/gpt-oss-20b',131072),('openai/chat-latest',400000),('openai/dall-e-3',800),('openai/gpt-3.5-turbo',16385),('openai/gpt-3.5-turbo-0613',4095),('openai/gpt-3.5-turbo-16k',16385),('openai/gpt-3.5-turbo-instruct',3500)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('openai/gpt-3.5-turbo-raw',4524),('openai/gpt-4',8191),('openai/gpt-4.1',1047576),('openai/gpt-4.1-fast',1047576),('openai/gpt-4.1-mini',1047576),('openai/gpt-4.1-mini-fast',1047576),('openai/gpt-4.1-nano',1047576),('openai/gpt-4o-mini-transcribe',16000),('openai/gpt-4o-transcribe',16000),('openai/gpt-5',400000),('openai/gpt-5-1',400000),('openai/gpt-5-2',400000),('openai/gpt-5-4',1050000),('openai/gpt-5-5',1050000),('openai/gpt-5-codex',400000),('openai/gpt-5-fast',400000),('openai/gpt-5-image',400000),('openai/gpt-5-image-mini',400000),('openai/gpt-5-mini',400000),('openai/gpt-5-mini-fast',400000),('openai/gpt-5-nano',400000),('openai/gpt-5-pro',400000),('openai/gpt-5-search-api',272000),('openai/gpt-5.1',400000),('openai/gpt-5.1-2025-11-13',400000),('openai/gpt-5.1-codex',400000),('openai/gpt-5.1-codex-max',400000),('openai/gpt-5.1-codex-mini',400000),('openai/gpt-5.1-thinking',400000),('openai/gpt-5.1-thinking-fast',400000),('openai/gpt-5.2',400000),('openai/gpt-5.2-codex',400000),('openai/gpt-5.2-fast',400000),('openai/gpt-5.2-pro',400000),('openai/gpt-5.3-codex',400000),('openai/gpt-5.3-codex-fast',400000),('openai/gpt-5.4',1050000),('openai/gpt-5.4-fast',1050000),('openai/gpt-5.4-image-2',272000),('openai/gpt-5.4-mini',400000),('openai/gpt-5.4-mini-fast',400000),('openai/gpt-5.4-nano',400000),('openai/gpt-5.4-pro',1050000),('openai/gpt-5.5',1050000),('openai/gpt-5.5-fast',1000000),('openai/gpt-5.5-pro',1050000),('openai/gpt-5.6-luna',1050000),('openai/gpt-5.6-luna-fast',1050000),('openai/gpt-5.6-luna-pro',1050000),('openai/gpt-5.6-sol',1050000),('openai/gpt-5.6-sol-fast',1050000),('openai/gpt-5.6-sol-pro',1050000),('openai/gpt-5.6-terra',1050000),('openai/gpt-5.6-terra-fast',1050000),('openai/gpt-5.6-terra-pro',1050000),('openai/gpt-6-astra',1050000),('openai/gpt-6-astra-fast',1050000),('openai/gpt-6-astra-pro',1050000),('openai/gpt-6-luna',1050000),('openai/gpt-6-luna-fast',1050000),('openai/gpt-6-luna-pro',1050000),('openai/gpt-6-sol',1050000),('openai/gpt-6-sol-fast',1050000),('openai/gpt-6-sol-pro',1050000),('openai/gpt-6.1-sol',1050000),('openai/gpt-6.1-sol-fast',1050000),('openai/gpt-6.1-sol-pro',1050000),('openai/gpt-6.1-terra',1050000),('openai/gpt-6.1-terra-fast',1050000),('openai/gpt-6.1-terra-pro',1050000),('openai/gpt-astra-latest',1050000),('openai/gpt-chat-latest',400000),('openai/gpt-image-1-mini',0),('openai/gpt-image-1.5',0),('openai/gpt-image-2.5-flare',0),('openai/gpt-image-2.5-sunburst',0),('openai/gpt-latest',1050000),('openai/gpt-live-1',0),('openai/gpt-live-transcribe',0),('openai/gpt-luna-latest',1050000),('openai/gpt-mini-latest',1050000),('openai/gpt-oss-120b',131072),('openai/gpt-oss-120b-maas',131072),('openai/gpt-oss-120b:peft:131072',131072),('openai/gpt-oss-20b',131072),('openai/gpt-oss-20b-maas',131072),('openai/gpt-oss-safeguard-20b',131072),('openai/gpt-pro-latest',1050000),('openai/gpt-realtime-1.5',32000),('openai/gpt-realtime-mini',32000),('openai/gpt-realtime-whisper',16000),('openai/gpt-sol-latest',1050000),('openai/gpt-terra-latest',1050000),('openai/gpt-transcribe',0),('openai/o1',200000),('openai/o1-pro',200000),('openai/o3',200000),('openai/o3-deep-research',200000),('openai/o3-fast',200000),('openai/o3-mini',200000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('openai/o3-mini-high',200000),('openai/o3-mini-low',200000),('openai/o3-pro',200000),('openai/o3-pro-2025-06-10',200000),('openai/o4-mini',200000),('openai/o4-mini-deep-research',200000),('openai/sora-2',0),('openai/sora-2-pro',0),('openai/text-embedding-3-large',8192),('openai/text-embedding-3-small',8192),('openai/text-embedding-ada-002',8192),('openai/tts-1',0),('openai/tts-1-hd',0),('openai/whisper-1',0),('openai/whisper-large-v3',448),('openai/whisper-large-v3-turbo',448),('openrouter/auto',2000000),('openrouter/free',200000),('openrouter/fusion',1000000),('openrouter/pareto-code',2000000),('orca/orcacyber-minimax-m3.1-flash',261632),('orca/orcacyber-qwen3.8-flash-next',261632),('orca/orcacyber-zero-1.5',999488),('orcarouter/free',65536),('orcarouter/fusion',1000000),('orcarouter/fusion-flash',200000),('orcarouter/fusion-mini',1000000),('ornith-ai/Ornith-1.5-35B-A3B',262144),('ornith-ai/ornith-1.5-122b',262144),('ornith-ai/ornith-1.5-35b-a3b',262144),('ornith-ai/ornith-1.5-35b-a3b:thinking',262144),('osmosis/osmosis-structure-0.6b',4000),('ovhcloud/gpt-oss-120b',131072),('ovhcloud/gpt-oss-20b',131072),('paddlepaddle/paddleocr-vl',16384),('pamanseau/OpenReasoning-Nemotron-32B',32768),('particle-ai/particle-1',1048576),('particle/particle-1',1048576),('perceptron/perceptron-mk1',32768),('perceptron/perceptron-mk1.5',36864),('perplexity/deepseek-v4-pro-0813',1000000),('perplexity/glm-5.3',1000000),('perplexity/glm-5.3-flash',1000000),('perplexity/kimi-k3',1048576),('perplexity/nemotron-3.5-super-120b-a12b',1048576),('perplexity/pplx-embed-v1-0.6b',32000),('perplexity/pplx-embed-v1-4b',32000),('perplexity/sonar',127072),('perplexity/sonar-pro',200000),('perplexity/sonar-pro-search',200000),('perplexityai/sonar',127072),('perplexityai/sonar-pro',200000),('phi-4-reasoning',32000),('phi-4-reasoning-plus',32000),('poetools/claude-code',0),('pokee-isaac',250000),('poolside/laguna-m.1',262144),('poolside/laguna-s-2.1',1000000),('poolside/laguna-xs-2.1',262144),('pqhaz/DeepSeek-V4.1-Flash-1017-heretic',512000),('pqhaz/DeepSeek-V4.1-Flash-1017-heretic:thinking',512000),('prism',1000000),('prism-core',1000000),('prism-ml/ternary-bonsai-2-27b',262144),('prism-ml/ternary-bonsai-2-9b',262144),('public/deepseek-r1',131072),('public/deepseek-v3',131072),('public/minimax-m25',204800),('publicai/apertus-70b-instruct',65536),('publicai/apertus-8b-instruct',65536),('pulse-alpha-free',1048576),('quartz/gemini-3.1-pro-preview',1048576),('quiverai/arrow-2',131072),('quiverai/arrow-2-telos',131072),('qvq-max',131072),('qwen-3-6-plus',1000000),('qwen-3-7-max',1000000),('qwen-3-7-plus',1000000),('qwen-3-8-2-4t-a95b',262144),('qwen-3-8-27b',262144),('qwen-3-8-flash',1000000),('qwen-3-8-max',1000000),('qwen-3.6-plus',1000000),('qwen-3.8-27b',262128),('qwen-3.8-27b-flex',262128),('qwen-deep-research',1000000),('qwen-doc-turbo',131072),('qwen-flash',1000000),('qwen-image',8192),('qwen-image-2.0',8192),('qwen-image-2.0-pro',8192),('qwen-image-2.1',8192),('qwen-long',10000000),('qwen-math-plus',4096),('qwen-math-turbo',4096),('qwen-max',32768),('qwen-mt-plus',16384),('qwen-mt-turbo',16384),('qwen-omni-turbo',32768),('qwen-omni-turbo-realtime',32768)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('qwen-plus',131072),('qwen-plus-character',32768),('qwen-plus-character-ja',8192),('qwen-plus-latest',1000000),('qwen-turbo',1000000),('qwen-vl-max',131072),('qwen-vl-ocr',34096),('qwen-vl-plus',131072),('qwen.qwen3-235b-a22b-2507-v1:0',262144),('qwen.qwen3-32b-v1:0',32768),('qwen.qwen3-coder-30b-a3b-v1:0',262144),('qwen.qwen3-coder-480b-a35b-v1:0',131072),('qwen.qwen3-coder-next',262144),('qwen.qwen3-next-80b-a3b',262144),('qwen.qwen3-vl-235b-a22b',262144),('qwen/deepseek-v4-flash-0731',1000000),('qwen/deepseek-v4-pro-0813',1000000),('qwen/deepseek-v4.1-flash',1000000),('qwen/deepseek-v4.1-flash-1017',1000000),('qwen/qwen-2.5-72b-instruct',32768),('qwen/qwen-2.5-7b-instruct',32768),('qwen/qwen-2.5-7b-vision-instruct',125000),('qwen/qwen-2.5-coder-32b-instruct',32768),('qwen/qwen-flash',1000000),('qwen/qwen-image',0),('qwen/qwen-image-edit',0),('qwen/qwen-max',32768),('qwen/qwen-mt-plus',4096),('qwen/qwen-plus',1000000),('qwen/qwen2.5-coder-32b-instruct',32000),('qwen/qwen3-14b',40960),('qwen/qwen3-235b-a22b',131072),('qwen/qwen3-235b-a22b-2507',262144),('qwen/qwen3-235b-a22b-fp8',40960),('qwen/qwen3-235b-a22b-instruct-2507',131072),('qwen/qwen3-235b-a22b-instruct-2507-maas',262144),('qwen/qwen3-30b-a3b',40960),('qwen/qwen3-30b-a3b-2507',262144),('qwen/qwen3-30b-a3b-fp8',40960),('qwen/qwen3-30b-a3b-instruct-2507',262144),('qwen/qwen3-32b',131072),('qwen/qwen3-32b-fp8',40960),('qwen/qwen3-8b',41000),('qwen/qwen3-coder',262144),('qwen/qwen3-coder-30b',262144),('qwen/qwen3-coder-30b-a3b-instruct',262144),('qwen/qwen3-coder-480b-a35b-instruct',131072),('qwen/qwen3-coder-flash',1000000),('qwen/qwen3-coder-next',262144),('qwen/qwen3-coder-plus',1000000),('qwen/qwen3-embedding-4b',32000),('qwen/qwen3-embedding-8b',32768),('qwen/qwen3-max',256000),('qwen/qwen3-max-preview',256000),('qwen/qwen3-next-80b-a3b-instruct',262144),('qwen/qwen3-next-80b-a3b-thinking',131072),('qwen/qwen3-omni-30b-a3b-thinking',65536),('qwen/qwen3-reranker-8b',32768),('qwen/qwen3-vl-235b-a22b-instruct',262144),('qwen/qwen3-vl-235b-a22b-thinking',131072),('qwen/qwen3-vl-30b-a3b-instruct',262144),('qwen/qwen3-vl-30b-a3b-thinking',262144),('qwen/qwen3-vl-8b-instruct',262144),('qwen/qwen3-vl-flash',262144),('qwen/qwen3-vl-plus',262144),('qwen/qwen3.5-122b-a10b',262144),('qwen/qwen3.5-122b-a10b:thinking',131072),('qwen/qwen3.5-27b',262144),('qwen/qwen3.5-27b:thinking',260096),('qwen/qwen3.5-35b-a3b',262144),('qwen/qwen3.5-35b-a3b:thinking',260096),('qwen/qwen3.5-397b-a17b',262144),('qwen/qwen3.5-397b-a17b:thinking',262144),('qwen/qwen3.5-4b',262144),('qwen/qwen3.5-9b',262144),('qwen/qwen3.5-flash',1000000),('qwen/qwen3.5-flash-02-23',1000000),('qwen/qwen3.5-flash:thinking',991808),('qwen/qwen3.5-omni-flash',49152),('qwen/qwen3.5-omni-plus',983616),('qwen/qwen3.5-plus',1000000),('qwen/qwen3.5-plus-02-15',1000000),('qwen/qwen3.5-plus-20260420',1000000),('qwen/qwen3.5-plus:thinking',983616),('qwen/qwen3.6-27b',262144),('qwen/qwen3.6-27b:thinking',262144),('qwen/qwen3.6-35b-a3b',262144),('qwen/qwen3.6-35b-a3b:thinking',1048576),('qwen/qwen3.6-flash',1000000),('qwen/qwen3.6-max-preview',256000),('qwen/qwen3.6-plus',1000000),('qwen/qwen3.7-flash',1000000),('qwen/qwen3.7-flash:thinking',983616),('qwen/qwen3.7-max',1000000),('qwen/qwen3.7-max:thinking',1000000),('qwen/qwen3.7-plus',1000000),('qwen/qwen3.7-plus:thinking',983616),('qwen/qwen3.8-2.4t-a95b',1048576),('qwen/qwen3.8-27b',1024000),('qwen/qwen3.8-27b-antislop',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('qwen/qwen3.8-27b-cybersecurity',262144),('qwen/qwen3.8-27b-darkidol',262144),('qwen/qwen3.8-27b-fable',524288),('qwen/qwen3.8-27b-fimi',262144),('qwen/qwen3.8-27b-hemmingway',262144),('qwen/qwen3.8-27b-kimiko',262144),('qwen/qwen3.8-27b-kiwen',262144),('qwen/qwen3.8-27b-novelist',262144),('qwen/qwen3.8-27b-queen',524288),('qwen/qwen3.8-27b-swift',262144),('qwen/qwen3.8-27b-synthia',262144),('qwen/qwen3.8-27b-uncensored',1048576),('qwen/qwen3.8-27b-uncensored:thinking',1048576),('qwen/qwen3.8-27b:thinking',1048576),('qwen/qwen3.8-flash',1000000),('qwen/qwen3.8-flash-next',262144),('qwen/qwen3.8-max',1000000),('qwen/qwen3.8-max-0902',1000000),('qwen/qwen3.8-max-preview',1000000),('qwen/qwen3.8-max-prime',1000000),('qwen/qwen3.8-max:thinking',991000),('qwen/qwen3.8-omni-flash',1000000),('qwen/qwenCoder/models/Qwen3-Coder-30B-A3B-Instruct',262144),('qwen/qwenLM/models/Qwen3-30B-A3B-Instruct-2507',262144),('qwen/qwenLM/models/Qwen3-30B-A3B-Thinking-2507',262144),('qwen2-5-omni-7b',32768),('qwen2.5-coder-7b-fast',32000),('qwen2.5-vl-72b-instruct',32768),('qwen3-14b',32768),('qwen3-235b-a22b-instruct-2507',262144),('qwen3-235b-a22b-thinking',262144),('qwen3-235b-a22b-thinking-2507',262144),('qwen3-30b-a3b',32768),('qwen3-30b-a3b-thinking-2507',126000),('qwen3-32b',40960),('qwen3-5-122b-a10b',258048),('qwen3-5-27b',258048),('qwen3-5-35b-a3b',258048),('qwen3-5-397b-a17b',258048),('qwen3-5-4b',262144),('qwen3-5-9b',262144),('qwen3-5-flash',995904),('qwen3-5-plus',983616),('qwen3-6-27b',229376),('qwen3-6-35b',16384),('qwen3-6-35b-a3b',131072),('qwen3-6-flash',983616),('qwen3-6-plus',983616),('qwen3-7-flash',983616),('qwen3-7-max',983616),('qwen3-7-plus',983616),('qwen3-8-27b',262144),('qwen3-8-flash',983616),('qwen3-8-max',983616),('qwen3-8-max-0902',983616),('qwen3-8-omni-flash',1006592),('qwen3-8b',131072),('qwen3-asr-flash',53248),('qwen3-coder',262144),('qwen3-coder-480b-a35b-instruct',262000),('qwen3-coder-480b-a35b-instruct-turbo',256000),('qwen3-coder-flash',997952),('qwen3-coder-next',262144),('qwen3-coder-plus',1000000),('qwen3-coder:30b',262144),('qwen3-embedding-0.6b',8000),('qwen3-embedding-4b',32000),('qwen3-embedding-8b',32768),('qwen3-livetranslate-flash-realtime',53248),('qwen3-max',131072),('qwen3-max-2025-09-23',258048),('qwen3-max-2026-01-23',262144),('qwen3-max-preview',256000),('qwen3-next-80b',256000),('qwen3-next-80b-a3b-instruct',131072),('qwen3-next-80b-a3b-thinking',131072),('qwen3-omni-flash',65536),('qwen3-omni-flash-realtime',65536),('qwen3-reranker-4b',32768),('qwen3-tts-voicedesign',32768),('qwen3-vl-235b-a22b',131072),('qwen3-vl-235b-a22b-instruct',262144),('qwen3-vl-235b-a22b-instruct-original',32768),('qwen3-vl-30b-a3b',131072),('qwen3-vl-30b-a3b-instruct',262144),('qwen3-vl-plus',262144),('qwen3.5-0.8b',32768),('qwen3.5-122b',262144),('qwen3.5-122b-a10b',262144),('qwen3.5-27b',262144),('qwen3.5-2b',32768),('qwen3.5-35b-a3b',262144),('qwen3.5-397b-a17b',262144),('qwen3.5-397b-a17b:free',262144),('qwen3.5-4b',32768),('qwen3.5-9b',262144),('qwen3.5-flash',1000000),('qwen3.5-plus',262144),('qwen3.6',262144),('qwen3.6-27b',16384)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('qwen3.6-35b',256000),('qwen3.6-35b-a3b',262144),('qwen3.6-35b-fast',131056),('qwen3.6-35b-flex',131056),('qwen3.6-flash',983616),('qwen3.6-max-preview',240000),('qwen3.6-plus',262144),('qwen3.6-plus-free',262144),('qwen3.6:27b',262144),('qwen3.7-flash',983616),('qwen3.7-max',1000000),('qwen3.7-max-2026-06-08',1000000),('qwen3.7-plus',1000000),('qwen3.8-2.4T-A95B',262144),('qwen3.8-2.4T-A95B@eu',1000000),('qwen3.8-2.4t-a95b',1010000),('qwen3.8-27b',262144),('qwen3.8-flash',1000000),('qwen3.8-flash-free',1000000),('qwen3.8-flash-next',262144),('qwen3.8-flash-next@eu',262144),('qwen3.8-max',1000000),('qwen3.8-max-free',1000000),('qwen3.8-max-preview',1000000),('qwen3.8-omni-flash',983616),('qwen35-122b-a10b',262144),('qwen35-397b-a17b',262144),('qwen3guard-gen-0.6b',32768),('qwen3guard-gen-8b',32768),('qwq-plus',131072),('ranoai/deepseek-v4-flash',1000000),('recraft/recraft-v2',512),('recraft/recraft-v3',512),('recraft/recraft-v4',0),('recraft/recraft-v4-pro',0),('recraft/recraft-v4.1',0),('recraft/recraft-v4.1-flash',0),('recraft/recraft-v4.1-pro',0),('recraft/recraft-v4.1-utility',0),('recraft/recraft-v4.1-utility-pro',0),('recursive/flint-v1.0:free',262144),('reflection-ai/beam-1.0-501b-a23b',262144),('reflection-beam',1048576),('reflection/Beam-1.0-501B-A23B',1048576),('reflection/beam',1048576),('reflection/beam-1.0',1048576),('reflection/beam-1.0-501b-a23b',1048576),('reflection/beam-free',1048576),('reka-ai/deepseek-v4.1-flash',1048576),('reka-ai/deepseek-v4.1-flash-1017',1048576),('reka-ai/glm-5.3',1048576),('reka-ai/glm-5.3-flash',1048576),('reka-ai/reka-edge-2603',16384),('reka-edge-2603',16384),('reka/reka-edge-2603',16384),('reka/reka-flash-3',65536),('rekaai/reka-edge',16384),('rekaai/reka-flash-3',65536),('relace/relace-apply-3',256000),('relace/relace-search',256000),('ricursiveai/ripple-65b-preview',1048576),('ring-2.6-1t',262144),('ring-2.6-1t-free',262000),('runpod/glm-5.3',262144),('runpod/kimi-k3',1048576),('runpod/kimi-k3.1-pro',1048576),('runpod/kimi-k3.1-pro-highspeed',1048576),('runware/deepseek-v4-flash',1048576),('runware/deepseek-v4-pro',1048576),('runware/deepseek-v4.1-flash',1048576),('runware/deepseek-v4.1-flash-1017',1048576),('runware/gemma-4-31b-it',262144),('runware/glm-5.2',1024000),('runware/glm-5.3',1000000),('runware/glm-5.3-flash',1000000),('runware/kimi-k3',1048576),('runwayml/runway',256),('runwayml/runway-gen-4-turbo',256),('sakana-namazu',262144),('sakana/fugu-max',1000000),('sakana/fugu-ultra',1000000),('sakana/fugu-ultra-v1.1',1000000),('sakana/fugu-ultra-v2',1000000),('sakana/fugu-ultra-v2.0',1000000),('sakana/namazu',256000),('sakana/sakana-namazu',262144),('sao10k/l3-lunaris-8b',8192),('sao10k/l3.1-euryale-70b',131072),('sap-abap-1',32768),('sarvam-105b',131072),('sarvam-30b',65536),('sarvam/sarvam-105b',131072),('scaledown/extract',1000000),('scaledown/scaledown-extract-1',1000000),('scaledown/scaledown-summarize-1',1000000),('scaledown/summarize',1000000),('scaleway/deepseek-v4-flash-0731',256000),('scaleway/deepseek-v4.1-flash',256000),('scaleway/deepseek-v4.1-flash-1017',1000000),('scaleway/gemma-3-27b-it',40000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('scaleway/qwen3-235b-a22b-instruct-2507',250000),('sciforium/deepseek-v4.1-flash-1017',1048576),('scx-ai-gp/deepseek-v4.1-flash',1000000),('scx-ai-gp/glm-5.2',1000000),('scx-ai-gp/glm-5.2-fast',1000000),('scx-ai-gp/glm-5.3',1000000),('scx-ai-gp/glm-5.3-fast',1000000),('scx-ai-gp/glm-5.3-flash',1048576),('scx-ai-gp/kimi-k2.7-code',262144),('scx-ai-gp/kimi-k3',1048576),('scx-ai-gp/qwen3.8-max',1000000),('scx-ai/gpt-oss-120b',131072),('scx-ai/minimax-m2.7',196608),('scx-ai/qwen3-32b',32768),('seed-1-6-250615',256000),('seed-1-6-250915',256000),('seed-1-6-flash-250715',256000),('seed-1-8-251228',256000),('seed-1.8',256000),('seed-2-0-code',229096),('seed-2-0-code-preview-260328',262144),('seed-2-0-lite',229096),('seed-2-0-lite-260428',262144),('seed-2-0-mini',229156),('seed-2-0-mini-260428',262144),('seed-2-0-pro',229096),('seed-2-0-pro-260328',262144),('seed-2-1-turbo',229093),('seed-2.0-code',256000),('seed-2.0-mini',256000),('seed-2.0-pro',256000),('sensenova-6.8-flash-lite',262144),('sference/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('sference/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('shisa-ai/shisa-v2.1-llama3.3-70b',32768),('sicariussicariistuff/assistant-pepe-32b',40960),('siliconflow/deepseek-r1-0528',163840),('siliconflow/deepseek-v3-0324',163840),('siliconflow/deepseek-v3.1-terminus',163840),('siliconflow/deepseek-v3.2',163840),('solar-mini',32768),('solar-mini4',524288),('solar-pro2',65536),('solar-pro3',131072),('solar-pro4',524288),('sonar',130000),('sonar-pro',200000),('sonar-reasoning',127000),('soob3123/GrayLine-Qwen3-8B',32768),('soob3123/Veiled-Calla-12B',32768),('soob3123/amoral-gemma3-27B-v2',32768),('space-bunny',1048576),('space-bunny-free',1048576),('spacexai/grok-4.20-multi-agent',2000000),('spacexai/grok-4.20-multi-agent-beta',2000000),('spacexai/grok-4.20-non-reasoning',2000000),('spacexai/grok-4.20-non-reasoning-beta',2000000),('spacexai/grok-4.20-reasoning',2000000),('spacexai/grok-4.20-reasoning-beta',2000000),('spacexai/grok-4.3',1000000),('spacexai/grok-4.5',500000),('spacexai/grok-4.6',500000),('spacexai/grok-4.7',500000),('spacexai/grok-build-0.1',256000),('spacexai/grok-imagine-image',16000),('spacexai/grok-imagine-image-2.0',64000),('spacexai/grok-imagine-video',0),('spacexai/grok-imagine-video-1.5',1024),('spacexai/grok-imagine-video-1.5-lite',1024),('spacexai/grok-stt',0),('spacexai/grok-tts',15000),('speakleash/Bielik-11B-v3.0-Instruct',32000),('speakleash/bielik-11b-v3.0-instruct',32768),('stabilityai/stablediffusionxl',200),('stable-diffusion-3.5-large',256),('standardcompute',1000000),('stealth/crouton-alpha',1048576),('stealth/glyph-cluster',256000),('step-3-5-flash',262144),('step-3-5-flash-2603',262144),('step-3-7-flash',262144),('step-3-7-flash:free',256000),('step-3.5-flash',256000),('step-3.5-flash-2603',256000),('step-3.7-flash',262144),('step-3.7-flash:free',256000),('step-5-preview',1000000),('step-5-preview-free',1000000),('step-router-v1',256000),('step-tts-2',0),('stepaudio-2.5-asr',0),('stepaudio-2.5-tts',0),('stepfun-ai/Step-3.5-Flash',262000),('stepfun-ai/Step-3.7-Flash',262144),('stepfun-ai/Step-5-Preview',1048576),('stepfun-ai/gelab-zero-4b-preview',8192),('stepfun-ai/step-3.5-flash',262144),('stepfun-ai/step-3.5-flash-2603',262144),('stepfun-ai/step-5-preview',1048576),('stepfun/Step-3.5-Flash',256000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('stepfun/Step-3.7-Flash',256000),('stepfun/Step-5-Preview',1000000),('stepfun/step-3.5-flash',262144),('stepfun/step-3.7-flash',262144),('stepfun/step-3.7-flash:thinking',262144),('stepfun/step-5-preview',1048576),('subconscious/deepseek-v4.1-flash-marathon',5000000),('subconscious/glm-5.3-marathon',5000000),('swiss-ai/Apertus-v1.5-70B',100000),('synth-2.5-flash',30000),('synth-2.5-pro',30000),('tc-code-latest',131072),('tencent/Hunyuan-A13B-Instruct',131000),('tencent/Hy3',262144),('tencent/Hy4',0),('tencent/Hy4-preview',1000000),('tencent/deepseek-v4-flash',1000000),('tencent/deepseek-v4-pro',1000000),('tencent/deepseek-v4-pro-0813',1000000),('tencent/deepseek-v4.1-flash',1000000),('tencent/deepseek-v4.1-flash-1017',1000000),('tencent/glm-5',200000),('tencent/glm-5-turbo',200000),('tencent/glm-5.1',200000),('tencent/glm-5.2',1000000),('tencent/glm-5.3',1000000),('tencent/glm-5.3-flash',1000000),('tencent/glm-5.3-flashx',1000000),('tencent/glm-5v-turbo',200000),('tencent/hunyuan-a13b-instruct',131072),('tencent/hy-mt2-1.8b',8192),('tencent/hy-mt2-30b-a3b',8192),('tencent/hy-mt2-7b',8192),('tencent/hy-mt2-lite',8000),('tencent/hy-mt2-plus',8192),('tencent/hy-mt2-pro',8000),('tencent/hy3',262144),('tencent/hy3-free',256000),('tencent/hy3-paid',256000),('tencent/hy3-preview',262144),('tencent/hy4',1048576),('tencent/hy4-preview',1048576),('tencent/kimi-k2.6',262144),('tencent/kimi-k2.7-code',262144),('tencent/kimi-k2.7-code-highspeed',262144),('tencent/kimi-k2.8-preview',1000000),('tencent/kimi-k3',1048576),('tencent/mimo-v2.6-flash',1000000),('tencent/mimo-v2.6-pro',1000000),('tencent/minimax-m2.7',200000),('tencent/minimax-m3',1000000),('tencent/step-5-preview',1000000),('tensorx/deepseek/deepseek-r1-0528',164000),('tensorx/deepseek/deepseek-v4-flash-0731',1048576),('tensorx/deepseek/deepseek-v4-pro-0813',1048576),('tensorx/deepseek/deepseek-v4.1-flash',1048576),('tensorx/deepseek/deepseek-v4.1-flash-1017',1048576),('tensorx/moonshotai/kimi-k2.5',262144),('text-embedding-3-large',8191),('text-embedding-3-small',8191),('text-embedding-ada-002',8192),('text-max',1000000),('text-prime',196608),('thedrummer/cydonia-24b-v4.1',131072),('thedrummer/skyfall-36b-v2',32768),('thedrummer/unslopnemo-12b',1024000),('thinkingmachines/Inkling',1048576),('thinkingmachines/Inkling-NVFP4',1048576),('thinkingmachines/Inkling-Small',524288),('thinkingmachines/Inkling-Small:peft:262144',262144),('thinkingmachines/Inkling-Small:peft:262144:sampling-nvfp4',262144),('thinkingmachines/Inkling-Small:thinking',524288),('thinkingmachines/Inkling:peft:262144',262144),('thinkingmachines/Inkling:peft:262144:sampling-nvfp4',262144),('thinkingmachines/inkling',524288),('thinkingmachines/inkling-small',524288),('thinkingmachines/inkling:thinking',1040000),('tiny-aya-earth',8000),('tiny-aya-fire',8000),('tiny-aya-global',8000),('tiny-aya-water',8000),('together-ai/deepseek-v4-pro',1048576),('together-ai/deepseek-v4.1-flash',1048576),('together-ai/deepseek-v4.1-flash-1017',1048576),('together-ai/glm-4.7',202752),('together-ai/glm-5.3',1048576),('together-ai/glm-5.3-flash',1048576),('together-ai/gpt-oss-120b',131072),('together-ai/kimi-k3',1000000),('together-ai/minimax-m3',524288),('together-ai/minimax-m3.1-flash',1048576),('together-ai/muse-glimmer-30b',131072),('together_ai/deepseek-ai/DeepSeek-V4-Pro-0813',1048576),('together_ai/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('together_ai/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('together_ai/meta-models/Muse-Glimmer-30B',131072),('together_ai/openai/gpt-oss-120b',131072),('together_ai/reflection/Beam-1.0-501B-A23B',1048576),('together_ai/thinkingmachines/Inkling',524288),('tongyi-intent-detect-v3',8192)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('topaz/proteus',0),('topaz/starlight-precise-2.6',0),('topaz/wonder-3.5',0),('topazlabs-co/topazlabs',204),('trendyol-asure-12b',40960),('trinity-large-preview-free',131072),('trinity-large-thinking',262144),('trustedrouter/auto',1000000),('trustedrouter/cheap',1000000),('trustedrouter/e2e',1000000),('trustedrouter/fast',1000000),('trustedrouter/synth',1000000),('trustedrouter/synth-code',1000000),('trustedrouter/zdr',1000000),('trytako/tako',2048),('umans-coder',1048576),('umans-deepseek-v4-flash-0731',1048576),('umans-deepseek-v4.1-flash',1048576),('umans-deepseek-v4.1-flash-1017',1048576),('umans-flash',262144),('umans-glm-5.3',1048576),('umans-glm-5.3-flash',1048576),('umans-kimi-k3',1048576),('umans-qwen3.6-35b-a3b',262144),('unbiased/pareto',262144),('unbiased/pareto-26.10',1048576),('unbiased/pareto-26.9',262144),('undi95/remm-slerp-l2-13b',6144),('universal-summarizer',32768),('unsloth/gemma-3-12b-it',131072),('unsloth/qwen3.8-27b-gguf',101072),('upstage/solar-mini4',524288),('upstage/solar-mini4:thinking',524288),('upstage/solar-pro-3',131072),('upstage/solar-pro2',65536),('upstage/solar-pro3',131072),('upstage/solar-pro4',524288),('upstage/solar-pro4:thinking',524288),('us.amazon.nova-2-lite-v1:0',1000000),('us.amazon.nova-lite-v1:0',300000),('us.amazon.nova-premier-v1:0',1000000),('us.amazon.nova-pro-v1:0',300000),('us.anthropic.claude-fable-5',1000000),('us.anthropic.claude-fable-5-1',1000000),('us.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('us.anthropic.claude-haiku-5-5',1000000),('us.anthropic.claude-opus-4-1-20250805-v1:0',200000),('us.anthropic.claude-opus-4-5-20251101-v1:0',200000),('us.anthropic.claude-opus-4-6-v1',1000000),('us.anthropic.claude-opus-4-7',1000000),('us.anthropic.claude-opus-4-8',1000000),('us.anthropic.claude-opus-5',1000000),('us.anthropic.claude-opus-5-5',1000000),('us.anthropic.claude-sonnet-4-20250514-v1:0',200000),('us.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('us.anthropic.claude-sonnet-4-6',1000000),('us.anthropic.claude-sonnet-5',1000000),('us.anthropic.claude-sonnet-5-5',1000000),('us.meta.llama4-maverick-17b-instruct-v1:0',1000000),('us.meta.llama4-scout-17b-instruct-v1:0',10000000),('us.moonshotai.kimi-k3',1048576),('us.openai.gpt-5.6-luna',1050000),('us.openai.gpt-5.6-sol',1050000),('us.openai.gpt-5.6-terra',1050000),('us.openai.gpt-6-astra',1050000),('us.openai.gpt-6-luna',1050000),('us.openai.gpt-6-sol',1050000),('us.openai.gpt-6.1-sol',1050000),('us.openai.gpt-6.1-terra',1050000),('us.writer.palmyra-x4-v1:0',122880),('us.writer.palmyra-x5-v1:0',1040000),('us.xai.grok-4.6',500000),('us.xai.grok-4.7',500000),('us.zai.glm-5.3',1000000),('vertex-anthropic/claude-haiku-4-5',200000),('vertex-anthropic/claude-opus-4-5-20251101',200000),('vertex-anthropic/claude-opus-4-6',1000000),('vertex-anthropic/claude-opus-4-7',1000000),('vertex-anthropic/claude-sonnet-4-5',200000),('vertex-anthropic/claude-sonnet-4-6',1000000),('vertex-anthropic/claude-sonnet-5',1000000),('vertex-openai/grok-4-20-non-reasoning',2000000),('vertex-openai/grok-4-20-reasoning',2000000),('vertex-openai/grok-4-6',500000),('vertex-openai/grok-4-7',524288),('vertex/gemini-2.5-flash-image',32768),('vertex/gemini-3-flash-preview',1048576),('vertex/gemini-3-pro-image',65536),('vertex/gemini-3.1-flash-image',131072),('vertex/gemini-3.1-flash-lite',1048576),('vertex/gemini-3.1-flash-lite-image',65536),('vertex/gemini-3.1-flash-lite@eu',1048576),('vertex/gemini-3.1-flash-lite@us',1048576),('vertex/gemini-3.1-pro-preview',1048576),('vertex/gemini-3.5-flash',1048576),('vertex/gemini-3.5-flash-lite',1048576),('vertex/gemini-3.5-flash-lite@eu',1048576),('vertex/gemini-3.5-flash-lite@us',1048576),('vertex/gemini-3.5-flash@eu',1048576),('vertex/gemini-3.5-flash@us',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('vertex/gemini-3.6-flash',1048576),('vertex/gemini-3.6-flash@eu',1048576),('vertex/gemini-3.6-flash@us',1048576),('vertex/gemini-3.7-flash',1048576),('vertex/gemini-3.7-flash@eu',1048576),('vertex/gemini-3.7-flash@us',1048576),('vertex/gemini-3.8-flash',1048576),('vertex/gemini-3.8-flash@eu',1048576),('vertex/gemini-3.8-flash@us',1048576),('vertex/gemini-4-argon',1048576),('vertex/gemini-4-argon@eu',1048576),('vertex/gemini-4-argon@us',1048576),('vertex/gemini-flash-latest',1048576),('vertex/gemini-nano-banana-2.1',131072),('vertex/gemini-pro-latest',1048576),('vispark/vision-large',1000000),('vispark/vision-medium',1000000),('vispark/vision-small',1000000),('viv-fast',1000000),('volcengine/doubao-seed-1.8',256000),('volcengine/doubao-seed-2.0-code',256000),('volcengine/doubao-seed-2.0-lite',256000),('volcengine/doubao-seed-2.0-mini',256000),('volcengine/doubao-seed-2.0-pro',256000),('volcengine/doubao-seed-2.1-pro',256000),('volcengine/doubao-seed-2.1-turbo',256000),('volcengine/doubao-seed-character',256000),('volcengine/doubao-seed-code',256000),('volcengine/doubao-seed-evolving',256000),('voxtral-mini-3b',32000),('voxtral-mini-latest',0),('voxtral-mini-tts-latest',0),('voxtral-small-24b-2507',32768),('voxtral-small-2507',32000),('voxtral-small-latest',32768),('voyage/rerank-2.5',32000),('voyage/rerank-2.5-lite',32000),('voyage/rerank-3',32000),('voyage/rerank-3-lite',32000),('voyage/voyage-3-large',32000),('voyage/voyage-3.5',32000),('voyage/voyage-3.5-lite',32000),('voyage/voyage-4',32000),('voyage/voyage-4-large',32000),('voyage/voyage-4-lite',32000),('voyage/voyage-code-2',16000),('voyage/voyage-code-3',32000),('voyage/voyage-finance-2',32000),('voyage/voyage-law-2',16000),('wan2-2-t2v-a14b',100),('wan2.7-image',8192),('wan2.7-image-pro',8192),('wanx/wan-v2-6',400000),('whisper-large-v3',448),('whisper-large-v3-turbo',448),('writer.palmyra-x4-v1:0',122880),('writer.palmyra-x5-v1:0',1040000),('writer/palmyra-x5',1040000),('x-ai/grok-4',256000),('x-ai/grok-4-20-0309-non-reasoning',2000000),('x-ai/grok-4-fast',2000000),('x-ai/grok-4-fast-non-reasoning',2000000),('x-ai/grok-4-fast-reasoning',2000000),('x-ai/grok-4.1-fast',2000000),('x-ai/grok-4.1-fast-non-reasoning',2000000),('x-ai/grok-4.1-fast-reasoning',20000000),('x-ai/grok-4.2-fast',2000000),('x-ai/grok-4.2-fast-non-reasoning',2000000),('x-ai/grok-4.20',2000000),('x-ai/grok-4.20-multi-agent',2000000),('x-ai/grok-4.3',1000000),('x-ai/grok-4.5',500000),('x-ai/grok-4.6',500000),('x-ai/grok-4.7',500000),('x-ai/grok-build-0.1',256000),('x-ai/grok-code-fast-1',256000),('x-ai/grok-imagine-image-2.0',66000),('x-ai/grok-latest',500000),('x-ai/grok-voice-stt-1.0',15000),('x-ai/grok-voice-tts-1.0',15000),('x-preview-f-free',1000000),('xai.grok-4.20-non-reasoning',1000000),('xai.grok-4.20-reasoning',1000000),('xai.grok-4.3',1000000),('xai.grok-4.6',500000),('xai/grok-3',131072),('xai/grok-3-mini',131072),('xai/grok-4',256000),('xai/grok-4-1-fast-non-reasoning',2000000),('xai/grok-4-20-beta-0309-non-reasoning',2000000),('xai/grok-4-20-beta-0309-reasoning',2000000),('xai/grok-4-3',1000000),('xai/grok-4-5',500000),('xai/grok-4-6',500000),('xai/grok-4-7',500000),('xai/grok-4-fast-non-reasoning',2000000),('xai/grok-4-fast-reasoning',2000000),('xai/grok-4.20-0309-non-reasoning',2000000),('xai/grok-4.20-0309-reasoning',2000000),('xai/grok-4.20-non-reasoning',2000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('xai/grok-4.20-reasoning',2000000),('xai/grok-4.3',1000000),('xai/grok-4.5',500000),('xai/grok-4.6',500000),('xai/grok-4.7',500000),('xai/grok-build-0-1',256000),('xai/grok-build-0.1',256000),('xai/grok-code-fast-1',256000),('xai/grok-latest',500000),('xiaomi-mimo-v2-5',1000000),('xiaomi-mimo-v2-6-flash',1000000),('xiaomi-mimo-v2.5',1048576),('xiaomi-mimo-v2.5-free',1048576),('xiaomi-mimo-v2.5-pro',1048576),('xiaomi-mimo-v2.5-pro-free',1048576),('xiaomi-mimo/mimo-v2.6-flash',1048576),('xiaomi-mimo/mimo-v2.6-pro',1048576),('xiaomi-mimo/mimo-v2.6-pro-ultraspeed',1048576),('xiaomi/mimo-v2.5',1000000),('xiaomi/mimo-v2.5-pro',1050000),('xiaomi/mimo-v2.5-pro:thinking',1048576),('xiaomi/mimo-v2.5:thinking',1048576),('xiaomi/mimo-v2.6-flash',1050000),('xiaomi/mimo-v2.6-flash-abliterated',1048576),('xiaomi/mimo-v2.6-flash-uncensored',1048576),('xiaomi/mimo-v2.6-flash-uncensored:thinking',1048576),('xiaomi/mimo-v2.6-pro',1050000),('xiaomi/mimo-v2.6-pro-ultraspeed',1048576),('xiaomimimo/mimo-v2-flash',262144),('xiaomimimo/mimo-v2.5',1048576),('xiaomimimo/mimo-v2.5-pro',1048576),('xiaomimimo/mimo-v2.6-flash',1048576),('xiaomimimo/mimo-v2.6-pro',1048576),('xingchen-agi/xing4.0-29b-a4b',262144),('xingchen-agi/xing4.0-29b-a4b:free',262144),('xpersona-frieren-coder',1000000),('xpersona-gpt-5.5',1000000),('z-ai-glm-5-3',1000000),('z-ai-glm-5-3-flash',1048576),('z-ai-glm-5-turbo',200000),('z-ai-glm-5v-turbo',200000),('z-ai/GLM-4.6-turbo',204800),('z-ai/GLM-4.6-turbo:thinking',204800),('z-ai/autoglm-phone-9b',12800),('z-ai/glm-4.5',131072),('z-ai/glm-4.5-air',131072),('z-ai/glm-4.5v',65536),('z-ai/glm-4.5v:thinking',65536),('z-ai/glm-4.6',204800),('z-ai/glm-4.6-original',256000),('z-ai/glm-4.6:thinking',200000),('z-ai/glm-4.6v',131072),('z-ai/glm-4.6v-flash',200000),('z-ai/glm-4.6v-flash-free',200000),('z-ai/glm-4.7',204800),('z-ai/glm-4.7-flash',200000),('z-ai/glm-4.7-flash-free',200000),('z-ai/glm-4.7-flash:thinking',200000),('z-ai/glm-4.7-flashx',200000),('z-ai/glm-4.7-original',200000),('z-ai/glm-4.7-original:thinking',200000),('z-ai/glm-4.7:thinking',200000),('z-ai/glm-5',204800),('z-ai/glm-5-original',200000),('z-ai/glm-5-original:thinking',200000),('z-ai/glm-5-turbo',202752),('z-ai/glm-5.1',204800),('z-ai/glm-5.1:thinking',200000),('z-ai/glm-5.2',1048576),('z-ai/glm-5.2:thinking',1048576),('z-ai/glm-5.3',1048576),('z-ai/glm-5.3-flash',1048576),('z-ai/glm-5.3-flash-apex',1048576),('z-ai/glm-5.3-flash-apex-abliterated',1048576),('z-ai/glm-5.3-flash-cybersecurity',1048576),('z-ai/glm-5.3-flash-free',1000000),('z-ai/glm-5.3-flash-uncensored',1048576),('z-ai/glm-5.3-flashx',1048576),('z-ai/glm-5.3-flashx-legal',1048576),('z-ai/glm-5.3-free',1000000),('z-ai/glm-5.3-prime',1000000),('z-ai/glm-5.3-uncensored',1048576),('z-ai/glm-5.3:thinking',1048576),('z-ai/glm-5:thinking',200000),('z-ai/glm-5v-turbo',202752),('z-ai/glm-5v-turbo:thinking',202800),('z-ai/glm-image',10240),('z-ai/glm-latest',1048576),('zai-glm-5-1',198000),('zai-glm-5-2',1048576),('zai-glm-5-3',1048576),('zai-glm-5-3-flash',1048576),('zai-glm-5.1',200000),('zai-org-glm-4.6',198000),('zai-org-glm-4.7',198000),('zai-org-glm-5',198000),('zai-org-glm-5-1',200000),('zai-org-glm-5-2',1000000),('zai-org/AutoGLM-Phone-9B-Multilingual',65536),('zai-org/GLM-4.5',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('zai-org/GLM-4.5-Air',131000),('zai-org/GLM-4.5-FP8',131072),('zai-org/GLM-4.5V',65536),('zai-org/GLM-4.6',200000),('zai-org/GLM-4.6V-Flash',131072),('zai-org/GLM-4.7',204800),('zai-org/GLM-4.7-Flash',200000),('zai-org/GLM-5',205000),('zai-org/GLM-5-FP8',202752),('zai-org/GLM-5.1',205000),('zai-org/GLM-5.1-FP8',202752),('zai-org/GLM-5.1-TEE',202752),('zai-org/GLM-5.2',1048576),('zai-org/GLM-5.2-FP8',1000000),('zai-org/GLM-5.2-Fast',1000000),('zai-org/GLM-5.2-TEE',1048576),('zai-org/GLM-5.3',1048576),('zai-org/GLM-5.3-Fast',1048576),('zai-org/GLM-5.3-Flash',1048576),('zai-org/GLM-5.3-Flash:peft:262144',262144),('zai-org/GLM-5.3:peft:262144',262144),('zai-org/GLM-5V-Turbo',200000),('zai-org/autoglm-phone-9b-multilingual',65536),('zai-org/glm-4.5',131072),('zai-org/glm-4.5-air',131072),('zai-org/glm-4.5v',65536),('zai-org/glm-4.6',204800),('zai-org/glm-4.6v',131072),('zai-org/glm-4.7',204800),('zai-org/glm-4.7-flash',200000),('zai-org/glm-4.7-maas',200000),('zai-org/glm-5',202800),('zai-org/glm-5-maas',200000),('zai-org/glm-5.1',202000),('zai-org/glm-5.2',1048576),('zai-org/glm-5.2-maas',1000000),('zai-org/glm-5.3',1048576),('zai-org/glm-5.3-flash',1048550),('zai.glm-4.7',202752),('zai.glm-4.7-flash',202752),('zai.glm-5',202752),('zai/GLM-5.1',200000),('zai/GLM-5.2',1000000),('zai/glm-4.5-flash',131072),('zai/glm-4.6',200000),('zai/glm-4.7',200000),('zai/glm-4.7-flash',200000),('zai/glm-4.7-flashx',200000),('zai/glm-5',202800),('zai/glm-5-turbo',202800),('zai/glm-5.1',200000),('zai/glm-5.2',1000000),('zai/glm-5.2-fast',1000000),('zai/glm-5.3',1000000),('zai/glm-5.3-fast',1048576),('zai/glm-5.3-flash',1048576),('zai/glm-5.3-flashx',1000000),('zai/glm-5.3-flashx-legal',1000000),('zai/glm-5v-turbo',200000),('zdev',1000000),('zhipu/glm-5.2',1000000),('zhipu/glm-5.3',1024000),('~anthropic/claude-fable-latest',1000000),('~anthropic/claude-haiku-latest',1000000),('~anthropic/claude-opus-latest',1000000),('~anthropic/claude-sonnet-latest',1000000),('~deepseek/deepseek-flash-latest',1048576),('~deepseek/deepseek-pro-latest',1048576),('~deepseek/deepseek-v4-flash-latest',1048576),('~google/gemini-flash-latest',1048576),('~google/gemini-pro-latest',1048576),('~moonshotai/kimi-latest',1048576),('~openai/gpt-astra-latest',1050000),('~openai/gpt-luna-latest',1050000),('~openai/gpt-mini-latest',400000),('~openai/gpt-sol-latest',1050000),('~openai/gpt-terra-latest',1050000),('~unbiased/pareto-latest',1048576),('~x-ai/grok-latest',500000),('~z-ai/glm-flash-latest',1048576),('~z-ai/glm-latest',1048576)",
            "ALTER TABLE model_operation RENAME TO model_operation_68",
            "CREATE TABLE model_operation(\n operation_id INTEGER PRIMARY KEY NOT NULL CHECK(operation_id>0),\n turn_id INTEGER NOT NULL REFERENCES turn(turn_id),\n session_ref TEXT NOT NULL,\n settings_revision INTEGER NOT NULL CHECK(settings_revision>0),\n input_cutoff INTEGER NOT NULL CHECK(input_cutoff>0),\n admission_position INTEGER NOT NULL CHECK(admission_position>0),\n purpose INTEGER NOT NULL DEFAULT 0 CHECK(purpose IN (0,1)),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER NOT NULL CHECK(output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n output_item_count INTEGER CHECK(output_item_count IS NULL OR output_item_count>=0),\n attempt_ordinal INTEGER NOT NULL CHECK(attempt_ordinal BETWEEN 1 AND 4),\n auth_refresh_claimed INTEGER NOT NULL DEFAULT 0 CHECK(auth_refresh_claimed IN (0,1)),\n retry_due_at_ms INTEGER CHECK(retry_due_at_ms IS NULL OR retry_due_at_ms>=0),\n last_failure_code TEXT CHECK(last_failure_code IS NULL OR length(CAST(last_failure_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_code TEXT CHECK(resolution_code IS NULL OR length(CAST(resolution_code AS BLOB)) BETWEEN 1 AND 96),\n resolution_content_id INTEGER REFERENCES content(content_id),\n response_id TEXT CHECK(response_id IS NULL OR length(CAST(response_id AS BLOB))<=256),\n model_evidence BLOB CHECK(model_evidence IS NULL OR length(model_evidence) BETWEEN 7 AND 775),\n request_id TEXT CHECK(request_id IS NULL OR length(CAST(request_id AS BLOB))<=256),\n usage_uncached_tokens INTEGER CHECK(usage_uncached_tokens IS NULL OR usage_uncached_tokens>=0),\n usage_cache_read_tokens INTEGER CHECK(usage_cache_read_tokens IS NULL OR usage_cache_read_tokens>=0),\n usage_cache_write_tokens INTEGER CHECK(usage_cache_write_tokens IS NULL OR usage_cache_write_tokens>=0),\n usage_output_tokens INTEGER CHECK(usage_output_tokens IS NULL OR usage_output_tokens>=0),\n interrupted_by_command_key TEXT REFERENCES core_command(command_key),\n attempt_at INTEGER CHECK(attempt_at IS NULL OR attempt_at>0),\n retry_scheduled_at INTEGER CHECK(retry_scheduled_at IS NULL OR retry_scheduled_at>0),\n resolved_at INTEGER CHECK(resolved_at IS NULL OR resolved_at>0),\n history_floor INTEGER CHECK(history_floor IS NULL OR history_floor>0),\n history_level INTEGER CHECK(history_level IS NULL OR history_level BETWEEN 1 AND 3),\n history_dropped INTEGER CHECK(history_dropped IS NULL OR history_dropped>=0),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n effort_source_revision INTEGER NOT NULL DEFAULT 1 CHECK(effort_source_revision>0 AND effort_source_revision<=settings_revision),\n previous_reasoning_effort TEXT CHECK(previous_reasoning_effort IS NULL OR (previous_reasoning_effort='none' OR previous_reasoning_effort='low' OR previous_reasoning_effort='medium' OR previous_reasoning_effort='high' OR previous_reasoning_effort='xhigh' OR previous_reasoning_effort='max')),\n effort_update INTEGER NOT NULL DEFAULT 0 CHECK(effort_update IN (0,1) AND (effort_update=0 OR reasoning_effort IS NOT NULL)),\n previous_effort_override TEXT CHECK(previous_effort_override IS NULL OR (previous_effort_override='none' OR previous_effort_override='low' OR previous_effort_override='medium' OR previous_effort_override='high' OR previous_effort_override='xhigh' OR previous_effort_override='max')), latency_ms INTEGER CHECK(latency_ms IS NULL OR latency_ms>=0), first_event_ms INTEGER CHECK(first_event_ms IS NULL OR first_event_ms>=0),\n context_window INTEGER NOT NULL CHECK(context_window BETWEEN 0 AND 4294967295),\n UNIQUE(operation_id,session_ref),\n FOREIGN KEY(session_ref,settings_revision) REFERENCES session_revision(session_ref,revision),\n CHECK((usage_uncached_tokens IS NULL AND usage_cache_read_tokens IS NULL AND usage_cache_write_tokens IS NULL AND usage_output_tokens IS NULL) OR (usage_uncached_tokens IS NOT NULL AND usage_cache_read_tokens IS NOT NULL AND usage_cache_write_tokens IS NOT NULL AND usage_output_tokens IS NOT NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms IS NOT NULL) OR (resolution_code IS NOT NULL AND retry_due_at_ms IS NULL)),\n CHECK((resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_at IS NOT NULL AND retry_scheduled_at IS NULL AND resolved_at IS NULL) OR (resolution_code IS NULL AND retry_due_at_ms>0 AND attempt_at IS NULL AND retry_scheduled_at IS NOT NULL AND resolved_at IS NULL) OR (resolution_code IS NOT NULL AND attempt_at IS NULL AND retry_scheduled_at IS NULL AND resolved_at IS NOT NULL)),\n CHECK(((resolution_code IS 'interrupted') AND interrupted_by_command_key IS NOT NULL) OR (coalesce(resolution_code,'')!='interrupted' AND interrupted_by_command_key IS NULL)),\n CHECK((history_floor IS NULL AND history_level IS NULL AND history_dropped IS NULL) OR (history_floor IS NOT NULL AND purpose=1 AND ((history_level IS NULL AND history_dropped IS NULL) OR (history_level IS NOT NULL AND history_dropped IS NOT NULL))))\n) STRICT",
            "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) SELECT old.operation_id,old.turn_id,old.session_ref,old.settings_revision,old.input_cutoff,old.admission_position,old.purpose,old.compaction_trigger,old.output_reservation,old.reasoning_effort,old.output_item_count,old.attempt_ordinal,old.auth_refresh_claimed,old.retry_due_at_ms,old.last_failure_code,old.resolution_code,old.resolution_content_id,old.response_id,old.model_evidence,old.request_id,old.usage_uncached_tokens,old.usage_cache_read_tokens,old.usage_cache_write_tokens,old.usage_output_tokens,old.interrupted_by_command_key,old.attempt_at,old.retry_scheduled_at,old.resolved_at,old.history_floor,old.history_level,old.history_dropped,old.tool_set_id,old.effort_source_revision,old.previous_reasoning_effort,old.effort_update,old.previous_effort_override,old.latency_ms,old.first_event_ms,coalesce(pinned.context_window,128000) FROM model_operation_68 old JOIN session_revision r ON r.session_ref=old.session_ref AND r.revision=old.settings_revision LEFT JOIN operation_window_backfill pinned ON pinned.model_id=r.model",
            "DROP TABLE model_operation_68",
            "CREATE INDEX model_operation_retry_due ON model_operation(retry_due_at_ms,operation_id) WHERE resolution_code IS NULL AND attempt_ordinal<4",
            "CREATE INDEX model_operation_retry_exhausted ON model_operation(operation_id) WHERE resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=4",
            "CREATE INDEX model_operation_session_history ON model_operation(session_ref,operation_id)",
            "CREATE INDEX model_operation_turn_history ON model_operation(turn_id,operation_id)",
            "CREATE INDEX model_operation_admission ON model_operation(session_ref,admission_position)",
            "CREATE INDEX model_operation_context_history ON model_operation(session_ref,admission_position) WHERE (resolution_code='answer' OR resolution_code='compacted' OR resolution_code='tool_proposals')",
            "CREATE INDEX model_operation_compaction_bases ON model_operation(session_ref,admission_position) WHERE purpose=1 AND resolution_code='compacted'",
            "CREATE UNIQUE INDEX model_operation_effort_source ON model_operation(operation_id,session_ref,effort_source_revision)",
            "DROP TABLE operation_window_backfill",
        },
        .mysql = &.{
            "CREATE TEMPORARY TABLE operation_window_backfill(model_id VARCHAR(256) NOT NULL PRIMARY KEY,context_window BIGINT NOT NULL) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('@cf/deepseek-ai/deepseek-r1-distill-qwen-32b',80000),('@cf/deepseek-ai/deepseek-v4-flash-0731',1048576),('@cf/deepseek-ai/deepseek-v4-pro-0813',1048576),('@cf/deepseek-ai/deepseek-v4.1-flash-1017',1048576),('@cf/google/gemma-4-26b-a4b-it',256000),('@cf/ibm-granite/granite-4.0-h-micro',131000),('@cf/meta/llama-3.1-8b-instruct-fp8',32000),('@cf/meta/llama-3.2-1b-instruct',60000),('@cf/meta/llama-3.2-3b-instruct',80000),('@cf/meta/llama-3.3-70b-instruct-fp8-fast',24000),('@cf/meta/llama-4-scout-17b-16e-instruct',131000),('@cf/meta/llama-guard-3-8b',131072),('@cf/moonshotai/kimi-k2.6',262144),('@cf/moonshotai/kimi-k2.7-code',262144),('@cf/nvidia/nemotron-3-120b-a12b',256000),('@cf/qwen/qwen2.5-coder-32b-instruct',32768),('@cf/qwen/qwen3-30b-a3b-fp8',32768),('@cf/qwen/qwen3.8-27b',262144),('@cf/qwen/qwq-32b',24000),('@cf/zai-org/glm-4.7-flash',131072),('@cf/zai-org/glm-5.2',262144),('@cf/zai-org/glm-5.3',1048576),('@cf/zai-org/glm-5.3-flash',1048576),('Agents-A1',262000),('Beam-1.0-501B-A23B',1048576),('ByteDance-Seed/Seed-OSS-36B-Instruct',262000),('ByteDance/Seed-2.0-code',256000),('ByteDance/Seed-2.0-mini',256000),('ByteDance/Seed-2.0-pro',256000),('DeepSeek-V3.1',131072),('DeepSeek-V3.2',32768),('DeepSeek-V4-Flash',1048576),('DeepSeek-V4-Flash-0731',1000000),('DeepSeek-V4-Flash-Vision-Exp',1000000),('DeepSeek-V4-Pro',1000000),('DeepSeek-V4-Pro-0813',1000000),('DeepSeek-V4.1-Flash',1048576),('Doctor-Shotgun/MS3.2-24B-Magnum-Diamond',32768),('EVA-UNIT-01/EVA-LLaMA-3.33-70B-v0.0',32768),('EVA-UNIT-01/EVA-LLaMA-3.33-70B-v0.1',32768),('EVA-UNIT-01/EVA-Qwen2.5-32B-v0.2',16384),('EVA-UNIT-01/EVA-Qwen2.5-72B-v0.2',16384),('Envoid/Llama-3.05-NT-Storybreaker-Ministral-70B',16384),('Envoid/Llama-3.05-Nemotron-Tenyxchat-Storybreaker-70B',16384),('GLM-4.6-Derestricted-v5',131072),('GLM-4.7',204800),('GLM-5',204800),('GLM-5.1',202752),('GLM-5.2',1048576),('GLM-5.3',1000000),('GLM-5.3-Flash',262144),('GalrionSoftworks/MN-LooseCannon-12B-v1',16384),('Gemma-4-26B-A4B-MeroMero',262144),('Gemma-4-26B-A4B-MeroMero:thinking',262144),('Gemma-4-31B-Agares-v1',262144),('Gemma-4-31B-Animus-V14.1',262144),('Gemma-4-31B-AssGuard',262144),('Gemma-4-31B-Claude-4.6-Opus-Reasoning-Distilled',262144),('Gemma-4-31B-Cognitive-Unshackled',262144),('Gemma-4-31B-Dark-Gemistry',262144),('Gemma-4-31B-DarkIdol',262144),('Gemma-4-31B-Fabled',262144),('Gemma-4-31B-GarnetV2',262144),('Gemma-4-31B-Gembrain-X-Core',262144),('Gemma-4-31B-Gembrain-uncensored-heretic',262144),('Gemma-4-31B-IT',262144),('Gemma-4-31B-Isometry-RP',262144),('Gemma-4-31B-K1-v5',262144),('Gemma-4-31B-MeroMero',262144),('Gemma-4-31B-MeroMero-v2',262144),('Gemma-4-31B-MeroMero-v2:thinking',262144),('Gemma-4-31B-Novelist',262144),('Gemma-4-31B-Queen',262144),('Gemma-4-31B-SDFT-Heretic-RP',262144),('Gemma-4-31B-StyleTune',262144),('Gryphe/MythoMax-L2-13b',4096),('Hy3',202752),('Inferact/Qwen3.8-2.4T-A95B-NVFP4',262144),('Intel/Qwen3-Coder-480B-A35B-Instruct-int4-mixed-ar',106000),('KBLab/kb-whisper-large',448),('Kimi-K2.5',262144),('Kimi-K2.6',262144),('Kimi-K2.7-Code',262144),('Kimi-K3',1048576),('Kloker',200000),('Kloker-Integration-Architect',200000),('Kloker-Integration-Developer',200000),('LatitudeGames/Wayfarer-Large-70B-Llama-3.3',32768),('LiquidAI/LFM2-24B-A2B',32768),('LongCat-2.0',1048576),('LongCat-2.5-Preview',1048576),('MarinaraSpaghetti/NemoMix-Unleashed-12B',32768),('Meta-Llama-3.3-70B-Instruct',131072),('Meta-Llama-3_1-8B-Instruct-GGUF',131072),('MiMo-V2.6-Flash',1048576),('MiniCPM-V-4.7-1B',262144),('MiniCPM-V-4.7-35B-A3B',262144),('MiniCPM5-2B',131072),('MiniMax-M1',1000000),('MiniMax-M2',204800)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('MiniMax-M2.1',204800),('MiniMax-M2.5',204800),('MiniMax-M2.5-highspeed',204800),('MiniMax-M2.7',204800),('MiniMax-M2.7-highspeed',204800),('MiniMax-M3',1048576),('MiniMax-M3.1-Flash',1000000),('MiniMax-M3.1-Flash-Preview',1000000),('MiniMax/MiniMax-M2.7',204800),('MiniMaxAI/MiniMax-M1-80k',1000000),('MiniMaxAI/MiniMax-M2',204800),('MiniMaxAI/MiniMax-M2.1',204800),('MiniMaxAI/MiniMax-M2.5',197000),('MiniMaxAI/MiniMax-M2.7',196608),('MiniMaxAI/MiniMax-M3',1048576),('MiniMaxAI/MiniMax-M3.1-Flash',1048576),('NeverSleep/Lumimaid-v0.2-70B',16384),('NousResearch/Hermes-4-405B',131072),('Ornith-1.0-35B-FP8',262000),('PaddlePaddle/PaddleOCR-VL-1.5',16384),('Pro/deepseek-ai/DeepSeek-R1',164000),('Pro/deepseek-ai/DeepSeek-V3',164000),('Pro/deepseek-ai/DeepSeek-V3.1-Terminus',164000),('Pro/deepseek-ai/DeepSeek-V3.2',164000),('Pro/moonshotai/Kimi-K2.5',262000),('Pro/moonshotai/Kimi-K2.6',262000),('Pro/zai-org/GLM-5',205000),('Pro/zai-org/GLM-5.1',205000),('Qwen/QwQ-32B',32768),('Qwen/Qwen2.5-72B-Instruct',33000),('Qwen/Qwen2.5-7B-Instruct',33000),('Qwen/Qwen2.5-7B-Instruct-Turbo',32768),('Qwen/Qwen2.5-Coder-32B-Instruct',131072),('Qwen/Qwen2.5-VL-32B-Instruct',32000),('Qwen/Qwen3-14B',131000),('Qwen/Qwen3-235B-A22B',40960),('Qwen/Qwen3-235B-A22B-Instruct-2507',262144),('Qwen/Qwen3-235B-A22B-Instruct-2507-tput',262144),('Qwen/Qwen3-235B-A22B-Thinking-2507',262144),('Qwen/Qwen3-30B-A3B',40960),('Qwen/Qwen3-30B-A3B-Instruct-2507',262144),('Qwen/Qwen3-30B-A3B-Thinking-2507',262144),('Qwen/Qwen3-32B',131000),('Qwen/Qwen3-8B',131000),('Qwen/Qwen3-Coder-30B-A3B-Instruct',262144),('Qwen/Qwen3-Coder-480B-A35B-Instruct',262000),('Qwen/Qwen3-Coder-480B-A35B-Instruct-FP8',262144),('Qwen/Qwen3-Coder-480B-A35B-Instruct-Turbo',262144),('Qwen/Qwen3-Coder-Next',262144),('Qwen/Qwen3-Coder-Next-FP8',262144),('Qwen/Qwen3-Embedding-0.6B',32768),('Qwen/Qwen3-Embedding-4B',32768),('Qwen/Qwen3-Embedding-8B',32768),('Qwen/Qwen3-Max',256000),('Qwen/Qwen3-Next-80B-A3B-Instruct',262144),('Qwen/Qwen3-Reranker-0.6B',40960),('Qwen/Qwen3-Reranker-4B',32000),('Qwen/Qwen3-VL-235B-A22B-Instruct',131072),('Qwen/Qwen3-VL-235B-A22B-Instruct-FP8',218000),('Qwen/Qwen3-VL-235B-A22B-Thinking',131072),('Qwen/Qwen3-VL-30B-A3B-Instruct',16384),('Qwen/Qwen3-VL-30B-A3B-Thinking',262000),('Qwen/Qwen3-VL-32B-Instruct',262000),('Qwen/Qwen3-VL-32B-Thinking',262000),('Qwen/Qwen3-VL-8B-Instruct',262000),('Qwen/Qwen3-VL-Embedding-8B',32000),('Qwen/Qwen3.5-122B-A10B',262144),('Qwen/Qwen3.5-122B-A10B-FP8',200000),('Qwen/Qwen3.5-27B',262144),('Qwen/Qwen3.5-35B-A3B',262144),('Qwen/Qwen3.5-35B-A3B-Base',65536),('Qwen/Qwen3.5-397B-A17B',262144),('Qwen/Qwen3.5-397B-A17B-FP8',200000),('Qwen/Qwen3.5-397B-A17B-TEE',262144),('Qwen/Qwen3.5-397B-A17B:peft:262144',262144),('Qwen/Qwen3.5-4B',65536),('Qwen/Qwen3.5-4B:peft:262144',262144),('Qwen/Qwen3.5-9B',262144),('Qwen/Qwen3.5-9B-Base',65536),('Qwen/Qwen3.5-Plus',1000000),('Qwen/Qwen3.6-27B',262144),('Qwen/Qwen3.6-27B-TEE',262144),('Qwen/Qwen3.6-35B-A3B',262144),('Qwen/Qwen3.6-35B-A3B-FP8',262144),('Qwen/Qwen3.6-35B-A3B:peft:262144',262144),('Qwen/Qwen3.6-Plus',1000000),('Qwen/Qwen3.7-Max',1000000),('Qwen/Qwen3.8-2.4T-A95B',1049000),('Qwen/Qwen3.8-27B',262144),('Qwen/Qwen3.8-27B-FP8',262144),('Qwen/Qwen3.8-27B-TEE',262144),('Qwen/Qwen3.8-27B-abliterated',262144),('Qwen/Qwen3.8-27B:peft:262144',262144),('Qwen/Qwen3.8-Flash',1048575),('Qwen/Qwen3.8-Max',262144),('Qwen/Qwen3.8-Max-0902',1000000),('Qwen/Qwen3.8-Omni-Flash',1000000),('Qwen3-Coder-Next-FP8',256144),('Qwen3-Coder-Next-FP8-no-thinking',260000),('Qwen3-Embedding-8B',32768)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('Qwen3-Next-80B-A3B-Instruct',129024),('Qwen3-Next-80B-A3B-Thinking',262144),('Qwen3-VL-235B-A22B-Instruct',129024),('Qwen3-VL-235B-A22B-Thinking',131072),('Qwen3.5-122B-A10B',262144),('Qwen3.5-27B',262144),('Qwen3.5-27B-Blossom-V6.4-Derestricted',262144),('Qwen3.5-27B-BlueStar-v3-Derestricted',262144),('Qwen3.5-27B-Claude-4.6-Opus-Reasoning-Distilled-Derestricted',262144),('Qwen3.5-27B-Claude-4.6-Opus-Reasoning-Distilled-Derestricted-Lite',262144),('Qwen3.5-27B-Queen-Derestricted',262144),('Qwen3.5-35B-A3B',262144),('Qwen3.5-397B-A17B',262144),('Qwen3.6-27B-FP8',262144),('Qwen3.6-35B-A3B-FP8',262000),('Qwen3.6-35B-A3B-fp8-no-thinking',262000),('Qwen3.6-Flash',1000000),('Qwen3.8-27B',131072),('Qwen3.8-Flash',1000000),('Qwen3.8-Flash-Next',262144),('Qwen3.8-Max',1000000),('Qwen3_5-9B-MLX-4bit',32768),('Qwen3_5-9B-Q4_K_M',32768),('ReadyArt/MS3.2-The-Omega-Directive-24B-Unslop-v2.0',32768),('Sao10K/L3-8B-Stheno-v3.2',16384),('Sao10K/L3.1-70B-Euryale-v2.2',20480),('Sao10K/L3.1-70B-Hanami-x1',32768),('Sao10K/L3.3-70B-Euryale-v2.3',20480),('Steelskull/L3.3-Cu-Mai-R1-70b',32768),('Steelskull/L3.3-Electra-R1-70b',32768),('Steelskull/L3.3-MS-Nevoria-70b',32768),('Steelskull/L3.3-Nevoria-R1-70b',32768),('TEE/deepseek-v3.2',164000),('TEE/deepseek-v4.1-flash',1048576),('TEE/gemma-4-26b-a4b-uncensored',65536),('TEE/gemma-4-31b-it',262144),('TEE/gemma4-31b',262144),('TEE/gemma4-31b:thinking',262144),('TEE/glm-5.1',202752),('TEE/glm-5.1-thinking',202752),('TEE/glm-5.2',1048576),('TEE/glm-5.2:thinking',1048576),('TEE/glm-5.3',1048576),('TEE/glm-5.3-flash',1048576),('TEE/gpt-oss-120b',131072),('TEE/kimi-k2.6',262144),('TEE/kimi-k3',1048576),('TEE/qwen2.5-vl-72b-instruct',65536),('TEE/qwen3.5-27b',262144),('TEE/qwen3.5-397b-a17b',262144),('TEE/qwen3.6-27b',262144),('TEE/qwen3.6-35b-a3b',262144),('TEE/qwen3.8-27b',262144),('TheDrummer/Anubis-70B-v1',65536),('TheDrummer/Anubis-70B-v1.1',32000),('TheDrummer/Artemis-v1.1',262144),('TheDrummer/Cydonia-24B-v2',32768),('TheDrummer/Cydonia-24B-v4',32768),('TheDrummer/Cydonia-24B-v4.1',131072),('TheDrummer/Cydonia-24B-v4.3',131072),('TheDrummer/Magidonia-24B-v4.3',32768),('TheDrummer/Rocinante-12B-v1.1',16384),('TheDrummer/UnslopNemo-12B-v4.1',8192),('TheDrummer/skyfall-36b-v2',32768),('VongolaChouko/Starcannon-Unleashed-12B-v1.0',16384),('XiaomiMiMo/MiMo-V2-Flash',262144),('XiaomiMiMo/MiMo-V2.5',262144),('XiaomiMiMo/MiMo-V2.5-Pro',1048576),('XiaomiMiMo/MiMo-V2.6-Flash',1048576),('XiaomiMiMo/MiMo-V2.6-Pro',1048576),('ZhipuAI/GLM-4.5',131072),('ZhipuAI/GLM-4.6',202752),('abacusai/Dracarys-72B-Instruct',32768),('abliterated-model',150000),('abliterated-model-large',1000000),('abliterated-model-large-v2',1000000),('abliteration-abliterated-model-large-flash',1000000),('abliteration-abliterated-model-large-v2',1000000),('abliteration-ai/abliterated-model',262144),('abliteration-ai/abliterated-model-large',1000000),('abliteration-ai/abliterated-model-large-flash',1048576),('abliteration-ai/abliterated-model-large-v2',1048576),('accounts/fireworks/models/deepseek-v4p1-flash',1000000),('accounts/fireworks/models/deepseek-v4p1-flash-1017',1000000),('accounts/fireworks/models/ember-1',1048576),('accounts/fireworks/models/glm-5p3',1048573),('accounts/fireworks/models/glm-5p3-flash',1048573),('accounts/fireworks/models/gpt-oss-120b',131072),('accounts/fireworks/models/inkling',1048576),('accounts/fireworks/models/kimi-k3',1048576),('accounts/fireworks/models/minimax-m3',512000),('accounts/fireworks/models/minimax-m3p1-flash',1000000),('accounts/fireworks/models/muse-spark-open',1048576),('accounts/fireworks/models/nemotron-3-ultra-nvfp4',262144),('accounts/fireworks/models/nemotron-lightning-3p5-30b-a3b',262144),('accounts/fireworks/models/qwen3p8-2p4t-a95b',262144),('accounts/fireworks/models/qwen3p8-max',262144),('accounts/fireworks/routers/deepseek-flash-latest',1000000),('accounts/fireworks/routers/deepseek-v4p1-flash-1017-spot',1000000),('accounts/fireworks/routers/deepseek-v4p1-flash-spot',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('accounts/fireworks/routers/glm-5p3-fast',1048572),('accounts/fireworks/routers/glm-5p3-spot',1048573),('accounts/fireworks/routers/glm-fast-latest',1048572),('accounts/fireworks/routers/glm-flash-latest',1048573),('accounts/fireworks/routers/glm-latest',1048573),('accounts/fireworks/routers/kimi-fast-latest',1048576),('accounts/fireworks/routers/kimi-k3-fast',1048576),('accounts/fireworks/routers/kimi-k3-spot',1048576),('accounts/fireworks/routers/kimi-latest',1048576),('accounts/fireworks/routers/minimax-latest',512000),('accounts/fireworks/routers/qwen-max-latest',262144),('agent-max',1000000),('agent-prime',196608),('agnes-2.0-flash',512000),('agnes-2.5-flash',512000),('agnes-2.5-pro-alpha',1000000),('agnes-3.0-flash',512000),('aion-labs-aion-3-5',262144),('aion-labs-aion-3-5-mini',262144),('aion-labs/aion-2.0',131072),('aion-labs/aion-3.0',131072),('aion-labs/aion-3.0-mini',131072),('aion-labs/aion-3.5',262144),('aion-labs/aion-3.5-mini',262144),('aion-labs/aion-rp-llama-3.1-8b',32768),('aisingapore/gemma-sea-lion-v4-27b-it',131072),('aisingapore/qwen-sea-lion-v4-32b-it',131072),('aleph-alpha/kolibri-1',1048576),('alibaba/deepseek-v4-flash',1000000),('alibaba/deepseek-v4-pro',1000000),('alibaba/deepseek-v4.1-flash',1000000),('alibaba/deepseek-v4.1-flash-1017',1000000),('alibaba/glm-5',202752),('alibaba/glm-5.2',1000000),('alibaba/glm-5.3',1048576),('alibaba/kimi-k2.5',262144),('alibaba/kimi-k3',1048576),('alibaba/qwen-3-14b',40960),('alibaba/qwen-3-235b',262144),('alibaba/qwen-3-30b',40960),('alibaba/qwen-flash',1000000),('alibaba/qwen-max',32768),('alibaba/qwen-plus',131072),('alibaba/qwen-plus-latest',1000000),('alibaba/qwen3-coder',262144),('alibaba/qwen3-coder-30b-a3b',262144),('alibaba/qwen3-coder-480b-a35b-instruct',262000),('alibaba/qwen3-coder-flash',997952),('alibaba/qwen3-coder-next',256000),('alibaba/qwen3-embedding-0.6b',32768),('alibaba/qwen3-embedding-4b',32768),('alibaba/qwen3-embedding-8b',32768),('alibaba/qwen3-max',262144),('alibaba/qwen3-max-thinking',256000),('alibaba/qwen3-next-80b-a3b-instruct',262114),('alibaba/qwen3-next-80b-a3b-thinking',262144),('alibaba/qwen3-vl-instruct',262144),('alibaba/qwen3-vl-plus',262144),('alibaba/qwen3.5-122b-a10b',262144),('alibaba/qwen3.5-27b',262144),('alibaba/qwen3.5-35b-a3b',262144),('alibaba/qwen3.5-397b-a17b',262144),('alibaba/qwen3.5-flash',1000000),('alibaba/qwen3.5-plus',1000000),('alibaba/qwen3.6-27b',256000),('alibaba/qwen3.6-35b-a3b',262144),('alibaba/qwen3.6-flash',983616),('alibaba/qwen3.6-plus',983616),('alibaba/qwen3.7-flash',983616),('alibaba/qwen3.7-max',1000000),('alibaba/qwen3.7-plus',1000000),('alibaba/qwen3.8-2.4t-a95b',262144),('alibaba/qwen3.8-27b',1000000),('alibaba/qwen3.8-flash',983616),('alibaba/qwen3.8-max',1000000),('alibaba/qwen3.8-max-0902',991000),('alibaba/qwen3.8-max-prime',1000000),('alibaba/qwen3.8-omni-flash',983616),('alibaba/qwen35-397b-a17b',262144),('alibaba/wan-v2.5-t2v-preview',0),('alibaba/wan-v2.6-i2v',0),('alibaba/wan-v2.6-i2v-flash',0),('alibaba/wan-v2.6-r2v',0),('alibaba/wan-v2.6-r2v-flash',0),('alibaba/wan-v2.6-t2v',0),('alibaba/wan-v2.7-r2v',0),('alibaba/wan-v2.7-t2v',0),('alibaba/wan-v3.0-video',0),('alibaba/wan-v3.0-video-prime',0),('alicloud-deepseek-v4-flash',1000000),('alicloud-deepseek-v4-pro',1000000),('alicloud-glm-5.1',200000),('all-mini-lm-l6-v2',256),('allam-2-7b',4096),('amazon--nova-lite',1000000),('amazon--nova-pro',300000),('amazon--titan-embed-text',8192),('amazon.nova-2-lite-v1:0',1000000),('amazon.nova-lite-v1:0',300000),('amazon.nova-pro-v1:0',300000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('amazon/amazon.nova-lite-v1:0',300000),('amazon/amazon.nova-lite-v1:0@us',300000),('amazon/amazon.nova-pro-v1:0',300000),('amazon/amazon.nova-pro-v1:0@us',300000),('amazon/mistral.voxtral-mini-3b-2507',32768),('amazon/mistral.voxtral-mini-3b-2507@us',32768),('amazon/mistral.voxtral-small-24b-2507',32768),('amazon/mistral.voxtral-small-24b-2507@us',32768),('amazon/moonshot.kimi-k2-thinking',256000),('amazon/moonshotai.kimi-k2.5',262144),('amazon/nova-2-lite',1000000),('amazon/nova-2-lite-v1',1000000),('amazon/nova-lite',300000),('amazon/nova-lite-v1',300000),('amazon/nova-premier-v1',1000000),('amazon/nova-pro',300000),('amazon/nova-pro-v1',300000),('amazon/qwen.qwen3-coder-next',262144),('amazon/titan-embed-text-v2',8192),('amazon/zai.glm-4.7-flash',203000),('amazon/zai.glm-4.7-flash@us',203000),('ambient/large',202752),('ambient/small',101072),('anthracite-org/magnum-v2-72b',16384),('anthracite-org/magnum-v4-72b',32768),('anthropic--claude-3-haiku',200000),('anthropic--claude-4-opus',200000),('anthropic--claude-4-sonnet',200000),('anthropic--claude-4.5-haiku',200000),('anthropic--claude-4.5-opus',200000),('anthropic--claude-4.5-sonnet',200000),('anthropic--claude-4.6-opus',1000000),('anthropic--claude-4.6-sonnet',1000000),('anthropic--claude-4.7-opus',1000000),('anthropic--claude-4.8-opus',1000000),('anthropic-claude-4.5-sonnet',200000),('anthropic-claude-4.6-sonnet',200000),('anthropic-claude-5-sonnet',1000000),('anthropic-claude-5.5-haiku',1000000),('anthropic-claude-fable-5',1000000),('anthropic-claude-fable-5.1',1000000),('anthropic-claude-haiku-4.5',200000),('anthropic-claude-opus-4.5',200000),('anthropic-claude-opus-4.6',200000),('anthropic-claude-opus-4.7',200000),('anthropic-claude-opus-4.8',1000000),('anthropic-claude-opus-5',1000000),('anthropic-claude-opus-5.5',1000000),('anthropic-claude-sonnet-5.5',1000000),('anthropic.claude-fable-5',1000000),('anthropic.claude-fable-5-1',1000000),('anthropic.claude-haiku-4-5-20251001-v1:0',200000),('anthropic.claude-haiku-5-5',1000000),('anthropic.claude-opus-4-1-20250805-v1:0',200000),('anthropic.claude-opus-4-5-20251101-v1:0',200000),('anthropic.claude-opus-4-6-v1',1000000),('anthropic.claude-opus-4-7',1000000),('anthropic.claude-opus-4-8',1000000),('anthropic.claude-opus-5',1000000),('anthropic.claude-opus-5-5',1000000),('anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('anthropic.claude-sonnet-4-6',1000000),('anthropic.claude-sonnet-5',1000000),('anthropic.claude-sonnet-5-5',1000000),('anthropic/claude-fable-5',1000000),('anthropic/claude-fable-5-1',1000000),('anthropic/claude-fable-5.1',1000000),('anthropic/claude-fable-latest',1000000),('anthropic/claude-haiku-3',189096),('anthropic/claude-haiku-3.5',189096),('anthropic/claude-haiku-4-5',200000),('anthropic/claude-haiku-4-5-20251001',200000),('anthropic/claude-haiku-4.5',200000),('anthropic/claude-haiku-4.5:thinking',200000),('anthropic/claude-haiku-5-5',1000000),('anthropic/claude-haiku-5.5',1000000),('anthropic/claude-haiku-latest',1000000),('anthropic/claude-opus-4',192512),('anthropic/claude-opus-4-1-20250805',200000),('anthropic/claude-opus-4-5',200000),('anthropic/claude-opus-4-5-20251101',200000),('anthropic/claude-opus-4-6',200000),('anthropic/claude-opus-4-7',1000000),('anthropic/claude-opus-4-8',1000000),('anthropic/claude-opus-4.1',200000),('anthropic/claude-opus-4.1:thinking',200000),('anthropic/claude-opus-4.1:thinking:1024',200000),('anthropic/claude-opus-4.1:thinking:32768',200000),('anthropic/claude-opus-4.1:thinking:8192',200000),('anthropic/claude-opus-4.5',200000),('anthropic/claude-opus-4.5:thinking',200000),('anthropic/claude-opus-4.6',1000000),('anthropic/claude-opus-4.6:thinking',1000000),('anthropic/claude-opus-4.6:thinking:low',1000000),('anthropic/claude-opus-4.6:thinking:max',1000000),('anthropic/claude-opus-4.6:thinking:medium',1000000),('anthropic/claude-opus-4.7',1000000),('anthropic/claude-opus-4.7:thinking',1000000),('anthropic/claude-opus-4.8',1000000),('anthropic/claude-opus-4.8-fast',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('anthropic/claude-opus-4.8:thinking',1000000),('anthropic/claude-opus-5',1000000),('anthropic/claude-opus-5-5',1000000),('anthropic/claude-opus-5-fast',1000000),('anthropic/claude-opus-5.5',1000000),('anthropic/claude-opus-5.5-fast',1000000),('anthropic/claude-opus-latest',1000000),('anthropic/claude-sonnet-3.5',189096),('anthropic/claude-sonnet-3.5-june',189096),('anthropic/claude-sonnet-3.7',196608),('anthropic/claude-sonnet-4',983040),('anthropic/claude-sonnet-4-5',200000),('anthropic/claude-sonnet-4-5-20250929',200000),('anthropic/claude-sonnet-4-6',200000),('anthropic/claude-sonnet-4.5',1000000),('anthropic/claude-sonnet-4.5:thinking',200000),('anthropic/claude-sonnet-4.6',1000000),('anthropic/claude-sonnet-4.6:thinking',1000000),('anthropic/claude-sonnet-5',1000000),('anthropic/claude-sonnet-5-5',1000000),('anthropic/claude-sonnet-5.5',1000000),('anthropic/claude-sonnet-5.5:thinking',1000000),('anthropic/claude-sonnet-5:thinking',1000000),('anthropic/claude-sonnet-latest',1000000),('apac.amazon.nova-lite-v1:0',300000),('apac.amazon.nova-pro-v1:0',300000),('apac.anthropic.claude-sonnet-4-20250514-v1:0',200000),('apertus-70b',30000),('apodex/apodex-1.1-mini',262144),('arcee-ai/trinity-large-thinking',262144),('arcee_ai/AFM/models/trinity-mini',131072),('arkanecloud/Qwen/Qwen3-235B-A22B-Instruct-2507',262000),('arkanecloud/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('arkanecloud/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('arkanecloud/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('arkanecloud/meta-llama/Llama-3.1-70B-Instruct',131072),('arkanecloud/meta-llama/Llama-3.1-8B-Instruct',131072),('arkanecloud/ministral-14b',32768),('arkanecloud/nvidia/nemotron-3-super-120b-a12b',256000),('arkanecloud/nvidia/nemotron-3-ultra-550b-a55b',512288),('arkanecloud/openai/gpt-oss-120b',131072),('arkanecloud/openai/gpt-oss-20b',131072),('au.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('au.anthropic.claude-haiku-5-5',1000000),('au.anthropic.claude-opus-4-6-v1',1000000),('au.anthropic.claude-opus-4-7',1000000),('au.anthropic.claude-opus-4-8',1000000),('au.anthropic.claude-opus-5',1000000),('au.anthropic.claude-opus-5-5',1000000),('au.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('au.anthropic.claude-sonnet-4-6',1000000),('au.anthropic.claude-sonnet-5',1000000),('au.anthropic.claude-sonnet-5-5',1000000),('auto',1000000),('auto-model',1000000),('auto-model-basic',1000000),('auto-model-premium',1000000),('auto-model-standard',1000000),('auto/mistralai/ministral-14b-2512',262144),('auto/mistralai/ministral-3b-2512',262144),('auto/mistralai/ministral-8b-2512',262144),('auto/mistralai/mistral-large-2512',262144),('auto/mistralai/mistral-large-4',524288),('auto/mistralai/mistral-medium-3.5',262144),('auto/mistralai/mistral-small-2603',256000),('auto/openai/gpt-4.1',1047576),('auto/openai/gpt-4.1-mini',1047576),('auto/openai/gpt-5',400000),('auto/openai/gpt-5-mini',400000),('auto/openai/gpt-5-nano',400000),('auto/openai/gpt-5.2',400000),('auto/openai/gpt-5.4',1050000),('auto/openai/gpt-5.4-mini',400000),('auto/openai/gpt-5.5',1050000),('auto/openai/gpt-5.6-luna',1050000),('auto/openai/gpt-5.6-sol',1050000),('auto/openai/gpt-5.6-terra',1050000),('auto/openai/gpt-6-astra',1050000),('auto/openai/gpt-6-luna',1050000),('auto/openai/gpt-6-sol',1050000),('auto/openai/gpt-6.1-sol',1050000),('auto/openai/gpt-6.1-terra',1050000),('auto/openai/gpt-oss-120b',131072),('auto/openai/gpt-oss-20b',131072),('auto/openai/gpt-oss-safeguard-120b',131072),('auto/openai/gpt-oss-safeguard-20b',131072),('auto/openai/o3',200000),('aws-bedrock/claude-fable-5',1000000),('aws-bedrock/claude-fable-5-1',1000000),('aws-bedrock/claude-haiku-4-5',200000),('aws-bedrock/claude-haiku-4-5-20251001',200000),('aws-bedrock/claude-haiku-5-5',1000000),('aws-bedrock/claude-opus-4-5-20251101',200000),('aws-bedrock/claude-opus-4-6',1000000),('aws-bedrock/claude-opus-4-7',1000000),('aws-bedrock/claude-opus-4-8',1000000),('aws-bedrock/claude-opus-5',1000000),('aws-bedrock/claude-opus-5-5',1000000),('aws-bedrock/claude-sonnet-4-5',200000),('aws-bedrock/claude-sonnet-4-5-20250929',200000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('aws-bedrock/claude-sonnet-4-6',1000000),('aws-bedrock/claude-sonnet-5',1000000),('aws-bedrock/claude-sonnet-5-5',1000000),('aws-bedrock/grok-4-3',1000000),('aws-bedrock/grok-4-6',500000),('aws-bedrock/grok-4-7',524288),('aws-bedrock/kimi-k3',1048576),('aws-bedrock/llama-4-maverick-17b-instruct',8192),('aws-bedrock/llama-4-scout-17b-instruct',8192),('aws-mantle/gpt-5.6-luna',921600),('aws-mantle/gpt-5.6-sol',921600),('aws-mantle/gpt-5.6-terra',921600),('aws-mantle/gpt-6-astra',1050000),('azure-ai-foundry/grok-4-3',20000),('azure-anthropic/claude-fable-5',1000000),('azure-anthropic/claude-fable-5-1',1000000),('azure-anthropic/claude-opus-4-6',1000000),('azure-anthropic/claude-opus-4-7',1000000),('azure-anthropic/claude-opus-4-8',1000000),('azure-anthropic/claude-opus-5',1000000),('azure-anthropic/claude-opus-5-5',1000000),('azure-anthropic/claude-sonnet-5',1000000),('azure-anthropic/claude-sonnet-5-5',1000000),('azure/gpt-4.1',1000000),('azure/gpt-4.1-mini',1000000),('azure/gpt-4.1-nano',1047576),('azure/gpt-4.1-nano@eu',1047576),('azure/gpt-5',400000),('azure/gpt-5-mini',400000),('azure/gpt-5-nano',400000),('azure/gpt-5-pro',400000),('azure/gpt-5.1',400000),('azure/gpt-5.1-codex',400000),('azure/gpt-5.1-codex-max',272000),('azure/gpt-5.1-codex-mini',400000),('azure/gpt-5.2',400000),('azure/gpt-5.2-codex',400000),('azure/gpt-5.3-codex',400000),('azure/gpt-5.4',1050000),('azure/gpt-5.4-mini',400000),('azure/gpt-5.4-nano',400000),('azure/gpt-5.4-pro',1050000),('azure/gpt-5.5',1050000),('azure/gpt-5.6-luna',1050000),('azure/gpt-5.6-sol',1050000),('azure/gpt-5.6-terra',1050000),('azure/gpt-6-astra',1050000),('azure/gpt-6-luna',1050000),('azure/gpt-6-sol',1050000),('azure/gpt-6.1-sol',1050000),('azure/gpt-6.1-terra',1050000),('azure/gpt-oss-120b',131072),('azure/grok-4-3',200000),('baai/bge-m3',8192),('baai/bge-reranker-v2-m3',8000),('baichuan/baichuan-m2-32b',131072),('baidu/cobuddy',131072),('baidu/deepseek-v4-flash',1048576),('baidu/deepseek-v4-pro',1048576),('baidu/deepseek-v4.1-flash',1048576),('baidu/deepseek-v4.1-flash-1017',1048576),('baidu/ernie-4.5-21B-a3b',120000),('baidu/ernie-4.5-300b-a47b-paddle',123000),('baidu/ernie-4.5-vl-424b-a47b',123000),('baidu/glm-5.1',202752),('baidu/glm-5.2',1048576),('baidu/glm-5.3',1048576),('baidu/glm-5.3-flash',1048576),('baidu/kimi-k3',1048576),('bailian/qwen-flash',1000000),('bailian/qwen-max',32768),('bailian/qwen-plus',1000000),('bailian/qwen-vl-max',131072),('bailian/qwen3-coder-flash',1000000),('bailian/qwen3-coder-next',262144),('bailian/qwen3-coder-plus',1048576),('bailian/qwen3-max',262144),('bailian/qwen3.5-122b-a10b',256000),('bailian/qwen3.5-27b',262144),('bailian/qwen3.5-35b-a3b',262144),('bailian/qwen3.5-397b-a17b',256000),('bailian/qwen3.5-flash',1000000),('bailian/qwen3.5-plus',1000000),('bailian/qwen3.6-27b',256000),('bailian/qwen3.6-flash',1000000),('bailian/qwen3.6-max-preview',262144),('bailian/qwen3.6-plus',1000000),('bailian/qwen3.7-max',1000000),('bailian/qwen3.7-plus',1000000),('bailian/qwen3.8-27b',1131072),('bailian/qwen3.8-flash',1000000),('bailian/qwen3.8-max',1000000),('bailian/qwen3.8-max-0902',1000000),('baseten/Kimi-K2-Instruct-FP4',131072),('beam',1048576),('beam-free',1048576),('bee-brood',262144),('bee-buzz',262144),('bee-cell',131072),('bee-comb',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('bee-hive',262144),('bee-swarm',1000000),('bfl/flux-2-flex',0),('bfl/flux-2-klein-4b',0),('bfl/flux-2-klein-9b',0),('bfl/flux-2-max',67300),('bfl/flux-2-pro',67300),('bfl/flux-3-image',0),('bfl/flux-3-image-klein',0),('bfl/flux-3-video',0),('bfl/flux-kontext-max',512),('bfl/flux-kontext-pro',512),('bfl/flux-pro-1.0-fill',512),('bfl/flux-pro-1.1',512),('bfl/flux-pro-1.1-ultra',512),('bge-m3',8192),('bge-multilingual-gemma2',8191),('bge-reranker-v2-m3',8192),('bge_multilingual_gemma2',8000),('big-pickle',200000),('black-forest-labs/FLUX.2-klein-4B',0),('black-forest-labs/flux.1-dev',0),('black-forest-labs/flux_1-kontext-dev',0),('black-forest-labs/flux_1-schnell',0),('black-forest-labs/flux_2-klein-4b',0),('brick-complexity-pro',100000),('brick-v1-beta',100000),('bytedance-pro-latest',262144),('bytedance-seed/seed-1.6',262144),('bytedance-seed/seed-1.6-flash',262144),('bytedance-seed/seed-2-1-turbo',262144),('bytedance-seed/seed-2.0-code',262144),('bytedance-seed/seed-2.0-lite',262144),('bytedance-seed/seed-2.0-mini',262144),('bytedance/deepseek-v3.2',131072),('bytedance/deepseek-v4-flash',1048576),('bytedance/deepseek-v4-pro',1048576),('bytedance/dola-seed-2.0-code',256000),('bytedance/dola-seed-2.0-code-preview',131072),('bytedance/dola-seed-2.0-lite',256000),('bytedance/dola-seed-2.0-mini',256000),('bytedance/dola-seed-2.0-pro',256000),('bytedance/doubao-seed-1.8',256000),('bytedance/doubao-seed-2.0-code',256000),('bytedance/doubao-seed-2.0-lite',256000),('bytedance/doubao-seed-2.0-mini',256000),('bytedance/doubao-seed-2.0-pro',256000),('bytedance/doubao-seed-2.1-pro',256000),('bytedance/doubao-seed-2.1-turbo',256000),('bytedance/doubao-seed-code',256000),('bytedance/glm-4.7',200000),('bytedance/glm-5.2',1024000),('bytedance/seed-1-6-250615',256000),('bytedance/seed-1-6-250915',256000),('bytedance/seed-1-6-flash-250715',256000),('bytedance/seed-1-8-251228',256000),('bytedance/seed-1.6',256000),('bytedance/seed-1.8',256000),('bytedance/seed-2-0-code-preview-260328',262144),('bytedance/seed-2-0-lite-260428',262144),('bytedance/seed-2-0-mini-260428',262144),('bytedance/seed-2-0-pro-260328',262144),('bytedance/seed-2.1-turbo',262144),('bytedance/seedance-2',4096),('bytedance/seedance-2.0',0),('bytedance/seedance-2.0-fast',0),('bytedance/seedance-2.0-mini',0),('bytedance/seedance-2.5',0),('bytedance/seedance-v1.0-pro',0),('bytedance/seedance-v1.0-pro-fast',0),('bytedance/seedance-v1.5-pro',0),('bytedance/seedream-4.0',0),('bytedance/seedream-4.5',0),('bytedance/seedream-5.0-lite',0),('bytedance/seedream-5.0-pro',0),('c4ai-aya-vision-32b',16000),('ca.amazon.nova-lite-v1:0',300000),('callstack/apex',262144),('canopylabs/orpheus-arabic-saudi',4000),('canopylabs/orpheus-v1-english',4000),('canopywave/deepseek-v4-flash',1000000),('canopywave/deepseek-v4-pro',1000000),('canopywave/glm-5.2',200000),('canopywave/kimi-k2.6',262144),('canopywave/kimi-k3',1048576),('cat-jam-free',1048576),('celeris-1',8192),('cerebras/gpt-oss-120b',131072),('cerebras/llama-3.3-70b-cs',0),('cerebras/qwen-3.8-27b',131072),('cerebras/qwen3-235b-2507-cs',0),('cerebras/qwen3-32b-cs',0),('chatgpt-image-latest',0),('clarifai/main/models/mm-poly-8b',32768),('claude-3-5-haiku',200000),('claude-3-7-sonnet-20250219',200000),('claude-3-haiku-20240307',200000),('claude-3.5-haiku',200000),('claude-3.5-sonnet',200000),('claude-3.5-sonnet-v2',200000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('claude-3.7-sonnet',200000),('claude-4-5-sonnet',200000),('claude-4-6-sonnet',1000000),('claude-4.0-opus',200000),('claude-4.0-sonnet',200000),('claude-4.1-opus',200000),('claude-4.5-haiku',200000),('claude-4.5-opus',200000),('claude-4.5-sonnet',200000),('claude-fable-5',1000000),('claude-fable-5-1',1000000),('claude-fable-5-1@default',1000000),('claude-fable-5.1',1000000),('claude-fable-5.1@eu',1000000),('claude-fable-5@default',1000000),('claude-fable-5@eu',1000000),('claude-haiku-4-5',200000),('claude-haiku-4-5-20251001',200000),('claude-haiku-4-5@20251001',200000),('claude-haiku-4-5@eu',200000),('claude-haiku-4.5',200000),('claude-haiku-5-5',1000000),('claude-haiku-5-5@default',1000000),('claude-haiku-5-5@eu',1000000),('claude-haiku-5.5',1000000),('claude-mythos-5',1000000),('claude-opus-4',200000),('claude-opus-4-1',200000),('claude-opus-4-1-20250805',200000),('claude-opus-4-1-20250805-thinking',200000),('claude-opus-4-1@20250805',200000),('claude-opus-4-20250514',200000),('claude-opus-4-5',200000),('claude-opus-4-5-20251101',200000),('claude-opus-4-5-think',200000),('claude-opus-4-5@20251101',200000),('claude-opus-4-5@eu',200000),('claude-opus-4-6',1000000),('claude-opus-4-6-think',1000000),('claude-opus-4-6@default',1000000),('claude-opus-4-6@eu',1000000),('claude-opus-4-7',1000000),('claude-opus-4-7-think',1000000),('claude-opus-4-7-thinking',1000000),('claude-opus-4-7@default',1000000),('claude-opus-4-7@eu',1000000),('claude-opus-4-8',1000000),('claude-opus-4-8-fast',1000000),('claude-opus-4-8-think',1000000),('claude-opus-4-8@default',1000000),('claude-opus-4-8@eu',1000000),('claude-opus-4.7',200000),('claude-opus-4.8',1000000),('claude-opus-4@20250514',200000),('claude-opus-5',1000000),('claude-opus-5-5',1000000),('claude-opus-5-5-fast',1000000),('claude-opus-5-5@default',1000000),('claude-opus-5-5@eu',1000000),('claude-opus-5-fast',1000000),('claude-opus-5-thinking',1000000),('claude-opus-5.5',1000000),('claude-opus-5@default',1000000),('claude-opus-5@eu',1000000),('claude-opus-latest',1000000),('claude-opus4-5',200000),('claude-opus4-6',1000000),('claude-opus4-7',1000000),('claude-opus4-8',1000000),('claude-sonnet-4',1000000),('claude-sonnet-4-20250514',200000),('claude-sonnet-4-5',200000),('claude-sonnet-4-5-20250929',200000),('claude-sonnet-4-5-20250929-thinking',200000),('claude-sonnet-4-5-think',200000),('claude-sonnet-4-5@20250929',200000),('claude-sonnet-4-5@eu',1000000),('claude-sonnet-4-6',1000000),('claude-sonnet-4-6-think',1000000),('claude-sonnet-4-6-thinking',1000000),('claude-sonnet-4-6@default',1000000),('claude-sonnet-4-6@eu',1000000),('claude-sonnet-4.6',200000),('claude-sonnet-4@20250514',200000),('claude-sonnet-4@eu',1000000),('claude-sonnet-5',1000000),('claude-sonnet-5-5',1000000),('claude-sonnet-5-5@default',1000000),('claude-sonnet-5-5@eu',1000000),('claude-sonnet-5.5',1000000),('claude-sonnet-5@default',1000000),('claude-sonnet-5@eu',1000000),('claudinio',256000),('claudius',256000),('claw-high',1048576),('claw-low',1048576),('claw-medium',1048576),('cline-pass/deepseek-v4-flash',1000000),('cline-pass/deepseek-v4-pro',1000000),('cline-pass/deepseek-v4.1-flash',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('cline-pass/glm-5.2',1000000),('cline-pass/glm-5.3',1000000),('cline-pass/glm-5.3-flash',1000000),('cline-pass/kimi-k2.6',262144),('cline-pass/kimi-k2.7-code',262144),('cline-pass/kimi-k3',1048576),('cline-pass/mimo-v2.5',1048576),('cline-pass/mimo-v2.5-pro',1048576),('cline-pass/mimo-v2.6-flash',1048576),('cline-pass/mimo-v2.6-pro',1048576),('cline-pass/minimax-m3',1048576),('cline-pass/muse-spark-1.3-contributor',1048576),('cline-pass/qwen3.7-max',1000000),('cline-pass/qwen3.7-plus',1000000),('cline-pass/qwen3.8-max',1000000),('cloudflare/@cf/deepseek-ai/deepseek-v4-flash-0731',1048576),('cloudflare/@cf/deepseek-ai/deepseek-v4-pro-0813',1048576),('cloudflare/@cf/deepseek-ai/deepseek-v4.1-flash-1017',1048576),('cloudflare/@cf/meta/llama-3.2-1b-instruct',60000),('cloudflare/@cf/meta/llama-3.2-3b-instruct',80000),('cloudflare/@cf/meta/llama-guard-3-8b',131072),('cloudflare/@cf/qwen/qwen2.5-coder-32b-instruct',32768),('cloudflare/@cf/zai-org/glm-4.7-flash',131072),('cloudflare/deepseek-v4-flash',1048576),('cloudflare/deepseek-v4-pro',1048576),('cloudflare/deepseek-v4.1-flash-1017',1048576),('cloudflare/glm-5.3',1048576),('cloudflare/glm-5.3-flash',1048576),('code-max',1000000),('code-prime',196608),('codestral-2501',256000),('codestral-2508',256000),('codestral-latest',256000),('codex-mini',200000),('coding-glm-5.1',200000),('coding-glm-5.1-free',200000),('coding-glm-5.2-free',1000000),('coding-glm-5.3-flash-free',1000000),('coding-glm-5.3-free',1000000),('coding-minimax-m2.7',204800),('coding-minimax-m2.7-free',204800),('coding-minimax-m2.7-highspeed',204800),('coding-xiaomi-mimo-v2.5',1048576),('coding-xiaomi-mimo-v2.5-pro',1048576),('cohere--command-a-reasoning',256000),('cohere-command-a',131072),('cohere-embed-v3-english',512),('cohere-embed-v3-multilingual',512),('cohere/command-a',256000),('cohere/command-a-03-2025',288000),('cohere/command-a-plus',192000),('cohere/north-mini-code:free',256000),('cohere/rerank-v3.5',4096),('cohere/rerank-v4-fast',32000),('cohere/rerank-v4-pro',32000),('cohere/rerank-v5-fast',32768),('cohere/rerank-v5-pro',32768),('command-a-03-2025',256000),('command-a-reasoning-08-2025',256000),('command-a-translate-08-2025',8000),('consensusprotocol/Qwen3.8-27B',262000),('consensusprotocol/deepseek-v4-flash',1000000),('consensusprotocol/deepseek-v4.1-flash',1048576),('consensusprotocol/gemma-4-31b-it',262144),('consensusprotocol/glm-5.3-flash',1048576),('consensusprotocol/mimo-v2.6-flash',1048576),('consensusprotocol/minimax-m3',1048576),('crouton-alpha-free',1048576),('databricks-claude-haiku-4-5',200000),('databricks-claude-opus-4-1',200000),('databricks-claude-opus-4-5',200000),('databricks-claude-opus-4-6',1000000),('databricks-claude-opus-4-7',1000000),('databricks-claude-sonnet-4',200000),('databricks-claude-sonnet-4-5',200000),('databricks-claude-sonnet-4-6',1000000),('databricks-gemini-2-5-flash',1048576),('databricks-gemini-2-5-pro',1048576),('databricks-gemini-3-1-flash-lite',1048576),('databricks-gemini-3-1-pro',1048576),('databricks-gemini-3-5-flash',1048576),('databricks-gemini-3-flash',1048576),('databricks-gemini-3-pro',1048576),('databricks-glm-5-2',1000000),('databricks-gpt-5',400000),('databricks-gpt-5-1',400000),('databricks-gpt-5-2',400000),('databricks-gpt-5-4',1050000),('databricks-gpt-5-4-mini',400000),('databricks-gpt-5-4-nano',400000),('databricks-gpt-5-5',1050000),('databricks-gpt-5-6-luna',1050000),('databricks-gpt-5-6-sol',1050000),('databricks-gpt-5-6-terra',1050000),('databricks-gpt-5-mini',400000),('databricks-gpt-5-nano',400000),('databricks-gpt-oss-120b',131072),('databricks-gpt-oss-20b',131072),('databricks-kimi-k2-7-code',262144),('databricks/databricks-deepseek-v4-flash-0731',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('databricks/databricks-gpt-oss-120b',131072),('databricks/databricks-gpt-oss-120b@eu',131072),('databricks/databricks-gpt-oss-20b',131072),('databricks/databricks-gpt-oss-20b@eu',131072),('databricks/databricks-qwen3-next-80b-a3b-instruct',262144),('databricks/databricks-qwen3-next-80b-a3b-instruct@eu',262144),('deep-deepseek-v4-flash',1000000),('deep-deepseek-v4-pro',1000000),('deep-research-max-preview-04-2026',131072),('deep-research-preview-04-2026',131072),('deepinfra/ByteDance/Seed-2.0-code',256000),('deepinfra/ByteDance/Seed-2.0-mini',256000),('deepinfra/Gryphe/MythoMax-L2-13b',4096),('deepinfra/NousResearch/Hermes-3-Llama-3.1-405B',131072),('deepinfra/NousResearch/Hermes-3-Llama-3.1-70B',131072),('deepinfra/Qwen/Qwen2.5-7B-Instruct',32768),('deepinfra/Qwen/Qwen3-235B-A22B-Instruct-2507',262144),('deepinfra/Qwen/Qwen3-235B-A22B-Thinking-2507',262144),('deepinfra/Qwen/Qwen3-Coder-480B-A35B-Instruct',262144),('deepinfra/Qwen/Qwen3-Max',256000),('deepinfra/Qwen/Qwen3-Next-80B-A3B-Instruct',262144),('deepinfra/Qwen/Qwen3-VL-235B-A22B-Instruct',262144),('deepinfra/Qwen/Qwen3-VL-30B-A3B-Instruct',262144),('deepinfra/deepseek-ai/DeepSeek-R1',163840),('deepinfra/deepseek-ai/DeepSeek-R1-0528',163840),('deepinfra/deepseek-ai/DeepSeek-V3',163840),('deepinfra/deepseek-ai/DeepSeek-V3-0324',163840),('deepinfra/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('deepinfra/deepseek-ai/DeepSeek-V4-Pro-0813',1048576),('deepinfra/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('deepinfra/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('deepinfra/deepseek-v3.2',160000),('deepinfra/deepseek-v4-flash',1000000),('deepinfra/deepseek-v4-pro',1048576),('deepinfra/deepseek-v4.1-flash',1048576),('deepinfra/deepseek-v4.1-flash-1017',1048576),('deepinfra/gemma-4-26b-a4b-it',262144),('deepinfra/gemma-4-31b-it',262144),('deepinfra/google/gemma-3-12b-it',131072),('deepinfra/google/gemma-3-27b-it',131072),('deepinfra/google/gemma-3-4b-it',131072),('deepinfra/granite-4.2-8b',131072),('deepinfra/ibm-granite/granite-4.2-8b',131072),('deepinfra/ling-3.0-flash',262144),('deepinfra/ling-3.0-flash-vl',131072),('deepinfra/meta-llama/Llama-3.2-11B-Vision-Instruct',131072),('deepinfra/meta-llama/Llama-3.2-3B-Instruct',131072),('deepinfra/meta-llama/Llama-3.3-70B-Instruct',131072),('deepinfra/meta-llama/Llama-Guard-3-8B',131072),('deepinfra/meta-llama/Llama-Guard-4-12B',163840),('deepinfra/meta-models/Muse-Glimmer-30B',131072),('deepinfra/microsoft/WizardLM-2-8x22B',65536),('deepinfra/mimo-v2.6-flash',1048576),('deepinfra/mimo-v2.6-pro',1048576),('deepinfra/mistralai/Mistral-Small-24B-Instruct-2501',32768),('deepinfra/mistralai/Mixtral-8x7B-Instruct-v0.1',32768),('deepinfra/moonshotai/Kimi-K2-Instruct',131072),('deepinfra/moonshotai/Kimi-K2.5',262144),('deepinfra/muse-glimmer-30b',131072),('deepinfra/nemotron-3-super-120b-a12b',262144),('deepinfra/nemotron-3-ultra-550b',262144),('deepinfra/nemotron-3-ultra-550b-a55b',262144),('deepinfra/nvidia/Llama-3.1-Nemotron-70B-Instruct',131072),('deepinfra/nvidia/Nemotron-3-Nano-30B-A3B',262144),('deepinfra/openai/gpt-oss-120b',131072),('deepinfra/openai/gpt-oss-20b',131072),('deepinfra/qwen3-vl-235b-a22b-instruct',262144),('deepinfra/qwen3-vl-30b-a3b-instruct',262144),('deepinfra/qwen3.5-9b',262144),('deepinfra/stepfun-ai/Step-3.5-Flash',262144),('deepinfra/stepfun-ai/Step-3.7-Flash',262144),('deepinfra/stepfun-ai/Step-5-Preview',1048576),('deepinfra/tencent/Hy3',262144),('deepinfra/tencent/Hy4-preview',1048576),('deepinfra/thinkingmachines/Inkling',524288),('deepinfra/thinkingmachines/Inkling-Small',524288),('deepinfra/zai-org/GLM-4.7-Flash',202752),('deepseek-3.2',163840),('deepseek-4-flash',1048576),('deepseek-ai/DeepSeek-OCR',8192),('deepseek-ai/DeepSeek-R1',164000),('deepseek-ai/DeepSeek-V3',164000),('deepseek-ai/DeepSeek-V3-0324',163840),('deepseek-ai/DeepSeek-V3-1',131072),('deepseek-ai/DeepSeek-V3.1',164000),('deepseek-ai/DeepSeek-V3.1-Terminus',164000),('deepseek-ai/DeepSeek-V3.2',164000),('deepseek-ai/DeepSeek-V3.2-Exp',164000),('deepseek-ai/DeepSeek-V3.2-TEE',131072),('deepseek-ai/DeepSeek-V4-Flash',1048575),('deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('deepseek-ai/DeepSeek-V4-Flash-0731-TEE',1048576),('deepseek-ai/DeepSeek-V4-Flash-Vision-Exp',1000000),('deepseek-ai/DeepSeek-V4-Pro',1048576),('deepseek-ai/DeepSeek-V4-Pro-0813',1000000),('deepseek-ai/DeepSeek-V4.1-Flash',1048576),('deepseek-ai/DeepSeek-V4.1-Flash-1017',1000000),('deepseek-ai/DeepSeek-V4.1-Flash-1017-Fast',1048576),('deepseek-ai/DeepSeek-V4.1-Flash-1017-abliterated',1048576),('deepseek-ai/DeepSeek-V4.1-Flash-1017:peft:262144',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('deepseek-ai/DeepSeek-V4.1-Flash-Fast',1048576),('deepseek-ai/DeepSeek-V4.1-Flash:peft:262144',262144),('deepseek-ai/deepseek-ocr/models/DeepSeek-OCR',8192),('deepseek-ai/deepseek-v3.1-maas',163840),('deepseek-ai/deepseek-v3.2-exp',163840),('deepseek-ai/deepseek-v3.2-exp-thinking',163840),('deepseek-ai/deepseek-v3.2-maas',163840),('deepseek-ai/deepseek-v4-flash',1048576),('deepseek-ai/deepseek-v4-flash-0731',1000000),('deepseek-ai/deepseek-v4-pro',1048576),('deepseek-ai/deepseek-v4.1-flash',1048576),('deepseek-ai/deepseek-v4.1-flash-1017',1048576),('deepseek-flash',1048576),('deepseek-ocr-2',8192),('deepseek-pro-latest',1000000),('deepseek-r1-distill-llama-8b',32768),('deepseek-r1-distill-qwen-1-5b',32768),('deepseek-r1-distill-qwen-14b',32768),('deepseek-r1-distill-qwen-32b',32768),('deepseek-r1-distill-qwen-7b',32768),('deepseek-tng-r1t2-chimera',130000),('deepseek-v3-1',131072),('deepseek-v3-2-exp',131072),('deepseek-v3.2',163840),('deepseek-v4-1-flash',1000000),('deepseek-v4-1-flash-1017',1000000),('deepseek-v4-1-flash-1017-uncensored',1000000),('deepseek-v4-1-flash-uncensored',1000000),('deepseek-v4-flash',1000000),('deepseek-v4-flash-0731',1048576),('deepseek-v4-flash-0731-fast',1000000),('deepseek-v4-flash-0731@eu',1048576),('deepseek-v4-flash-flex',1048560),('deepseek-v4-flash-free',200000),('deepseek-v4-flash-ga-260731',1000000),('deepseek-v4-flash-speed',1048560),('deepseek-v4-flash-vision-exp',1000000),('deepseek-v4-flash:free',1000000),('deepseek-v4-pro',1000000),('deepseek-v4-pro-0813',1000000),('deepseek-v4-pro-0813@eu',1048576),('deepseek-v4-pro-fast',1048576),('deepseek-v4-pro-ga-260813',1000000),('deepseek-v4-pro:0813',1048576),('deepseek-v4-pro:free',1000000),('deepseek-v4-pro@eu',1048576),('deepseek-v4.1-flash',1000000),('deepseek-v4.1-flash-1017',1050000),('deepseek-v4.1-flash-1017-abliterated',1048576),('deepseek-v4.1-flash-1017@eu',1048576),('deepseek-v4.1-flash-552b',1048576),('deepseek-v4.1-flash-cyber',1040000),('deepseek-v4.1-flash-fast',1048576),('deepseek-v4.1-flash-flex',1048560),('deepseek-v4.1-flash-free',200000),('deepseek-v4.1-flash:1017',1048576),('deepseek-v4.1-flash:fast',1000000),('deepseek-v4.1-flash@eu',1048576),('deepseek.v3-v1:0',163840),('deepseek.v3.2',163840),('deepseek/deepseek-chat',163840),('deepseek/deepseek-chat-v3-0324',163840),('deepseek/deepseek-chat-v3.1',163840),('deepseek/deepseek-flash',1000000),('deepseek/deepseek-latest',1048576),('deepseek/deepseek-math-v2',160000),('deepseek/deepseek-ocr-2',8192),('deepseek/deepseek-r1-0528',163840),('deepseek/deepseek-r1-turbo',64000),('deepseek/deepseek-reasoner',1000000),('deepseek/deepseek-v3',163840),('deepseek/deepseek-v3-0324',163840),('deepseek/deepseek-v3.1-terminus',163840),('deepseek/deepseek-v3.2',163840),('deepseek/deepseek-v3.2-exp',163840),('deepseek/deepseek-v3.2:thinking',163000),('deepseek/deepseek-v4-flash',1048576),('deepseek/deepseek-v4-flash-0423',1000000),('deepseek/deepseek-v4-flash-0423:thinking',1048576),('deepseek/deepseek-v4-flash-0731',1048576),('deepseek/deepseek-v4-flash-0731-fast',1000000),('deepseek/deepseek-v4-flash-0731:thinking',1048576),('deepseek/deepseek-v4-flash-fast',1000000),('deepseek/deepseek-v4-flash-free',1000000),('deepseek/deepseek-v4-flash-latest',1048576),('deepseek/deepseek-v4-flash-vision-exp',1048576),('deepseek/deepseek-v4-flash:thinking',1048576),('deepseek/deepseek-v4-pro',1048576),('deepseek/deepseek-v4-pro-0423',1000000),('deepseek/deepseek-v4-pro-0813',1048576),('deepseek/deepseek-v4-pro-0813:thinking',1048576),('deepseek/deepseek-v4-pro:thinking',1048576),('deepseek/deepseek-v4.1-flash',1048576),('deepseek/deepseek-v4.1-flash-0910-uncensored',524288),('deepseek/deepseek-v4.1-flash-0910-uncensored:thinking',524288),('deepseek/deepseek-v4.1-flash-1017',1048576),('deepseek/deepseek-v4.1-flash-1017-fast',1048576),('deepseek/deepseek-v4.1-flash-1017-uncensored',1048576),('deepseek/deepseek-v4.1-flash-1017-uncensored:thinking',1048576),('deepseek/deepseek-v4.1-flash-1017:thinking',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('deepseek/deepseek-v4.1-flash-fast',1048576),('deepseek/deepseek-v4.1-flash-uncensored',1048576),('deepseek/deepseek-v4.1-flash-uncensored:thinking',1048576),('deepseek/deepseek-v4.1-flash:thinking',1048576),('deepseek/deepseek_v3',64000),('devstral-2-123b-instruct-2512',200000),('devstral-2512',262144),('devstral-latest',256000),('devstral-latest@eu',256000),('devstral-medium-latest',262144),('dots-studio/dots-3-note-preview:free',512000),('doubao-seed-1-6-251015',256000),('doubao-seed-1-6-flash-250828',256000),('doubao-seed-1-6-thinking-250715',256000),('doubao-seed-1-6-vision-250815',256000),('doubao-seed-1-8-251215',224000),('doubao-seed-1-8-251228',256000),('doubao-seed-1.6',256000),('doubao-seed-1.6-flash',256000),('doubao-seed-1.6-thinking',256000),('doubao-seed-2-0-code-preview',256000),('doubao-seed-2-0-code-preview-260215',262144),('doubao-seed-2-0-lite-260215',256000),('doubao-seed-2-0-lite-260428',256000),('doubao-seed-2-0-mini-260215',256000),('doubao-seed-2-0-mini-260428',256000),('doubao-seed-2-0-pro',256000),('doubao-seed-2-0-pro-260215',256000),('doubao-seed-2-1-pro-260628',256000),('doubao-seed-2-1-turbo-260628',256000),('doubao-seed-2.0-code',256000),('doubao-seed-2.0-lite',256000),('doubao-seed-2.0-mini',256000),('doubao-seed-2.0-pro',256000),('doubao-seed-2.1-turbo',256000),('doubao-seed-character-260628',256000),('doubao-seed-evolving',256000),('dsv4',1048576),('duo-chat-fable-5',1000000),('duo-chat-fable-5-1',1000000),('duo-chat-gpt-5-1',400000),('duo-chat-gpt-5-2',400000),('duo-chat-gpt-5-2-codex',400000),('duo-chat-gpt-5-3-codex',400000),('duo-chat-gpt-5-4',1050000),('duo-chat-gpt-5-4-mini',400000),('duo-chat-gpt-5-4-nano',400000),('duo-chat-gpt-5-5',1050000),('duo-chat-gpt-5-6-luna',1050000),('duo-chat-gpt-5-6-sol',1050000),('duo-chat-gpt-5-6-terra',1050000),('duo-chat-gpt-5-codex',400000),('duo-chat-gpt-5-mini',400000),('duo-chat-gpt-6-1-sol',1050000),('duo-chat-gpt-6-astra',1050000),('duo-chat-gpt-6-luna',1050000),('duo-chat-gpt-6-sol',1050000),('duo-chat-haiku-4-5',200000),('duo-chat-haiku-5-5',1000000),('duo-chat-opus-4-5',200000),('duo-chat-opus-4-6',1000000),('duo-chat-opus-4-7',1000000),('duo-chat-opus-4-8',1000000),('duo-chat-opus-5',1000000),('duo-chat-opus-5-5',1000000),('duo-chat-sonnet-4-5',200000),('duo-chat-sonnet-4-6',1000000),('duo-chat-sonnet-5',1000000),('duo-chat-sonnet-5-5',1000000),('e5-large-v2',512),('echo',262144),('elevenlabs/elevenlabs-music',2000),('elorian/glimpse',262144),('empiriolabs/deepseek-v4-flash-el',1000000),('empiriolabs/deepseek-v4-pro-el',1000000),('entrim/deepseek-v4.1-flash-1017',1048576),('entrim/glm-5.3',1048576),('entrim/glm-5.3-flash',1048576),('ernie-5.1',119000),('ernie-5.1:thinking',119000),('essentialai/Rnj-1-Instruct',32768),('eu.amazon.nova-2-lite-v1:0',1000000),('eu.amazon.nova-lite-v1:0',300000),('eu.amazon.nova-pro-v1:0',300000),('eu.anthropic.claude-fable-5',1000000),('eu.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('eu.anthropic.claude-haiku-5-5',1000000),('eu.anthropic.claude-opus-4-5-20251101-v1:0',200000),('eu.anthropic.claude-opus-4-6-v1',1000000),('eu.anthropic.claude-opus-4-7',1000000),('eu.anthropic.claude-opus-4-8',1000000),('eu.anthropic.claude-opus-5',1000000),('eu.anthropic.claude-opus-5-5',1000000),('eu.anthropic.claude-sonnet-4-20250514-v1:0',200000),('eu.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('eu.anthropic.claude-sonnet-4-6',1000000),('eu.anthropic.claude-sonnet-5',1000000),('eu.anthropic.claude-sonnet-5-5',1000000),('evroc/roc',262144),('exo-free',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('failspy/Meta-Llama-3-70B-Instruct-abliterated-v3.5',8192),('fal-ai/elevenlabs/tts/multilingual-v2',0),('fal-ai/fast-sdxl',0),('fal-ai/flux/schnell',0),('fal-ai/stable-audio-25/text-to-audio',0),('faster-whisper-large-v3',448),('fastgpt',32768),('fastino/GLiNER-2.5-Decide',8192),('fastino/gliguard-LLMGuardrails-300M',8192),('fastino/gliguard-PII-multi',8192),('fastino/gliner2-base-v1',2048),('fastino/gliner2-large-v1',8192),('fastino/gliner2-multi-large-v1',8192),('fastino/gliner2-multi-v1',8192),('fastino/gliner2-privacy-filter-PII-multi',8192),('fastino/gliner2.5-base-v1',4096),('fastino/gliner2.5-multi-v1',4096),('featherless-ai/Qwerky-72B',32000),('fireworks-ai/kimi-k2.5-fw',262144),('fireworks/deepseek-v4.1-flash',1048576),('fireworks/ember-1',1048576),('fireworks/glm-5.2',1000000),('fireworks/glm-5.3',1048576),('fireworks/glm-5.3-flash',1048576),('fireworks/gpt-oss-120b',131072),('fireworks/gpt-oss-20b',131072),('fireworks/kimi-k3',1040384),('fireworks/kimi-k3-fast',1040384),('fireworks_ai/accounts/fireworks/models/ember-1',1048576),('fireworks_ai/accounts/fireworks/models/gpt-oss-120b',131072),('fireworks_ai/accounts/fireworks/models/inkling',1048576),('fireworks_ai/accounts/fireworks/models/muse-spark-open',1048576),('fireworks_ai/gpt-oss-120b',131072),('fish-audio/drama-3',0),('fish-audio/s1',0),('fish-audio/s2-pro',0),('fish-audio/s2.1-pro',0),('fish-audio/transcribe-1',0),('fledge-alpha-free',1048576),('flexai/DeepSeek-V4-Flash-0731',1048576),('flexai/DeepSeek-V4-Flash-0731@eu',1048576),('flexai/DeepSeek-V4.1-Flash-1017',1048576),('flexai/Muse-Glimmer-30B',131072),('flexai/Step-3.7-Flash',262144),('flexai/deepseek-v4-flash',1048576),('flexai/deepseek-v4.1-flash-1017',1048576),('flexai/glm-5.2',1048576),('flexai/glm-5.3-flash',1048576),('flexai/gpt-oss-120b',131072),('flexai/gpt-oss-20b',131072),('flint-40b-free',262144),('fugu',1000000),('fugu-max',1000000),('fugu-ultra',1000000),('fugu-ultra-20260615',1000000),('fugu-ultra-v1-0',1000000),('fugu-ultra-v1-1',1000000),('fugu-ultra-v2-0',1000000),('fugu-ultra-v2.0',1000000),('gemini-2-5-flash',1048576),('gemini-2-5-flash-lite',1048576),('gemini-2.0-flash',1048576),('gemini-2.0-flash-lite',1048576),('gemini-2.0-pro-exp-02-05',2097152),('gemini-2.5-flash',1048576),('gemini-2.5-flash-image',32768),('gemini-2.5-flash-lite',1048576),('gemini-2.5-flash-lite-preview-06-17',1048576),('gemini-2.5-flash-lite-preview-09-2025',1000000),('gemini-2.5-flash-lite-preview-09-2025-thinking',1048576),('gemini-2.5-flash-lite@eu',1048576),('gemini-2.5-flash-nothink',1000000),('gemini-2.5-flash-nothinking',1048576),('gemini-2.5-flash-preview-04-17',1048576),('gemini-2.5-flash-preview-04-17:thinking',1048576),('gemini-2.5-flash-preview-05-20',1048576),('gemini-2.5-flash-preview-05-20:thinking',1048000),('gemini-2.5-flash-preview-09-2025',1000000),('gemini-2.5-flash-preview-09-2025-thinking',1048576),('gemini-2.5-flash-preview-tts',8192),('gemini-2.5-flash-tts',32768),('gemini-2.5-flash@eu',1048576),('gemini-2.5-pro',1048576),('gemini-2.5-pro-exp-03-25',1048576),('gemini-2.5-pro-preview-03-25',1048576),('gemini-2.5-pro-preview-05-06',1048576),('gemini-2.5-pro-preview-06-05',1048576),('gemini-2.5-pro-preview-tts',8192),('gemini-2.5-pro-tts',32768),('gemini-2.5-pro@eu',1048576),('gemini-3-1-flash-lite',1048576),('gemini-3-1-flash-tts',8192),('gemini-3-1-pro',1048576),('gemini-3-1-pro-preview',1000000),('gemini-3-5-flash',1048576),('gemini-3-5-flash-lite',1048576),('gemini-3-6-flash',1048576),('gemini-3-7-flash',1048576),('gemini-3-8-flash',1048576),('gemini-3-flash',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('gemini-3-flash-preview',1048576),('gemini-3-pro',1048576),('gemini-3-pro-image',65536),('gemini-3-pro-image-preview',65536),('gemini-3-pro-preview',1000000),('gemini-3.0-flash-preview',1000000),('gemini-3.0-pro-image-preview',32768),('gemini-3.0-pro-preview',1000000),('gemini-3.1-flash-image',1048576),('gemini-3.1-flash-image-preview',1048576),('gemini-3.1-flash-lite',1048576),('gemini-3.1-flash-lite-image',65536),('gemini-3.1-flash-lite-preview',1048576),('gemini-3.1-flash-lite@eu',1048576),('gemini-3.1-flash-live-preview',131072),('gemini-3.1-flash-tts-preview',8192),('gemini-3.1-pro',1048576),('gemini-3.1-pro-preview',1048576),('gemini-3.1-pro-preview-customtools',1048576),('gemini-3.5-flash',200000),('gemini-3.5-flash-lite',1048576),('gemini-3.5-flash-lite@eu',1048576),('gemini-3.5-flash-thinking',1048576),('gemini-3.5-flash@eu',1048576),('gemini-3.5-live-translate-preview',16384),('gemini-3.6-flash',1000000),('gemini-3.7-flash',1000000),('gemini-3.7-flash@eu',1048576),('gemini-3.8-flash',1000000),('gemini-3.8-flash@eu',1048576),('gemini-4-argon',1048576),('gemini-4-argon-contributor',1048576),('gemini-4-argon@eu',1048576),('gemini-embedding',2048),('gemini-embedding-001',2048),('gemini-embedding-2',8192),('gemini-exp-1206',2097152),('gemini-flash-latest',1048576),('gemini-flash-lite-latest',1048576),('gemini-nano-banana-2.1',131072),('gemini-omni-flash-preview',131072),('gemini-pro-latest',1048576),('gemini/gemini-2.5-flash',1048576),('gemini/gemini-2.5-flash-lite',1048576),('gemini/gemini-2.5-pro',1048576),('gemini/gemini-3-flash-preview',1048576),('gemini/gemini-3.1-pro-preview',1048576),('gemini/gemini-3.5-flash',1048576),('gemini/gemini-3.5-flash-lite',1048576),('gemini/gemini-3.6-flash',1048576),('gemini/gemini-3.7-flash',1048576),('gemini/gemini-3.8-flash',1048576),('gemini/gemini-4-argon',1048576),('gemma-3-12b',131072),('gemma-3-12b-it',131072),('gemma-3-27b',131072),('gemma-3-27b-it',40000),('gemma-4',131072),('gemma-4-12b-it',131072),('gemma-4-12b-it-semancer',131072),('gemma-4-12b-it-starry-ocean',131072),('gemma-4-12b-it-station-keeper',131072),('gemma-4-26b-a4b',262144),('gemma-4-26b-a4b-it',262144),('gemma-4-26b-a4b-it-chimerax',262144),('gemma-4-26b-a4b-it-chimeraxheretic',262144),('gemma-4-26b-a4b-it-darksoul',262144),('gemma-4-26b-a4b-it-luminous',262144),('gemma-4-26b-a4b-it-moonlight',262144),('gemma-4-26b-a4b-it-musica',262144),('gemma-4-26b-a4b-it-opusdistill',262144),('gemma-4-26b-a4b-it-shadowsiren',262144),('gemma-4-31B-it',256000),('gemma-4-31B-it-fp8',262144),('gemma-4-31b',262128),('gemma-4-31b-it',262144),('gemma-4-31b-it-darkidol',262144),('gemma-4-31b-it-fabled',262144),('gemma-4-31b-it-garnet',262144),('gemma-4-31b-it-gembrain',262144),('gemma-4-31b-it-gemsicle',262144),('gemma-4-31b-it-isometry',262144),('gemma-4-31b-it-novelist',262144),('gemma-4-31b-it-scarlet',262144),('gemma-4-31b-it:free',262144),('gemma-4-E4B-it-IQ4_XS',32768),('gemma-4-E4B-it-MLX-4bit',32768),('gemma-4-uncensored',256000),('gemma2-9b-it',8192),('gemma4',262144),('gemma4-26b',256000),('gemma4-31b',100000),('gemma4:31b',262144),('glm-4-5-flash',131072),('glm-4-6v-flash',131072),('glm-4-7-flash',202752),('glm-4-7-flash:free',200000),('glm-4-7-flashx',202752),('glm-4-long',1000000),('glm-4.5-flash',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('glm-4.5-flash:free',131072),('glm-4.6',204800),('glm-4.6v',131072),('glm-4.7',204800),('glm-4.7-flash',200000),('glm-4.7-flash-free',200000),('glm-4.7-flashx',200000),('glm-4.7-free',204800),('glm-5',204800),('glm-5-1',202745),('glm-5-2',1000000),('glm-5-2-260617',1000000),('glm-5-3',1048576),('glm-5-3-flash',1048576),('glm-5-3-flash-260828',1000000),('glm-5-free',204800),('glm-5-turbo',200000),('glm-5.1',204800),('glm-5.1@eu',200000),('glm-5.2',1000000),('glm-5.2-caveman',1000000),('glm-5.2-caveman-lite',1000000),('glm-5.2-caveman-ultra',1000000),('glm-5.2-fast',1000000),('glm-5.2-highspeed',1000000),('glm-5.2-honey',1000000),('glm-5.2-honey-lite',1000000),('glm-5.2-honey-ultra',1000000),('glm-5.2-nitro',200000),('glm-5.2-ponytail',1000000),('glm-5.2-ponytail-lite',1000000),('glm-5.2-ponytail-ultra',1000000),('glm-5.2:free',1000000),('glm-5.2@eu',1048576),('glm-5.3',1000000),('glm-5.3-fast',1048576),('glm-5.3-flash',1000000),('glm-5.3-flash-flex',1048560),('glm-5.3-flash-free',200000),('glm-5.3-flash:fast',1000000),('glm-5.3-flash@eu',1000000),('glm-5.3-flashx',1000000),('glm-5.3-flex',1048560),('glm-5.3-highspeed',1000000),('glm-5.3:fast',1000000),('glm-5.3@eu',1048576),('glm-5.x-menthol',202752),('glm-5v-turbo',200000),('glm-flash-latest',1000000),('glm-latest',1000000),('glm5.2',96000),('glm5.2-fast',1048576),('glm5.3',1000000),('glm5.3-754b',524288),('glm5.3-flash',1000000),('global.amazon.nova-2-lite-v1:0',1000000),('global.anthropic.claude-fable-5',1000000),('global.anthropic.claude-fable-5-1',1000000),('global.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('global.anthropic.claude-haiku-5-5',1000000),('global.anthropic.claude-opus-4-5-20251101-v1:0',200000),('global.anthropic.claude-opus-4-6-v1',1000000),('global.anthropic.claude-opus-4-7',1000000),('global.anthropic.claude-opus-4-8',1000000),('global.anthropic.claude-opus-5',1000000),('global.anthropic.claude-opus-5-5',1000000),('global.anthropic.claude-sonnet-4-20250514-v1:0',200000),('global.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('global.anthropic.claude-sonnet-4-6',1000000),('global.anthropic.claude-sonnet-5',1000000),('global.anthropic.claude-sonnet-5-5',1000000),('global.moonshotai.kimi-k3',1048576),('global.openai.gpt-5.6-luna',1050000),('global.openai.gpt-5.6-sol',1050000),('global.openai.gpt-5.6-terra',1050000),('global.openai.gpt-6-astra',1050000),('global.openai.gpt-6-luna',1050000),('global.openai.gpt-6-sol',1050000),('global.openai.gpt-6.1-sol',1050000),('global.openai.gpt-6.1-terra',1050000),('global.xai.grok-4.6',500000),('global.xai.grok-4.7',500000),('global.zai.glm-5.3',1000000),('google-ai-studio/gemini-3-flash-preview',1048576),('google-ai-studio/gemini-3.1-flash-lite',1048576),('google-ai-studio/gemini-3.1-pro-preview',1048576),('google-ai-studio/gemini-3.5-flash-lite',1048576),('google-ai-studio/gemini-3.6-flash',1048576),('google-ai-studio/gemini-3.8-flash',1048576),('google-ai-studio/gemini-4-argon',1048576),('google-ai-studio/gemini-pro-latest',1048576),('google-gemma-3-27b-it',198000),('google-gemma-4-26b-a4b-it',256000),('google-gemma-4-31b-it',256000),('google-vertex/gemini-3-flash-preview',1048576),('google-vertex/gemini-3.1-flash-lite',1048576),('google-vertex/gemini-3.1-pro-preview',1048576),('google-vertex/gemini-3.5-flash',1048576),('google-vertex/gemini-3.5-flash-lite',1048576),('google-vertex/gemini-3.6-flash',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('google-vertex/gemini-3.7-flash',1048576),('google-vertex/gemini-3.8-flash',1048576),('google-vertex/gemini-4-argon',1048576),('google.gemma-3-12b-it',131072),('google.gemma-3-27b-it',131072),('google.gemma-3-4b-it',131072),('google.gemma-4-26b-a4b',262144),('google.gemma-4-31b',262144),('google.gemma-4-e2b',131072),('google/deep-research-max-preview-04-2026',1048576),('google/deep-research-preview-04-2026',1048576),('google/diffusiongemma',262144),('google/diffusiongemma-26b-a4b-it',250000),('google/gemini-2.0-flash',990000),('google/gemini-2.0-flash-lite',990000),('google/gemini-2.5-flash',1048576),('google/gemini-2.5-flash-image',32768),('google/gemini-2.5-flash-lite',1048576),('google/gemini-2.5-pro',1048576),('google/gemini-2.5-pro-preview',1048576),('google/gemini-3-8-flash',1048576),('google/gemini-3-flash',1000000),('google/gemini-3-flash-preview',1048576),('google/gemini-3-flash-preview-thinking',1048576),('google/gemini-3-pro-image',131072),('google/gemini-3-pro-image-preview',65536),('google/gemini-3-pro-preview',1048576),('google/gemini-3.1-flash-image',131072),('google/gemini-3.1-flash-image-preview',65536),('google/gemini-3.1-flash-lite',1048576),('google/gemini-3.1-flash-lite-image',65536),('google/gemini-3.1-flash-lite-preview',1048576),('google/gemini-3.1-pro',1000000),('google/gemini-3.1-pro-preview',1048576),('google/gemini-3.1-pro-preview-customtools',1048576),('google/gemini-3.1-pro-preview-high',1048576),('google/gemini-3.1-pro-preview-low',1048576),('google/gemini-3.5-flash',1048576),('google/gemini-3.5-flash-lite',1048576),('google/gemini-3.5-flash-thinking',1048576),('google/gemini-3.5-transcribe',98304),('google/gemini-3.5-transcribe-live',0),('google/gemini-3.6-flash',1048576),('google/gemini-3.7-flash',1048576),('google/gemini-3.8-flash',1048576),('google/gemini-3.8-flash-lite-tts',8192),('google/gemini-3.8-flash-tts',8192),('google/gemini-3.8-live',131072),('google/gemini-3.8-live-extended-thinking',131072),('google/gemini-4-argon',1048576),('google/gemini-deep-research',1048576),('google/gemini-embedding-001',2048),('google/gemini-embedding-2',8192),('google/gemini-flash-latest',1048576),('google/gemini-flash-lite-latest',1048576),('google/gemini-nano-banana-2.1',65536),('google/gemini-omni-1.1-flash',131072),('google/gemini-omni-flash-preview',1000000),('google/gemini-pro-latest',1048576),('google/gemini-robotics-er-1.6-preview',131072),('google/gemini-robotics-er-2-preview',131072),('google/gemma-2-27b-it',8192),('google/gemma-3',125000),('google/gemma-3-12b-it',131072),('google/gemma-3-27b-it',131072),('google/gemma-3-4b-it',131072),('google/gemma-4-12B-it',262144),('google/gemma-4-26B-A4B-it',262144),('google/gemma-4-26b-a4b-it',262144),('google/gemma-4-26b-a4b-it-cybersecurity',262144),('google/gemma-4-26b-a4b-it-maas',262144),('google/gemma-4-26b-a4b-it:free',262144),('google/gemma-4-26b-a4b-it:thinking',262144),('google/gemma-4-31B-it',262144),('google/gemma-4-31B-turbo-TEE',131072),('google/gemma-4-31b',262144),('google/gemma-4-31b-it',262144),('google/gemma-4-31b-it:free',262144),('google/gemma-4-31b-it:thinking',262144),('google/gemma-4-E4B-it',131072),('google/gemma4-31b-splituntied',262144),('google/imagen-3',480),('google/imagen-3-fast',480),('google/imagen-4',480),('google/imagen-4-fast',480),('google/imagen-4-ultra',480),('google/lyria',0),('google/lyria-3-clip-preview',1048576),('google/lyria-3-pro-preview',1048576),('google/nano-banana',65536),('google/nano-banana-pro',65536),('google/text-embedding-005',8192),('google/text-multilingual-embedding-002',8192),('google/veo-2',480),('google/veo-3',480),('google/veo-3-fast',480),('google/veo-3.0-fast-generate-001',0),('google/veo-3.0-generate-001',0),('google/veo-3.1',480),('google/veo-3.1-fast',480)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('google/veo-3.1-fast-generate-001',0),('google/veo-3.1-generate-001',0),('google/veo-3.1-lite-generate-001',0),('google/veo3.1',400000),('google/veo3.1-fast',400000),('google/veo3.1-lite',400000),('gpt-3.5-turbo',16385),('gpt-3.5-turbo-0125',16384),('gpt-3.5-turbo-1106',16384),('gpt-3.5-turbo-instruct',4096),('gpt-4',8192),('gpt-4.1',1047576),('gpt-4.1-mini',1047576),('gpt-4.1-mini-2025-04-14',1047576),('gpt-4.1-mini@eu',1047576),('gpt-4.1-nano',1047576),('gpt-4.1-nano@eu',1047576),('gpt-4.1@eu',1047576),('gpt-4o-mini-transcribe',16000),('gpt-4o-transcribe',16000),('gpt-5',400000),('gpt-5-1',400000),('gpt-5-2',400000),('gpt-5-3-codex',400000),('gpt-5-4',1050000),('gpt-5-4-mini',400000),('gpt-5-4-nano',400000),('gpt-5-5',1050000),('gpt-5-5-pro',1050000),('gpt-5-6-luna',1050000),('gpt-5-6-sol',1050000),('gpt-5-6-terra',1050000),('gpt-5-chat-latest',400000),('gpt-5-codex',400000),('gpt-5-mini',400000),('gpt-5-mini@eu',200000),('gpt-5-nano',400000),('gpt-5-nano@eu',200000),('gpt-5-pro',400000),('gpt-5-thinking',400000),('gpt-5.1',400000),('gpt-5.1-chat-latest',400000),('gpt-5.1-codex',400000),('gpt-5.1-codex-max',400000),('gpt-5.1-codex-mini',400000),('gpt-5.1@eu',400000),('gpt-5.2',400000),('gpt-5.2-chat-latest',400000),('gpt-5.2-codex',400000),('gpt-5.2-pro',400000),('gpt-5.3-chat-latest',400000),('gpt-5.3-codex',400000),('gpt-5.3-codex-xhigh',400000),('gpt-5.4',1050000),('gpt-5.4-mini',400000),('gpt-5.4-nano',400000),('gpt-5.4-pro',1050000),('gpt-5.4:free',1050000),('gpt-5.4@eu',1050000),('gpt-5.5',1050000),('gpt-5.5-pro',1050000),('gpt-5.5:free',1050000),('gpt-5.5@eu',1050000),('gpt-5.6',1050000),('gpt-5.6-luna',1050000),('gpt-5.6-luna-pro',1050000),('gpt-5.6-luna@eu',1050000),('gpt-5.6-sol',1050000),('gpt-5.6-sol-pro',1050000),('gpt-5.6-sol@eu',1050000),('gpt-5.6-terra',1050000),('gpt-5.6-terra-pro',1050000),('gpt-5.6-terra@eu',1050000),('gpt-5@eu',400000),('gpt-6-1-sol',1050000),('gpt-6-astra',1050000),('gpt-6-luna',1050000),('gpt-6-luna@eu',1050000),('gpt-6-sol',1050000),('gpt-6-sol@eu',1050000),('gpt-6.1-sol',1050000),('gpt-6.1-sol@eu',1050000),('gpt-6.1-terra',1050000),('gpt-6.1-terra@eu',1050000),('gpt-chat-latest',400000),('gpt-daybreak-blue-latest',1050000),('gpt-daybreak-red-latest',400000),('gpt-image-1',0),('gpt-image-1-mini',0),('gpt-image-1.5',0),('gpt-image-2',0),('gpt-image-2.5-flare',0),('gpt-image-2.5-sunburst',0),('gpt-live-transcribe',0),('gpt-oss-120b',131072),('gpt-oss-20b',131072),('gpt-oss:120b',131072),('gpt-oss:20b',131072),('gpt-sol-latest',1000000),('gpt-transcribe',0)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('granite-4.2-8b',131072),('green-r',131072),('green-r-raw',131072),('green-s',0),('green-s-pro',0),('greenference/glm-5.3-flash',1048576),('greenference/gpt-oss-20b',131072),('greenference/qwen3-14b',16384),('greenference/qwen3-30b-a3b',8192),('greenference/qwen3.6-27b',16384),('greenpt/deepseek-v4-flash-0731',1000000),('greenpt/deepseek-v4.1-flash',1000000),('greenpt/qwen3-235b-a22b-instruct-2507',250000),('grok-3',131072),('grok-3-mini',131072),('grok-4',256000),('grok-4-0709',256000),('grok-4-1-fast-non-reasoning',2000000),('grok-4-1-fast-reasoning',2000000),('grok-4-20',2000000),('grok-4-20-beta-0309-non-reasoning',2000000),('grok-4-20-beta-0309-reasoning',2000000),('grok-4-20-multi-agent',2000000),('grok-4-20-non-reasoning',2000000),('grok-4-20-reasoning',2000000),('grok-4-3',1000000),('grok-4-5',500000),('grok-4-6',500000),('grok-4-7',500000),('grok-4-fast-non-reasoning',2000000),('grok-4-fast-reasoning',2000000),('grok-4.1',200000),('grok-4.2-beta',2000000),('grok-4.20-0309-non-reasoning',1000000),('grok-4.20-0309-reasoning',1000000),('grok-4.20-beta-0309-reasoning',2000000),('grok-4.20-multi-agent-0309',1000000),('grok-4.3',1000000),('grok-4.5',500000),('grok-4.6',500000),('grok-4.7',500000),('grok-build-0-1',256000),('grok-build-0.1',256000),('grok-code',256000),('grok-code-fast-1',256000),('grok-imagine-image',16000),('grok-imagine-image-2-0',64000),('grok-imagine-video',1024),('grok-imagine-video-1.5',1024),('grok-imagine-video-1.5-lite',1024),('grok/grok-4.3',1000000),('grok/grok-4.5',500000),('grok/grok-4.6',500000),('groq/allam-2-7b',4096),('groq/gpt-oss-120b',131072),('groq/gpt-oss-20b',131072),('groq/meta-llama/llama-prompt-guard-2-22m',512),('groq/meta-llama/llama-prompt-guard-2-86m',512),('groq/openai/gpt-oss-120b',131072),('groq/openai/gpt-oss-20b',131072),('groq/openai/gpt-oss-safeguard-20b',131072),('groq/qwen/qwen3.8-27b',131042),('gryphe/mythomax-l2-13b',8192),('gte-large-en-v1.5',8192),('happyhorse-1.1-i2v',0),('happyhorse-1.1-r2v',0),('happyhorse-1.1-t2v',0),('heabsy/cyberheabsy',1048576),('heabsy/qwen3.8-27b-uncensored-fast',524288),('hermes-2-pro-llama-3-8b',131072),('hermes-high',1048576),('hermes-low',1048576),('hermes-medium',1048576),('heygen/heygen-video-1',0),('hf:MiniMaxAI/MiniMax-M3',524288),('hf:Qwen/Qwen3.6-27B',262144),('hf:deepseek-ai/DeepSeek-V4.1-Flash',524288),('hf:deepseek-ai/DeepSeek-V4.1-Flash-1017',524288),('hf:moonshotai/Kimi-K2.7-Code',262144),('hf:moonshotai/Kimi-K3',524288),('hf:nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-NVFP4',262144),('hf:openai/gpt-oss-120b',131072),('hf:zai-org/GLM-4.7-Flash',196608),('hf:zai-org/GLM-5.2',524288),('hf:zai-org/GLM-5.3',524288),('hf:zai-org/GLM-5.3-Flash',524288),('holo2-30b-a3b',22016),('holo3-35b-a3b',65536),('holo3-35b-a3b:thinking',65536),('huihui-ai/DeepSeek-R1-Distill-Llama-70B-abliterated',16384),('huihui-ai/DeepSeek-R1-Distill-Qwen-32B-abliterated',16384),('huihui-ai/Llama-3.3-70B-Instruct-abliterated',32768),('huihui-ai/Qwen2.5-32B-Instruct-abliterated',32768),('hunyuan-2.0-instruct',131072),('hunyuan-2.0-thinking',131072),('hunyuan-t1',131072),('hunyuan-turbos',131072),('hy-mt2-plus',8192),('hy3',256000),('hy3-free',190000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('hy3-preview',256000),('hy3-preview-free',256000),('hy3:free',256000),('hy4',1048576),('hy4-preview',1024000),('ibm-granite/granite-4.2-8b',131072),('ibm/granite-4-h-small',131072),('iceman-contributor-free',262144),('ideogramai/ideogram',150),('ideogramai/ideogram-v2',150),('ideogramai/ideogram-v2a',150),('ideogramai/ideogram-v2a-turbo',150),('in.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('in.anthropic.claude-opus-5',1000000),('in.anthropic.claude-sonnet-5',1000000),('in.openai.gpt-5.6-luna',1050000),('in.openai.gpt-5.6-terra',1050000),('inception/mercury-2.5',260000),('inception/mercury-2.5-preview',260000),('inception/mercury-3',1000000),('inception/mercury-coder-small',32000),('inclusionAI/Ling-flash-2.0',131000),('inclusionai/ling-3.0-flash',262144),('inclusionai/ling-3.0-flash-fin',256000),('inclusionai/ling-3.0-flash-sante',256000),('inclusionai/ling-3.0-flash-vl',131072),('inclusionai/ling-3.0-flash:thinking',262144),('inclusionai/ling-3.1-flash',1000000),('inclusionai/ling-3.1-flash-1019',1000000),('inclusionai/ling-3.1-flash:free',262144),('inclusionai/ring-2.6-1t',262000),('infer/gpt-5.6-sol:official',271999),('infer/gpt-6-astra:official',271999),('inference.net/deepseek-v4.1-flash-1017',262144),('inference.net/deepseek-v4.1-flash-cyber',1040000),('inference.net/glm-5.3',1048576),('inference.net/glm-5.3-flash',1048576),('inference.net/minimax-m3.1-flash',1000000),('inflatebot/MN-12B-Mag-Mell-R1',16384),('infomaniak/mistralai/Ministral-3-14B-Instruct-2512',100000),('inkling',1048576),('inkling-256k',262144),('interfaze/interfaze-beta',1000000),('intfloat/e5-mistral-7b-instruct',4096),('intfloat/multilingual-e5-large-instruct',512),('jamba-large',256000),('jamba-mini',256000),('jp.amazon.nova-2-lite-v1:0',1000000),('jp.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('jp.anthropic.claude-haiku-5-5',1000000),('jp.anthropic.claude-opus-4-7',1000000),('jp.anthropic.claude-opus-4-8',1000000),('jp.anthropic.claude-opus-5',1000000),('jp.anthropic.claude-opus-5-5',1000000),('jp.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('jp.anthropic.claude-sonnet-4-6',1000000),('jp.anthropic.claude-sonnet-5',1000000),('k3',1048576),('k3-256k',262144),('k3.1-pro',1048576),('k3.1-pro-highspeed',1048576),('kat-coder-pro',256000),('kilo-auto/balanced',1000000),('kilo-auto/efficient',1000000),('kilo-auto/free',256000),('kilo-auto/frontier',1000000),('kilo-auto/small',262144),('kimi-for-coding',1048576),('kimi-for-coding-highspeed',262144),('kimi-k2',262144),('kimi-k2-0711',131072),('kimi-k2-0905',262144),('kimi-k2-0905-preview',262144),('kimi-k2-5',256000),('kimi-k2-6',262144),('kimi-k2-6:free',262144),('kimi-k2-7-code',262144),('kimi-k2-7-code-highspeed',262144),('kimi-k2-7-code:free',262144),('kimi-k2-instruct-fast',131072),('kimi-k2-thinking',262144),('kimi-k2-turbo-preview',256000),('kimi-k2.5',262144),('kimi-k2.5-free',262144),('kimi-k2.6',262144),('kimi-k2.6-fast',262144),('kimi-k2.6-nitro',200000),('kimi-k2.6@eu',256000),('kimi-k2.7-code',262144),('kimi-k2.7-code-fast',262128),('kimi-k2.7-code-flex',262128),('kimi-k2.7-code-highspeed',262144),('kimi-k2.7-code-nitro',200000),('kimi-k2.7-code@eu',262144),('kimi-k2.8-preview',1000000),('kimi-k3',1048576),('kimi-k3-1-pro',1000000),('kimi-k3-1-pro-highspeed',1000000),('kimi-k3-fast',1040384),('kimi-k3-fast-api',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('kimi-k3-flex',1048560),('kimi-k3.1-pro',1048576),('kimi-k3.1-pro-highspeed',1048576),('kimi-k3:fast',1048576),('kimi-k3@eu',1048576),('kimi-latest',256000),('kimi/kimi-k2.5',262144),('kimi/kimi-k2.6',262144),('kimi/kimi-k2.7-code',262144),('kimi/kimi-k3',1048576),('kling-v2-6',99999999),('klingai/kling-v2.5-turbo-i2v',0),('klingai/kling-v2.5-turbo-t2v',0),('klingai/kling-v2.6-i2v',0),('klingai/kling-v2.6-motion-control',0),('klingai/kling-v2.6-t2v',0),('klingai/kling-v3.0-i2v',0),('klingai/kling-v3.0-motion-control',0),('klingai/kling-v3.0-t2v',0),('kolibri-1',262144),('labs-devstral-small-2512',256000),('labs-leanstral-1-5-1',262144),('laguna-m.1',32768),('laguna-s-2.1',1048576),('laguna-s-2.1-free',256000),('laguna-xs.2',32768),('leanstral-1-5',262144),('leanstral-1-5@eu',262144),('leonardo-ai/lucid-origin',4096),('leonardo-ai/lucid-realism',4096),('lightonai/LightOnOCR-2-1B',32768),('lightonocr-3-0.8b',262144),('ling-2.6-1t',262144),('ling-2.6-flash',262144),('ling-2.6-flash-free',262100),('ling-3.0-flash',262144),('ling-3.0-flash-fin-free',262144),('ling-3.0-flash-free',262144),('ling-3.0-flash-vl',131072),('ling-3.0-tiny',262144),('ling-3.0-tiny-free',262144),('ling-3.1-flash-free',262144),('liquid.auto',10000000),('liquid/lfm-2.5-2.6b:free',65536),('ll-alpha-free',262144),('llama-3.1-8b-instant',131072),('llama-3.1-8b-instruct',16384),('llama-3.3-70b-instruct',131072),('llama-4-maverick',1000000),('llama-4-maverick-17b-128e-instruct-fp8',1000000),('llama-4-maverick-17b-instruct',1048576),('llama-4-scout',131072),('llama-4-scout-17b-instruct',131072),('llama-guard-4',131072),('llama-prompt-guard-2-22m',512),('llama-prompt-guard-2-86m',512),('llama3-3-70b',131072),('longcat-2.0',1000000),('longcat-2.0-free',1000000),('longcat-2.0:thinking',1000000),('longcat-2.5-preview-free',1000000),('lucidnova-rf1-100b',120000),('lucidquery-agi-01-frontier',300000),('lucidquery-agi-01-swift',300000),('lucidquery-nexus-coder',250000),('lumalabs/ray2',5000),('luminal/deepseek-v4.1-flash',1000000),('lyria-3-clip-preview',1048576),('lyria-3-pro-preview',1048576),('magibu-11b-v8',8192),('magistral-medium-latest',262144),('mai-code-1.1-flash',256000),('mancer/weaver',8000),('medgemma-4b',8192),('meganova-ai/manta-flash-1.0',16384),('meganova-ai/manta-mini-1.0',8192),('meganova-ai/manta-pro-1.0',65536),('meituan-longcat/LongCat-2.0',1049000),('meituan/longcat-2.0',1048756),('meituan/longcat-2.5',1048576),('meituan/longcat-2.5-preview',1000000),('meituan/longcat-flash-chat',131072),('meituan/longcat-flash-lite',256000),('mercury-2-5',260000),('mercury-2.5',260000),('mercury-3',1000000),('mercury-coder-small',32768),('mercury-edit-2',32000),('meta-contributor/muse-spark-1.2-contributor',1048576),('meta-contributor/muse-spark-1.3-contributor',1048576),('meta-llama-3-1-8b-instruct',131072),('meta-llama-3_3-70b-instruct',131072),('meta-llama/Llama-3.1-8B-Instruct',131072),('meta-llama/Llama-3.2-90B-Vision-Instruct',16000),('meta-llama/Llama-3.3-70B-Instruct-Turbo',131072),('meta-llama/Llama-4-Maverick-17B-128E-Instruct-FP8',430000),('meta-llama/Llama-4-Scout-17B-16E-Instruct',327680),('meta-llama/Llama-Guard-4-12B',163840),('meta-llama/Meta-Llama-3.3-70B-Instruct',131072),('meta-llama/llama-3-3-70b-instruct',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('meta-llama/llama-3.1-70b-instruct',131072),('meta-llama/llama-3.1-8b-instruct',131072),('meta-llama/llama-3.2-1b-instruct',60000),('meta-llama/llama-3.2-3b-instruct',131072),('meta-llama/llama-3.3-70b-instruct',131072),('meta-llama/llama-4-maverick',524288),('meta-llama/llama-4-maverick-17b-128e-instruct-fp8',1048576),('meta-llama/llama-4-scout',327680),('meta-llama/llama-4-scout-17b-16e-instruct',131072),('meta-llama/llama-guard-4-12b',163840),('meta-llama/llama-prompt-guard-2-22m',512),('meta-llama/llama-prompt-guard-2-86m',512),('meta-models/Muse-Spark-Open-816B-A42B',1048576),('meta-models/muse-spark-open',1048576),('meta.llama-4-maverick-17b-128e-instruct-fp8',512000),('meta.llama-4-scout-17b-16e-instruct',192000),('meta.llama4-maverick-17b-instruct-v1:0',1000000),('meta.llama4-scout-17b-instruct-v1:0',10000000),('meta/llama-3.2-1b-instruct',16000),('meta/llama-3.2-3b-instruct',16000),('meta/llama-3.3-70b-instruct',131072),('meta/llama-4-maverick-17b-128e-instruct-maas',524288),('meta/llama-4-scout-17b-16e-instruct-maas',1310720),('meta/llama-guard-4-12b',163840),('meta/muse-glimmer-30b',131072),('meta/muse-image-1.0',0),('meta/muse-spark-1.1',1048576),('meta/muse-spark-1.2',1048576),('meta/muse-spark-1.2-contributor',1048576),('meta/muse-spark-1.3',1048576),('meta/muse-spark-1.3-contributor',1048576),('meta/muse-spark-open',1048576),('meta/muse-wonder',1048576),('meta/muse-wonder-1.0',1048576),('microsoft/gpt-4',8191),('microsoft/mai-image-2.6',0),('microsoft/mai-image-2.6-flash',0),('microsoft/mai-transcribe-2',0),('microsoft/mai-transcribe-2-streaming',0),('microsoft/mai-voice-2',0),('microsoft/mai-voice-2-flash',0),('microsoft/mai-voice-2.1',0),('microsoft/mai-voice-2.1-flash',0),('microsoft/o3-mini',200000),('microsoft/phi-4',16384),('microsoft/wizardlm-2-8x22b',65535),('mimo-v2-5',1048576),('mimo-v2-5-pro',1048576),('mimo-v2-5:free',1048576),('mimo-v2-6-flash',1048576),('mimo-v2-6-pro',1048576),('mimo-v2-6-pro-ultraspeed',1048576),('mimo-v2-flash',256000),('mimo-v2-flash-free',262144),('mimo-v2-omni-free',262144),('mimo-v2-pro',1048576),('mimo-v2-pro-free',1048576),('mimo-v2.5',1000000),('mimo-v2.5-free',200000),('mimo-v2.5-pro',1048576),('mimo-v2.5-pro-ultraspeed',1048576),('mimo-v2.5-tts',8192),('mimo-v2.5-tts-voiceclone',8192),('mimo-v2.5-tts-voicedesign',8192),('mimo-v2.6-flash',1048576),('mimo-v2.6-flash-free',200000),('mimo-v2.6-flash-rl',1048576),('mimo-v2.6-pro',1048576),('mimo-v2.6-pro-flex',1048560),('mimo-v2.6-pro-rl',1048576),('mimo-v2.6-pro-ultraspeed',1048576),('mimo-v25',1000000),('mimo/mimo-v2.5',1000000),('mimo/mimo-v2.5-pro',1000000),('mindai/macaron-v1-tall',262144),('mindai/macaron-v1-venti',1048576),('mini_lm_l12_v2',128),('minicpm-v-4.5',32000),('minimax-latest',1000000),('minimax-m2',196608),('minimax-m2-5',192000),('minimax-m2-7',204800),('minimax-m2-7-highspeed',204800),('minimax-m2.1',204800),('minimax-m2.1-free',204800),('minimax-m2.1-lightning',196608),('minimax-m2.5',204800),('minimax-m2.5-free',204800),('minimax-m2.5-highspeed',204800),('minimax-m2.7',204800),('minimax-m2.7-highspeed',204800),('minimax-m2.7:free',204800),('minimax-m25',198000),('minimax-m27',198000),('minimax-m3',1000000),('minimax-m3-1-flash',1048576),('minimax-m3-free',200000),('minimax-m3-preview',524288),('minimax-m3.1-flash',1000000),('minimax-m3.1-flash-free',1000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('minimax-m3.1-flash@eu',1048576),('minimax-m3:fast',1048576),('minimax-m3@eu',1048576),('minimax-text-01',1000000),('minimax.minimax-m2',204608),('minimax.minimax-m2.1',196608),('minimax.minimax-m2.5',196608),('minimax/MiniMax-M2',204800),('minimax/MiniMax-M2.1',204800),('minimax/MiniMax-M2.5',204800),('minimax/MiniMax-M2.7',204800),('minimax/MiniMax-M2.7-highspeed',204800),('minimax/MiniMax-M3',524288),('minimax/MiniMax-M3.1-Flash',1048576),('minimax/m2-her',65536),('minimax/m3.1-flash',1000000),('minimax/minimax-01',1000192),('minimax/minimax-h3',0),('minimax/minimax-h3-max',0),('minimax/minimax-latest',512000),('minimax/minimax-m1',1000000),('minimax/minimax-m2',204800),('minimax/minimax-m2-her',65536),('minimax/minimax-m2.1',204800),('minimax/minimax-m2.1-lightning',196608),('minimax/minimax-m2.5',204800),('minimax/minimax-m2.5-highspeed',204800),('minimax/minimax-m2.5-lightning',204800),('minimax/minimax-m2.7',204800),('minimax/minimax-m2.7-highspeed',204800),('minimax/minimax-m2.7-turbo',204800),('minimax/minimax-m3',1048576),('minimax/minimax-m3.1-flash',1048576),('minimax/minimax-m3:thinking',512000),('minimax/minimax-text-01',1000000),('minimaxai/chat-completion/models/MiniMax-M2_5-high-throughput',204800),('minimaxai/minimax-m1-80k',1000000),('minimaxai/minimax-m3',1048576),('minimaxai/minimax-m3.1-flash',262144),('ministral-14b-2512',262144),('ministral-3b-2512',131072),('ministral-3b-latest',131072),('ministral-8b-2512',262144),('ministral-8b-latest',262144),('mistral-3-14B',262144),('mistral-7b-instruct-v0.2',32000),('mistral-code-agent-latest',262144),('mistral-code-latest',256000),('mistral-embed',8000),('mistral-large-2402',32000),('mistral-large-2512',262144),('mistral-large-3:675b',262144),('mistral-large-4',524288),('mistral-large-4-0',1000000),('mistral-large-4-0-8',1048576),('mistral-large-4@eu',524288),('mistral-large:free',262144),('mistral-medium-2508',262144),('mistral-medium-2604',262144),('mistral-medium-3',131072),('mistral-medium-3-5',262144),('mistral-medium-3-5:free',262144),('mistral-medium-3-5@eu',262144),('mistral-medium-3.5',256000),('mistral-medium-3.5-128b',262144),('mistral-medium-latest',131072),('mistral-medium-latest@eu',131072),('mistral-nemo-instruct-2407',118000),('mistral-small-2603',262144),('mistral-small-2603@eu',256000),('mistral-small-3-2-24b-instruct',256000),('mistral-small-3.2-24b-instruct-2506',131072),('mistral-small-4',262144),('mistral-small-4-119b',256000),('mistral-small-latest',262144),('mistral.devstral-2-123b',262144),('mistral.ministral-3-3b-instruct',256000),('mistral.mistral-large-3-675b-instruct',262144),('mistral.voxtral-mini-3b-2507',32768),('mistral.voxtral-small-24b-2507',32768),('mistral/codestral-2508',256000),('mistral/codestral-2508@eu',256000),('mistral/codestral-embed',8192),('mistral/codestral-latest',256000),('mistral/codestral-latest@eu',256000),('mistral/devstral-2512',262144),('mistral/devstral-2512@eu',262144),('mistral/devstral-medium-latest',262144),('mistral/devstral-medium-latest@eu',262144),('mistral/glm-5.3',1048576),('mistral/magistral-medium-latest',262144),('mistral/magistral-medium-latest@eu',262144),('mistral/ministral-14b',262144),('mistral/ministral-14b-2512',262144),('mistral/ministral-14b-2512@eu',262144),('mistral/ministral-3b',131072),('mistral/ministral-3b-2512',131072),('mistral/ministral-3b-2512@eu',131072),('mistral/ministral-8b',262144),('mistral/ministral-8b-2512',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('mistral/ministral-8b-2512@eu',262144),('mistral/mistral-embed',8000),('mistral/mistral-large-2407',131072),('mistral/mistral-large-2407@eu',131072),('mistral/mistral-large-2512',262144),('mistral/mistral-large-2512@eu',262144),('mistral/mistral-large-3',262144),('mistral/mistral-large-4',1000000),('mistral/mistral-large-4@eu',524288),('mistral/mistral-large-latest@eu',262144),('mistral/mistral-medium-2505',131072),('mistral/mistral-medium-2505@eu',131072),('mistral/mistral-medium-2604',262144),('mistral/mistral-medium-2604@eu',262144),('mistral/mistral-medium-3',262144),('mistral/mistral-medium-3-5',262144),('mistral/mistral-medium-3-5@eu',262144),('mistral/mistral-medium-3.5',262144),('mistral/mistral-medium-3@eu',262144),('mistral/mistral-medium-latest',262144),('mistral/mistral-medium-latest@eu',262144),('mistral/mistral-nemo',131072),('mistral/mistral-nemo-12b-instruct',16000),('mistral/mistral-small',262144),('mistral/mistral-small-2603',262144),('mistral/mistral-small-2603@eu',262144),('mistral/mistral-small-latest',262144),('mistral/mistral-small-latest@eu',262144),('mistral/voxtral-mini-transcribe-3',0),('mistral/voxtral-mini-tts-3',0),('mistral/voxtral-small-latest',32768),('mistral/voxtral-small-latest@eu',32768),('mistral/voxtral-small-transcribe-3',0),('mistral/zai-glm-5-2',1000000),('mistral/zai-glm-5-3',1000000),('mistral4-119b',262144),('mistralai--mistral-medium',262144),('mistralai/Ministral-3-14B-Instruct-2512',100000),('mistralai/Mistral-Medium-3.5-128B',262144),('mistralai/Mistral-Small-24B-Instruct-2501',32768),('mistralai/Mistral-Small-3.2-24B-Instruct-2506',32000),('mistralai/Mistral-Small-4-119B-2603',256000),('mistralai/Voxtral-Small-24B-2507',32000),('mistralai/codestral-2508',256000),('mistralai/completion/models/Ministral-3-14B-Reasoning-2512',262144),('mistralai/completion/models/Ministral-3-3B-Reasoning-2512',262144),('mistralai/devstral-2-123b-instruct-2512',262144),('mistralai/devstral-2512',262144),('mistralai/devstral-small-2505',32768),('mistralai/magistral-small-2506',32768),('mistralai/ministral-14b-2512',262144),('mistralai/ministral-14b-instruct-2512',262144),('mistralai/ministral-3b-2512',131072),('mistralai/ministral-8b-2512',262144),('mistralai/mistral-7b-instruct-v0.3',65536),('mistralai/mistral-large-2407',131072),('mistralai/mistral-large-2512',262144),('mistralai/mistral-large-4',524288),('mistralai/mistral-large-4-0',1048576),('mistralai/mistral-medium-3',131072),('mistralai/mistral-medium-3-5',262144),('mistralai/mistral-medium-3-instruct',131072),('mistralai/mistral-medium-3.1',131072),('mistralai/mistral-medium-3.5',256000),('mistralai/mistral-medium-3.5:thinking',256000),('mistralai/mistral-nemo',131072),('mistralai/mistral-nemo-instruct-2407',16384),('mistralai/mistral-saba',32768),('mistralai/mistral-small-24b-instruct-2501',32768),('mistralai/mistral-small-2603',262144),('mistralai/mistral-small-3-1-24b-instruct-2503',131072),('mistralai/mistral-small-3.2-24b-instruct',256000),('mistralai/mistral-small-4-119b-2603',262144),('mistralai/mistral-small-4-119b-2603:thinking',262144),('mistralai/mixtral-8x22b-instruct',65536),('mistralai/mixtral-8x22b-instruct-v0.1',65536),('mistralai/voxtral-small-24b-2507',32768),('mixedbread/toast-1',131000),('mixtral-8x7B-instruct-v0.1',32000),('mlabonne/NeuralDaredevil-8B-abliterated',8192),('model-router',200000),('moondream/moondream3-preview',32000),('moondream/moondream3.1-9b-a2b',32000),('moonshot-ai/kimi-k2.7-code',262144),('moonshot-ai/kimi-k3',1048576),('moonshot-kimi-k2-instruct',131072),('moonshot.kimi-k2-thinking',262144),('moonshot/kimi-k2.5',262144),('moonshot/kimi-k2.6',262144),('moonshot/kimi-k2.7-code',262144),('moonshot/kimi-k2.7-code-highspeed',262144),('moonshot/kimi-k3',1048576),('moonshot/kimi-k3.1-pro',1048576),('moonshot/kimi-k3.1-pro-highspeed',1048576),('moonshotai.kimi-k2.5',262144),('moonshotai/Kimi-K2-Instruct',131072),('moonshotai/Kimi-K2-Instruct-0905',32768),('moonshotai/Kimi-K2-Thinking',32768),('moonshotai/Kimi-K2.5',262000),('moonshotai/Kimi-K2.6',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('moonshotai/Kimi-K2.6-TEE',262144),('moonshotai/Kimi-K2.6:peft:131072',131072),('moonshotai/Kimi-K2.7-Code',262144),('moonshotai/Kimi-K2.7-Code-Highspeed',262000),('moonshotai/Kimi-K3',1048576),('moonshotai/Kimi-K3-Fast',1000000),('moonshotai/Kimi-K3-TEE',1048576),('moonshotai/Kimi-K3.1-Pro',1000000),('moonshotai/chat-completion/models/Kimi-K2_6',262144),('moonshotai/kimi-k2',131072),('moonshotai/kimi-k2-0905',262144),('moonshotai/kimi-k2-instruct',131072),('moonshotai/kimi-k2-thinking',262144),('moonshotai/kimi-k2-thinking-maas',262144),('moonshotai/kimi-k2.5',262144),('moonshotai/kimi-k2.5:thinking',262144),('moonshotai/kimi-k2.6',262144),('moonshotai/kimi-k2.6:thinking',262144),('moonshotai/kimi-k2.7-code',262144),('moonshotai/kimi-k2.7-code-highspeed',262144),('moonshotai/kimi-k3',1048576),('moonshotai/kimi-k3-fast',1000000),('moonshotai/kimi-k3.1-pro',1048576),('moonshotai/kimi-k3.1-pro-highspeed',1048576),('moonshotai/kimi-latest',1048576),('morph-dsv41flash',1048576),('morph-dsv41flash-1017',1048576),('morph-dsv4flash',1048576),('morph-glm52-744b',1048576),('morph-glm53-744b',1048576),('morph-glm53flash',1048576),('morph-kimik3',1048576),('morph-kimik3-fast',1048576),('morph-v3-fast',262144),('morph-v3-large',262144),('morph/morph-v3-fast',262144),('morph/morph-v3-large',262144),('motif-technologies/motif-3',262144),('multi-qa-mpnet-base-dot-v1',512),('muse-glimmer-30b',131072),('muse-glimmer-30b-tr',131072),('muse-spark-1-1',1048576),('muse-spark-1-2',1048576),('muse-spark-1-3',1048576),('muse-spark-1.1',1048576),('muse-spark-1.2',1048576),('muse-spark-1.2-contributor',1048576),('muse-spark-1.2-contributor-free',1048576),('muse-spark-1.3',1048576),('muse-spark-1.3-contributor',1048576),('muse-spark-1.3-contributor-free',1048576),('muse-spark-open',1048576),('muse-wonder',1048576),('muse-wonder-1.0',1048576),('nano-banana-2',131072),('nano-banana-2-lite',65536),('nano-banana-pro',65536),('nano-gpt-help',6000),('nanogpt/coding-router',1000000),('nanogpt/coding-router:high',1000000),('nanogpt/coding-router:low',1000000),('nanogpt/coding-router:max',1000000),('nanogpt/coding-router:medium',1000000),('nebius/Qwen/Qwen3-235B-A22B-Instruct-2507',262144),('nebius/Qwen/Qwen3-30B-A3B-Instruct-2507',262144),('nebius/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('nebius/deepseek-ai/DeepSeek-V4-Pro-0813',1048576),('nebius/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('nebius/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('nebius/google/gemma-3-27b-it',110000),('nebius/meta-models/muse-spark-open',1048576),('nebius/minimax-m3.1-flash',1048576),('nebius/nvidia/Nemotron-3-Ultra-550b-a55b',1048576),('nebius/nvidia/nemotron-3-super-120b-a12b',262144),('nebius/openai/gpt-oss-120b',131072),('nemotron-3-nano-30b-a3b',262144),('nemotron-3-nano-omni',65536),('nemotron-3-nano-omni-30b-a3b-reasoning',262144),('nemotron-3-nano-omni-30b-a3b-reasoning-free',256000),('nemotron-3-nano-omni@eu',300000),('nemotron-3-nano:30b',1048576),('nemotron-3-super',262144),('nemotron-3-super-120b-a12b',262144),('nemotron-3-super-120b-a12b-free',262144),('nemotron-3-super-120b-a12b:free',262144),('nemotron-3-super-free',204800),('nemotron-3-ultra',262144),('nemotron-3-ultra-550b',1048576),('nemotron-3-ultra-550b-a55b',1000000),('nemotron-3-ultra-550b-a55b-free',1000000),('nemotron-3-ultra-550b-a55b:free',1000000),('nemotron-3-ultra-free',1000000),('nemotron-3-ultra-nvfp4',262144),('nemotron-3.5-content-safety',131072),('nemotron-3.5-lightning-30b-a3b',1048576),('nemotron-3.5-lightning-free',262144),('nemotron-3.5-super-vl',1048576),('nemotron-3.5-super-vl-free',1048576),('nemotron-lightning-3.5-30b-a3b',262144),('nemotron3-super',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('neosmith.intelligent-basic',1000000),('neosmith.intelligent-maestro',1000000),('neosmith.intelligent-pro',1000000),('neosmith.neolite',512000),('nex-agi/Nex-N2-Pro',262144),('nex-agi/nex-n2.5-mini',262144),('nex-agi/nex-n2.5-pro',262144),('nomic-embed-text',8192),('north-mini-code-1-0',256000),('north-mini-code-free',256000),('north-small-translate-09-2026',32768),('nothingiisreal/L3.1-70B-Celeste-V0.1-BF16',32768),('nousresearch/hermes-2-pro-llama-3-8b',8192),('nousresearch/hermes-3-llama-3.1-405b',131072),('nousresearch/hermes-3-llama-3.1-70b',131072),('nousresearch/hermes-4-405b',131072),('nova-2-lite',1000000),('nova-2-lite-v1',1000000),('nova-2-pro-v1',1000000),('nova-lite-v1',300000),('nova-pro-v1',300000),('novita/deepseek-v4-flash',1050000),('novita/deepseek-v4.1-flash',1048576),('novita/deepseek-v4.1-flash-1017',1048576),('novita/gemma-4-26b-a4b-it',262144),('novita/gemma-4-31b-it',262144),('novita/glm-4.5v',65536),('novita/glm-4.6',204800),('novita/glm-4.6v',131072),('novita/glm-4.7',204800),('novita/glm-4.7-flash',200000),('novita/glm-4.7-n',205000),('novita/glm-5',202800),('novita/glm-5.1',204800),('novita/glm-5.2',1048576),('novita/glm-5.3',1048576),('novita/glm-5.3-flash',1048576),('novita/hy3',262144),('novita/kimi-k2',131072),('novita/kimi-k2-thinking',256000),('novita/kimi-k2.6',262144),('novita/kimi-k2.7-code',262144),('novita/kimi-k3',1048576),('novita/ling-3.0-flash',262144),('novita/llama-3.3-70b-instruct',131072),('novita/llama-4-maverick-17b-instruct',1048576),('novita/llama-4-scout-17b-instruct',131072),('novita/minimax-m2.1',205000),('novita/minimax-m2.5',204800),('novita/minimax-m2.7',204800),('novita/minimax-m3.1-flash',1000000),('novita/qwen3-vl-30b-a3b-instruct',131072),('novita/qwen3.5-122b-a10b',262144),('novita/qwen3.6-35b-a3b',262144),('novita/qwen3.7-max',1000000),('novita/qwen3.8-2.4t-a95b',1000000),('novita/qwen3.8-27b',1000000),('novita/qwen3.8-flash',1000000),('novita/qwen3.8-max',1000000),('novita/qwen35-397b-a17b',262144),('novita/step-3.7-flash',262144),('nvidia--llama-3.2-nv-embedqa-1b',8192),('nvidia--llama-nemotron-embed-1b',8192),('nvidia-nemotron-3-5-super-vl-120b-a12b',262144),('nvidia-nemotron-3-super-120b-a12b',262144),('nvidia-nemotron-3-ultra',262144),('nvidia-nemotron-3-ultra-550b-a55b',256000),('nvidia.nemotron-nano-12b-v2',131072),('nvidia.nemotron-nano-3-30b',262144),('nvidia.nemotron-nano-9b-v2',131072),('nvidia.nemotron-super-3-120b',262144),('nvidia/GLM-5.3-Flash-NVFP4',1000000),('nvidia/Llama-3.1-Nemotron-70B-Instruct-HF',16384),('nvidia/Llama-3.3-Nemotron-Super-49B-v1.5',131072),('nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B',262144),('nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B-BF16',65536),('nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B-FP8',1000000),('nvidia/NVIDIA-Nemotron-3-Super-120B-A12B',262144),('nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-BF16',65536),('nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B',262144),('nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B-BF16',65536),('nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B',262144),('nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16',65536),('nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3.5-Super-VL',262144),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B',1048576),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16',65536),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16:peft:262144',262144),('nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4',262144),('nvidia/Nemotron-3-Nano-30B-A3B',262144),('nvidia/Nemotron-3-Nano-Omni-30B-A3B-Reasoning',262144),('nvidia/Nemotron-3-Nano-Omni-Reasoning-30B-A3B',256000),('nvidia/Nemotron-3-Ultra-550b-a55b',1048576),('nvidia/Nemotron-3.5-Super-VL',1048576),('nvidia/Nemotron-3_5-Lightning',1048576),('nvidia/Qwen3.8-27B-NVFP4',262144),('nvidia/active-speaker-detection',0),('nvidia/cosmos-reason2-8b',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('nvidia/cosmos-transfer2_5-2b',0),('nvidia/llama-nemotron-embed-vl-1b-v2',8192),('nvidia/llama-nemotron-rerank-vl-1b-v2',10240),('nvidia/magpie-tts-zeroshot',0),('nvidia/nemotron-3-nano-30b-a3b',262144),('nvidia/nemotron-3-nano-omni-30b-a3b-reasoning',256000),('nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free',256000),('nvidia/nemotron-3-super-120b-a12b',1048576),('nvidia/nemotron-3-super-120b-a12b:thinking',262144),('nvidia/nemotron-3-ultra-550b-a55b',262144),('nvidia/nemotron-3-ultra-550b-a55b:free',1000000),('nvidia/nemotron-3-ultra-550b-a55b:thinking',1000000),('nvidia/nemotron-3.5-content-safety',131072),('nvidia/nemotron-3.5-lightning',262144),('nvidia/nemotron-3.5-lightning-30b-a3b',1000000),('nvidia/nemotron-3.5-lightning-free',1000000),('nvidia/nemotron-3.5-lightning:free',1000000),('nvidia/nemotron-3.5-lightning:thinking',1000000),('nvidia/nemotron-3.5-super-vl',1048576),('nvidia/nemotron-3.5-super-vl-120b-a12b',1048576),('nvidia/nemotron-3.5-super-vl:free',1000000),('nvidia/nemotron-nano-12b-v2-vl',131072),('nvidia/nemotron-nano-9b-v2',131072),('nvidia/studiovoice',0),('nvidia/synthetic-video-detector',0),('nvidia/usdvalidate',0),('o1',200000),('o1-pro',200000),('o3',200000),('o3-mini',200000),('o3-pro',200000),('o4-mini',200000),('o4-mini@eu',200000),('olafangensan-glm-4.7-flash-heretic',200000),('openai-gpt-4.1',1047576),('openai-gpt-5',400000),('openai-gpt-5-mini',400000),('openai-gpt-5-nano',400000),('openai-gpt-5.1',272000),('openai-gpt-5.2',400000),('openai-gpt-5.2-pro',400000),('openai-gpt-5.3-codex',400000),('openai-gpt-5.4',400000),('openai-gpt-5.4-mini',400000),('openai-gpt-5.4-nano',400000),('openai-gpt-5.4-pro',1050000),('openai-gpt-5.5',1000000),('openai-gpt-5.6-luna',1050000),('openai-gpt-5.6-sol',1050000),('openai-gpt-5.6-terra',1050000),('openai-gpt-52',256000),('openai-gpt-53-codex',400000),('openai-gpt-54',1000000),('openai-gpt-54-mini',400000),('openai-gpt-54-pro',1000000),('openai-gpt-55',1000000),('openai-gpt-55-pro',1000000),('openai-gpt-56-luna',1000000),('openai-gpt-56-luna-pro',1000000),('openai-gpt-56-sol',1000000),('openai-gpt-56-sol-pro',1000000),('openai-gpt-56-terra',1000000),('openai-gpt-56-terra-pro',1000000),('openai-gpt-6-1-sol',1050000),('openai-gpt-6-astra',1050000),('openai-gpt-6-astra-pro',1050000),('openai-gpt-6-luna',1050000),('openai-gpt-6-sol',1050000),('openai-gpt-6.1-terra',1050000),('openai-gpt-61-sol',1050000),('openai-gpt-61-sol-ultrafast',1050000),('openai-gpt-61-terra',1050000),('openai-gpt-image-1',0),('openai-gpt-image-1.5',0),('openai-gpt-image-2',0),('openai-o1',200000),('openai-o3',200000),('openai-o3-mini',200000),('openai.gpt-5.4',1000000),('openai.gpt-5.5',1000000),('openai.gpt-5.6-luna',1050000),('openai.gpt-5.6-sol',1050000),('openai.gpt-5.6-terra',1050000),('openai.gpt-6-astra',1050000),('openai.gpt-6-luna',1050000),('openai.gpt-6-sol',1050000),('openai.gpt-6.1-sol',1050000),('openai.gpt-6.1-terra',1050000),('openai.gpt-oss-120b',131072),('openai.gpt-oss-120b-1:0',131072),('openai.gpt-oss-20b',131072),('openai.gpt-oss-20b-1:0',131072),('openai/chat-completion/models/gpt-oss-120b-high-throughput',131072),('openai/chat-completion/models/gpt-oss-20b',131072),('openai/chat-latest',400000),('openai/dall-e-3',800),('openai/gpt-3.5-turbo',16385),('openai/gpt-3.5-turbo-0613',4095),('openai/gpt-3.5-turbo-16k',16385),('openai/gpt-3.5-turbo-instruct',3500)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('openai/gpt-3.5-turbo-raw',4524),('openai/gpt-4',8191),('openai/gpt-4.1',1047576),('openai/gpt-4.1-fast',1047576),('openai/gpt-4.1-mini',1047576),('openai/gpt-4.1-mini-fast',1047576),('openai/gpt-4.1-nano',1047576),('openai/gpt-4o-mini-transcribe',16000),('openai/gpt-4o-transcribe',16000),('openai/gpt-5',400000),('openai/gpt-5-1',400000),('openai/gpt-5-2',400000),('openai/gpt-5-4',1050000),('openai/gpt-5-5',1050000),('openai/gpt-5-codex',400000),('openai/gpt-5-fast',400000),('openai/gpt-5-image',400000),('openai/gpt-5-image-mini',400000),('openai/gpt-5-mini',400000),('openai/gpt-5-mini-fast',400000),('openai/gpt-5-nano',400000),('openai/gpt-5-pro',400000),('openai/gpt-5-search-api',272000),('openai/gpt-5.1',400000),('openai/gpt-5.1-2025-11-13',400000),('openai/gpt-5.1-codex',400000),('openai/gpt-5.1-codex-max',400000),('openai/gpt-5.1-codex-mini',400000),('openai/gpt-5.1-thinking',400000),('openai/gpt-5.1-thinking-fast',400000),('openai/gpt-5.2',400000),('openai/gpt-5.2-codex',400000),('openai/gpt-5.2-fast',400000),('openai/gpt-5.2-pro',400000),('openai/gpt-5.3-codex',400000),('openai/gpt-5.3-codex-fast',400000),('openai/gpt-5.4',1050000),('openai/gpt-5.4-fast',1050000),('openai/gpt-5.4-image-2',272000),('openai/gpt-5.4-mini',400000),('openai/gpt-5.4-mini-fast',400000),('openai/gpt-5.4-nano',400000),('openai/gpt-5.4-pro',1050000),('openai/gpt-5.5',1050000),('openai/gpt-5.5-fast',1000000),('openai/gpt-5.5-pro',1050000),('openai/gpt-5.6-luna',1050000),('openai/gpt-5.6-luna-fast',1050000),('openai/gpt-5.6-luna-pro',1050000),('openai/gpt-5.6-sol',1050000),('openai/gpt-5.6-sol-fast',1050000),('openai/gpt-5.6-sol-pro',1050000),('openai/gpt-5.6-terra',1050000),('openai/gpt-5.6-terra-fast',1050000),('openai/gpt-5.6-terra-pro',1050000),('openai/gpt-6-astra',1050000),('openai/gpt-6-astra-fast',1050000),('openai/gpt-6-astra-pro',1050000),('openai/gpt-6-luna',1050000),('openai/gpt-6-luna-fast',1050000),('openai/gpt-6-luna-pro',1050000),('openai/gpt-6-sol',1050000),('openai/gpt-6-sol-fast',1050000),('openai/gpt-6-sol-pro',1050000),('openai/gpt-6.1-sol',1050000),('openai/gpt-6.1-sol-fast',1050000),('openai/gpt-6.1-sol-pro',1050000),('openai/gpt-6.1-terra',1050000),('openai/gpt-6.1-terra-fast',1050000),('openai/gpt-6.1-terra-pro',1050000),('openai/gpt-astra-latest',1050000),('openai/gpt-chat-latest',400000),('openai/gpt-image-1-mini',0),('openai/gpt-image-1.5',0),('openai/gpt-image-2.5-flare',0),('openai/gpt-image-2.5-sunburst',0),('openai/gpt-latest',1050000),('openai/gpt-live-1',0),('openai/gpt-live-transcribe',0),('openai/gpt-luna-latest',1050000),('openai/gpt-mini-latest',1050000),('openai/gpt-oss-120b',131072),('openai/gpt-oss-120b-maas',131072),('openai/gpt-oss-120b:peft:131072',131072),('openai/gpt-oss-20b',131072),('openai/gpt-oss-20b-maas',131072),('openai/gpt-oss-safeguard-20b',131072),('openai/gpt-pro-latest',1050000),('openai/gpt-realtime-1.5',32000),('openai/gpt-realtime-mini',32000),('openai/gpt-realtime-whisper',16000),('openai/gpt-sol-latest',1050000),('openai/gpt-terra-latest',1050000),('openai/gpt-transcribe',0),('openai/o1',200000),('openai/o1-pro',200000),('openai/o3',200000),('openai/o3-deep-research',200000),('openai/o3-fast',200000),('openai/o3-mini',200000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('openai/o3-mini-high',200000),('openai/o3-mini-low',200000),('openai/o3-pro',200000),('openai/o3-pro-2025-06-10',200000),('openai/o4-mini',200000),('openai/o4-mini-deep-research',200000),('openai/sora-2',0),('openai/sora-2-pro',0),('openai/text-embedding-3-large',8192),('openai/text-embedding-3-small',8192),('openai/text-embedding-ada-002',8192),('openai/tts-1',0),('openai/tts-1-hd',0),('openai/whisper-1',0),('openai/whisper-large-v3',448),('openai/whisper-large-v3-turbo',448),('openrouter/auto',2000000),('openrouter/free',200000),('openrouter/fusion',1000000),('openrouter/pareto-code',2000000),('orca/orcacyber-minimax-m3.1-flash',261632),('orca/orcacyber-qwen3.8-flash-next',261632),('orca/orcacyber-zero-1.5',999488),('orcarouter/free',65536),('orcarouter/fusion',1000000),('orcarouter/fusion-flash',200000),('orcarouter/fusion-mini',1000000),('ornith-ai/Ornith-1.5-35B-A3B',262144),('ornith-ai/ornith-1.5-122b',262144),('ornith-ai/ornith-1.5-35b-a3b',262144),('ornith-ai/ornith-1.5-35b-a3b:thinking',262144),('osmosis/osmosis-structure-0.6b',4000),('ovhcloud/gpt-oss-120b',131072),('ovhcloud/gpt-oss-20b',131072),('paddlepaddle/paddleocr-vl',16384),('pamanseau/OpenReasoning-Nemotron-32B',32768),('particle-ai/particle-1',1048576),('particle/particle-1',1048576),('perceptron/perceptron-mk1',32768),('perceptron/perceptron-mk1.5',36864),('perplexity/deepseek-v4-pro-0813',1000000),('perplexity/glm-5.3',1000000),('perplexity/glm-5.3-flash',1000000),('perplexity/kimi-k3',1048576),('perplexity/nemotron-3.5-super-120b-a12b',1048576),('perplexity/pplx-embed-v1-0.6b',32000),('perplexity/pplx-embed-v1-4b',32000),('perplexity/sonar',127072),('perplexity/sonar-pro',200000),('perplexity/sonar-pro-search',200000),('perplexityai/sonar',127072),('perplexityai/sonar-pro',200000),('phi-4-reasoning',32000),('phi-4-reasoning-plus',32000),('poetools/claude-code',0),('pokee-isaac',250000),('poolside/laguna-m.1',262144),('poolside/laguna-s-2.1',1000000),('poolside/laguna-xs-2.1',262144),('pqhaz/DeepSeek-V4.1-Flash-1017-heretic',512000),('pqhaz/DeepSeek-V4.1-Flash-1017-heretic:thinking',512000),('prism',1000000),('prism-core',1000000),('prism-ml/ternary-bonsai-2-27b',262144),('prism-ml/ternary-bonsai-2-9b',262144),('public/deepseek-r1',131072),('public/deepseek-v3',131072),('public/minimax-m25',204800),('publicai/apertus-70b-instruct',65536),('publicai/apertus-8b-instruct',65536),('pulse-alpha-free',1048576),('quartz/gemini-3.1-pro-preview',1048576),('quiverai/arrow-2',131072),('quiverai/arrow-2-telos',131072),('qvq-max',131072),('qwen-3-6-plus',1000000),('qwen-3-7-max',1000000),('qwen-3-7-plus',1000000),('qwen-3-8-2-4t-a95b',262144),('qwen-3-8-27b',262144),('qwen-3-8-flash',1000000),('qwen-3-8-max',1000000),('qwen-3.6-plus',1000000),('qwen-3.8-27b',262128),('qwen-3.8-27b-flex',262128),('qwen-deep-research',1000000),('qwen-doc-turbo',131072),('qwen-flash',1000000),('qwen-image',8192),('qwen-image-2.0',8192),('qwen-image-2.0-pro',8192),('qwen-image-2.1',8192),('qwen-long',10000000),('qwen-math-plus',4096),('qwen-math-turbo',4096),('qwen-max',32768),('qwen-mt-plus',16384),('qwen-mt-turbo',16384),('qwen-omni-turbo',32768),('qwen-omni-turbo-realtime',32768)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('qwen-plus',131072),('qwen-plus-character',32768),('qwen-plus-character-ja',8192),('qwen-plus-latest',1000000),('qwen-turbo',1000000),('qwen-vl-max',131072),('qwen-vl-ocr',34096),('qwen-vl-plus',131072),('qwen.qwen3-235b-a22b-2507-v1:0',262144),('qwen.qwen3-32b-v1:0',32768),('qwen.qwen3-coder-30b-a3b-v1:0',262144),('qwen.qwen3-coder-480b-a35b-v1:0',131072),('qwen.qwen3-coder-next',262144),('qwen.qwen3-next-80b-a3b',262144),('qwen.qwen3-vl-235b-a22b',262144),('qwen/deepseek-v4-flash-0731',1000000),('qwen/deepseek-v4-pro-0813',1000000),('qwen/deepseek-v4.1-flash',1000000),('qwen/deepseek-v4.1-flash-1017',1000000),('qwen/qwen-2.5-72b-instruct',32768),('qwen/qwen-2.5-7b-instruct',32768),('qwen/qwen-2.5-7b-vision-instruct',125000),('qwen/qwen-2.5-coder-32b-instruct',32768),('qwen/qwen-flash',1000000),('qwen/qwen-image',0),('qwen/qwen-image-edit',0),('qwen/qwen-max',32768),('qwen/qwen-mt-plus',4096),('qwen/qwen-plus',1000000),('qwen/qwen2.5-coder-32b-instruct',32000),('qwen/qwen3-14b',40960),('qwen/qwen3-235b-a22b',131072),('qwen/qwen3-235b-a22b-2507',262144),('qwen/qwen3-235b-a22b-fp8',40960),('qwen/qwen3-235b-a22b-instruct-2507',131072),('qwen/qwen3-235b-a22b-instruct-2507-maas',262144),('qwen/qwen3-30b-a3b',40960),('qwen/qwen3-30b-a3b-2507',262144),('qwen/qwen3-30b-a3b-fp8',40960),('qwen/qwen3-30b-a3b-instruct-2507',262144),('qwen/qwen3-32b',131072),('qwen/qwen3-32b-fp8',40960),('qwen/qwen3-8b',41000),('qwen/qwen3-coder',262144),('qwen/qwen3-coder-30b',262144),('qwen/qwen3-coder-30b-a3b-instruct',262144),('qwen/qwen3-coder-480b-a35b-instruct',131072),('qwen/qwen3-coder-flash',1000000),('qwen/qwen3-coder-next',262144),('qwen/qwen3-coder-plus',1000000),('qwen/qwen3-embedding-4b',32000),('qwen/qwen3-embedding-8b',32768),('qwen/qwen3-max',256000),('qwen/qwen3-max-preview',256000),('qwen/qwen3-next-80b-a3b-instruct',262144),('qwen/qwen3-next-80b-a3b-thinking',131072),('qwen/qwen3-omni-30b-a3b-thinking',65536),('qwen/qwen3-reranker-8b',32768),('qwen/qwen3-vl-235b-a22b-instruct',262144),('qwen/qwen3-vl-235b-a22b-thinking',131072),('qwen/qwen3-vl-30b-a3b-instruct',262144),('qwen/qwen3-vl-30b-a3b-thinking',262144),('qwen/qwen3-vl-8b-instruct',262144),('qwen/qwen3-vl-flash',262144),('qwen/qwen3-vl-plus',262144),('qwen/qwen3.5-122b-a10b',262144),('qwen/qwen3.5-122b-a10b:thinking',131072),('qwen/qwen3.5-27b',262144),('qwen/qwen3.5-27b:thinking',260096),('qwen/qwen3.5-35b-a3b',262144),('qwen/qwen3.5-35b-a3b:thinking',260096),('qwen/qwen3.5-397b-a17b',262144),('qwen/qwen3.5-397b-a17b:thinking',262144),('qwen/qwen3.5-4b',262144),('qwen/qwen3.5-9b',262144),('qwen/qwen3.5-flash',1000000),('qwen/qwen3.5-flash-02-23',1000000),('qwen/qwen3.5-flash:thinking',991808),('qwen/qwen3.5-omni-flash',49152),('qwen/qwen3.5-omni-plus',983616),('qwen/qwen3.5-plus',1000000),('qwen/qwen3.5-plus-02-15',1000000),('qwen/qwen3.5-plus-20260420',1000000),('qwen/qwen3.5-plus:thinking',983616),('qwen/qwen3.6-27b',262144),('qwen/qwen3.6-27b:thinking',262144),('qwen/qwen3.6-35b-a3b',262144),('qwen/qwen3.6-35b-a3b:thinking',1048576),('qwen/qwen3.6-flash',1000000),('qwen/qwen3.6-max-preview',256000),('qwen/qwen3.6-plus',1000000),('qwen/qwen3.7-flash',1000000),('qwen/qwen3.7-flash:thinking',983616),('qwen/qwen3.7-max',1000000),('qwen/qwen3.7-max:thinking',1000000),('qwen/qwen3.7-plus',1000000),('qwen/qwen3.7-plus:thinking',983616),('qwen/qwen3.8-2.4t-a95b',1048576),('qwen/qwen3.8-27b',1024000),('qwen/qwen3.8-27b-antislop',262144)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('qwen/qwen3.8-27b-cybersecurity',262144),('qwen/qwen3.8-27b-darkidol',262144),('qwen/qwen3.8-27b-fable',524288),('qwen/qwen3.8-27b-fimi',262144),('qwen/qwen3.8-27b-hemmingway',262144),('qwen/qwen3.8-27b-kimiko',262144),('qwen/qwen3.8-27b-kiwen',262144),('qwen/qwen3.8-27b-novelist',262144),('qwen/qwen3.8-27b-queen',524288),('qwen/qwen3.8-27b-swift',262144),('qwen/qwen3.8-27b-synthia',262144),('qwen/qwen3.8-27b-uncensored',1048576),('qwen/qwen3.8-27b-uncensored:thinking',1048576),('qwen/qwen3.8-27b:thinking',1048576),('qwen/qwen3.8-flash',1000000),('qwen/qwen3.8-flash-next',262144),('qwen/qwen3.8-max',1000000),('qwen/qwen3.8-max-0902',1000000),('qwen/qwen3.8-max-preview',1000000),('qwen/qwen3.8-max-prime',1000000),('qwen/qwen3.8-max:thinking',991000),('qwen/qwen3.8-omni-flash',1000000),('qwen/qwenCoder/models/Qwen3-Coder-30B-A3B-Instruct',262144),('qwen/qwenLM/models/Qwen3-30B-A3B-Instruct-2507',262144),('qwen/qwenLM/models/Qwen3-30B-A3B-Thinking-2507',262144),('qwen2-5-omni-7b',32768),('qwen2.5-coder-7b-fast',32000),('qwen2.5-vl-72b-instruct',32768),('qwen3-14b',32768),('qwen3-235b-a22b-instruct-2507',262144),('qwen3-235b-a22b-thinking',262144),('qwen3-235b-a22b-thinking-2507',262144),('qwen3-30b-a3b',32768),('qwen3-30b-a3b-thinking-2507',126000),('qwen3-32b',40960),('qwen3-5-122b-a10b',258048),('qwen3-5-27b',258048),('qwen3-5-35b-a3b',258048),('qwen3-5-397b-a17b',258048),('qwen3-5-4b',262144),('qwen3-5-9b',262144),('qwen3-5-flash',995904),('qwen3-5-plus',983616),('qwen3-6-27b',229376),('qwen3-6-35b',16384),('qwen3-6-35b-a3b',131072),('qwen3-6-flash',983616),('qwen3-6-plus',983616),('qwen3-7-flash',983616),('qwen3-7-max',983616),('qwen3-7-plus',983616),('qwen3-8-27b',262144),('qwen3-8-flash',983616),('qwen3-8-max',983616),('qwen3-8-max-0902',983616),('qwen3-8-omni-flash',1006592),('qwen3-8b',131072),('qwen3-asr-flash',53248),('qwen3-coder',262144),('qwen3-coder-480b-a35b-instruct',262000),('qwen3-coder-480b-a35b-instruct-turbo',256000),('qwen3-coder-flash',997952),('qwen3-coder-next',262144),('qwen3-coder-plus',1000000),('qwen3-coder:30b',262144),('qwen3-embedding-0.6b',8000),('qwen3-embedding-4b',32000),('qwen3-embedding-8b',32768),('qwen3-livetranslate-flash-realtime',53248),('qwen3-max',131072),('qwen3-max-2025-09-23',258048),('qwen3-max-2026-01-23',262144),('qwen3-max-preview',256000),('qwen3-next-80b',256000),('qwen3-next-80b-a3b-instruct',131072),('qwen3-next-80b-a3b-thinking',131072),('qwen3-omni-flash',65536),('qwen3-omni-flash-realtime',65536),('qwen3-reranker-4b',32768),('qwen3-tts-voicedesign',32768),('qwen3-vl-235b-a22b',131072),('qwen3-vl-235b-a22b-instruct',262144),('qwen3-vl-235b-a22b-instruct-original',32768),('qwen3-vl-30b-a3b',131072),('qwen3-vl-30b-a3b-instruct',262144),('qwen3-vl-plus',262144),('qwen3.5-0.8b',32768),('qwen3.5-122b',262144),('qwen3.5-122b-a10b',262144),('qwen3.5-27b',262144),('qwen3.5-2b',32768),('qwen3.5-35b-a3b',262144),('qwen3.5-397b-a17b',262144),('qwen3.5-397b-a17b:free',262144),('qwen3.5-4b',32768),('qwen3.5-9b',262144),('qwen3.5-flash',1000000),('qwen3.5-plus',262144),('qwen3.6',262144),('qwen3.6-27b',16384)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('qwen3.6-35b',256000),('qwen3.6-35b-a3b',262144),('qwen3.6-35b-fast',131056),('qwen3.6-35b-flex',131056),('qwen3.6-flash',983616),('qwen3.6-max-preview',240000),('qwen3.6-plus',262144),('qwen3.6-plus-free',262144),('qwen3.6:27b',262144),('qwen3.7-flash',983616),('qwen3.7-max',1000000),('qwen3.7-max-2026-06-08',1000000),('qwen3.7-plus',1000000),('qwen3.8-2.4T-A95B',262144),('qwen3.8-2.4T-A95B@eu',1000000),('qwen3.8-2.4t-a95b',1010000),('qwen3.8-27b',262144),('qwen3.8-flash',1000000),('qwen3.8-flash-free',1000000),('qwen3.8-flash-next',262144),('qwen3.8-flash-next@eu',262144),('qwen3.8-max',1000000),('qwen3.8-max-free',1000000),('qwen3.8-max-preview',1000000),('qwen3.8-omni-flash',983616),('qwen35-122b-a10b',262144),('qwen35-397b-a17b',262144),('qwen3guard-gen-0.6b',32768),('qwen3guard-gen-8b',32768),('qwq-plus',131072),('ranoai/deepseek-v4-flash',1000000),('recraft/recraft-v2',512),('recraft/recraft-v3',512),('recraft/recraft-v4',0),('recraft/recraft-v4-pro',0),('recraft/recraft-v4.1',0),('recraft/recraft-v4.1-flash',0),('recraft/recraft-v4.1-pro',0),('recraft/recraft-v4.1-utility',0),('recraft/recraft-v4.1-utility-pro',0),('recursive/flint-v1.0:free',262144),('reflection-ai/beam-1.0-501b-a23b',262144),('reflection-beam',1048576),('reflection/Beam-1.0-501B-A23B',1048576),('reflection/beam',1048576),('reflection/beam-1.0',1048576),('reflection/beam-1.0-501b-a23b',1048576),('reflection/beam-free',1048576),('reka-ai/deepseek-v4.1-flash',1048576),('reka-ai/deepseek-v4.1-flash-1017',1048576),('reka-ai/glm-5.3',1048576),('reka-ai/glm-5.3-flash',1048576),('reka-ai/reka-edge-2603',16384),('reka-edge-2603',16384),('reka/reka-edge-2603',16384),('reka/reka-flash-3',65536),('rekaai/reka-edge',16384),('rekaai/reka-flash-3',65536),('relace/relace-apply-3',256000),('relace/relace-search',256000),('ricursiveai/ripple-65b-preview',1048576),('ring-2.6-1t',262144),('ring-2.6-1t-free',262000),('runpod/glm-5.3',262144),('runpod/kimi-k3',1048576),('runpod/kimi-k3.1-pro',1048576),('runpod/kimi-k3.1-pro-highspeed',1048576),('runware/deepseek-v4-flash',1048576),('runware/deepseek-v4-pro',1048576),('runware/deepseek-v4.1-flash',1048576),('runware/deepseek-v4.1-flash-1017',1048576),('runware/gemma-4-31b-it',262144),('runware/glm-5.2',1024000),('runware/glm-5.3',1000000),('runware/glm-5.3-flash',1000000),('runware/kimi-k3',1048576),('runwayml/runway',256),('runwayml/runway-gen-4-turbo',256),('sakana-namazu',262144),('sakana/fugu-max',1000000),('sakana/fugu-ultra',1000000),('sakana/fugu-ultra-v1.1',1000000),('sakana/fugu-ultra-v2',1000000),('sakana/fugu-ultra-v2.0',1000000),('sakana/namazu',256000),('sakana/sakana-namazu',262144),('sao10k/l3-lunaris-8b',8192),('sao10k/l3.1-euryale-70b',131072),('sap-abap-1',32768),('sarvam-105b',131072),('sarvam-30b',65536),('sarvam/sarvam-105b',131072),('scaledown/extract',1000000),('scaledown/scaledown-extract-1',1000000),('scaledown/scaledown-summarize-1',1000000),('scaledown/summarize',1000000),('scaleway/deepseek-v4-flash-0731',256000),('scaleway/deepseek-v4.1-flash',256000),('scaleway/deepseek-v4.1-flash-1017',1000000),('scaleway/gemma-3-27b-it',40000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('scaleway/qwen3-235b-a22b-instruct-2507',250000),('sciforium/deepseek-v4.1-flash-1017',1048576),('scx-ai-gp/deepseek-v4.1-flash',1000000),('scx-ai-gp/glm-5.2',1000000),('scx-ai-gp/glm-5.2-fast',1000000),('scx-ai-gp/glm-5.3',1000000),('scx-ai-gp/glm-5.3-fast',1000000),('scx-ai-gp/glm-5.3-flash',1048576),('scx-ai-gp/kimi-k2.7-code',262144),('scx-ai-gp/kimi-k3',1048576),('scx-ai-gp/qwen3.8-max',1000000),('scx-ai/gpt-oss-120b',131072),('scx-ai/minimax-m2.7',196608),('scx-ai/qwen3-32b',32768),('seed-1-6-250615',256000),('seed-1-6-250915',256000),('seed-1-6-flash-250715',256000),('seed-1-8-251228',256000),('seed-1.8',256000),('seed-2-0-code',229096),('seed-2-0-code-preview-260328',262144),('seed-2-0-lite',229096),('seed-2-0-lite-260428',262144),('seed-2-0-mini',229156),('seed-2-0-mini-260428',262144),('seed-2-0-pro',229096),('seed-2-0-pro-260328',262144),('seed-2-1-turbo',229093),('seed-2.0-code',256000),('seed-2.0-mini',256000),('seed-2.0-pro',256000),('sensenova-6.8-flash-lite',262144),('sference/deepseek-ai/DeepSeek-V4-Flash-0731',1048576),('sference/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('shisa-ai/shisa-v2.1-llama3.3-70b',32768),('sicariussicariistuff/assistant-pepe-32b',40960),('siliconflow/deepseek-r1-0528',163840),('siliconflow/deepseek-v3-0324',163840),('siliconflow/deepseek-v3.1-terminus',163840),('siliconflow/deepseek-v3.2',163840),('solar-mini',32768),('solar-mini4',524288),('solar-pro2',65536),('solar-pro3',131072),('solar-pro4',524288),('sonar',130000),('sonar-pro',200000),('sonar-reasoning',127000),('soob3123/GrayLine-Qwen3-8B',32768),('soob3123/Veiled-Calla-12B',32768),('soob3123/amoral-gemma3-27B-v2',32768),('space-bunny',1048576),('space-bunny-free',1048576),('spacexai/grok-4.20-multi-agent',2000000),('spacexai/grok-4.20-multi-agent-beta',2000000),('spacexai/grok-4.20-non-reasoning',2000000),('spacexai/grok-4.20-non-reasoning-beta',2000000),('spacexai/grok-4.20-reasoning',2000000),('spacexai/grok-4.20-reasoning-beta',2000000),('spacexai/grok-4.3',1000000),('spacexai/grok-4.5',500000),('spacexai/grok-4.6',500000),('spacexai/grok-4.7',500000),('spacexai/grok-build-0.1',256000),('spacexai/grok-imagine-image',16000),('spacexai/grok-imagine-image-2.0',64000),('spacexai/grok-imagine-video',0),('spacexai/grok-imagine-video-1.5',1024),('spacexai/grok-imagine-video-1.5-lite',1024),('spacexai/grok-stt',0),('spacexai/grok-tts',15000),('speakleash/Bielik-11B-v3.0-Instruct',32000),('speakleash/bielik-11b-v3.0-instruct',32768),('stabilityai/stablediffusionxl',200),('stable-diffusion-3.5-large',256),('standardcompute',1000000),('stealth/crouton-alpha',1048576),('stealth/glyph-cluster',256000),('step-3-5-flash',262144),('step-3-5-flash-2603',262144),('step-3-7-flash',262144),('step-3-7-flash:free',256000),('step-3.5-flash',256000),('step-3.5-flash-2603',256000),('step-3.7-flash',262144),('step-3.7-flash:free',256000),('step-5-preview',1000000),('step-5-preview-free',1000000),('step-router-v1',256000),('step-tts-2',0),('stepaudio-2.5-asr',0),('stepaudio-2.5-tts',0),('stepfun-ai/Step-3.5-Flash',262000),('stepfun-ai/Step-3.7-Flash',262144),('stepfun-ai/Step-5-Preview',1048576),('stepfun-ai/gelab-zero-4b-preview',8192),('stepfun-ai/step-3.5-flash',262144),('stepfun-ai/step-3.5-flash-2603',262144),('stepfun-ai/step-5-preview',1048576),('stepfun/Step-3.5-Flash',256000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('stepfun/Step-3.7-Flash',256000),('stepfun/Step-5-Preview',1000000),('stepfun/step-3.5-flash',262144),('stepfun/step-3.7-flash',262144),('stepfun/step-3.7-flash:thinking',262144),('stepfun/step-5-preview',1048576),('subconscious/deepseek-v4.1-flash-marathon',5000000),('subconscious/glm-5.3-marathon',5000000),('swiss-ai/Apertus-v1.5-70B',100000),('synth-2.5-flash',30000),('synth-2.5-pro',30000),('tc-code-latest',131072),('tencent/Hunyuan-A13B-Instruct',131000),('tencent/Hy3',262144),('tencent/Hy4',0),('tencent/Hy4-preview',1000000),('tencent/deepseek-v4-flash',1000000),('tencent/deepseek-v4-pro',1000000),('tencent/deepseek-v4-pro-0813',1000000),('tencent/deepseek-v4.1-flash',1000000),('tencent/deepseek-v4.1-flash-1017',1000000),('tencent/glm-5',200000),('tencent/glm-5-turbo',200000),('tencent/glm-5.1',200000),('tencent/glm-5.2',1000000),('tencent/glm-5.3',1000000),('tencent/glm-5.3-flash',1000000),('tencent/glm-5.3-flashx',1000000),('tencent/glm-5v-turbo',200000),('tencent/hunyuan-a13b-instruct',131072),('tencent/hy-mt2-1.8b',8192),('tencent/hy-mt2-30b-a3b',8192),('tencent/hy-mt2-7b',8192),('tencent/hy-mt2-lite',8000),('tencent/hy-mt2-plus',8192),('tencent/hy-mt2-pro',8000),('tencent/hy3',262144),('tencent/hy3-free',256000),('tencent/hy3-paid',256000),('tencent/hy3-preview',262144),('tencent/hy4',1048576),('tencent/hy4-preview',1048576),('tencent/kimi-k2.6',262144),('tencent/kimi-k2.7-code',262144),('tencent/kimi-k2.7-code-highspeed',262144),('tencent/kimi-k2.8-preview',1000000),('tencent/kimi-k3',1048576),('tencent/mimo-v2.6-flash',1000000),('tencent/mimo-v2.6-pro',1000000),('tencent/minimax-m2.7',200000),('tencent/minimax-m3',1000000),('tencent/step-5-preview',1000000),('tensorx/deepseek/deepseek-r1-0528',164000),('tensorx/deepseek/deepseek-v4-flash-0731',1048576),('tensorx/deepseek/deepseek-v4-pro-0813',1048576),('tensorx/deepseek/deepseek-v4.1-flash',1048576),('tensorx/deepseek/deepseek-v4.1-flash-1017',1048576),('tensorx/moonshotai/kimi-k2.5',262144),('text-embedding-3-large',8191),('text-embedding-3-small',8191),('text-embedding-ada-002',8192),('text-max',1000000),('text-prime',196608),('thedrummer/cydonia-24b-v4.1',131072),('thedrummer/skyfall-36b-v2',32768),('thedrummer/unslopnemo-12b',1024000),('thinkingmachines/Inkling',1048576),('thinkingmachines/Inkling-NVFP4',1048576),('thinkingmachines/Inkling-Small',524288),('thinkingmachines/Inkling-Small:peft:262144',262144),('thinkingmachines/Inkling-Small:peft:262144:sampling-nvfp4',262144),('thinkingmachines/Inkling-Small:thinking',524288),('thinkingmachines/Inkling:peft:262144',262144),('thinkingmachines/Inkling:peft:262144:sampling-nvfp4',262144),('thinkingmachines/inkling',524288),('thinkingmachines/inkling-small',524288),('thinkingmachines/inkling:thinking',1040000),('tiny-aya-earth',8000),('tiny-aya-fire',8000),('tiny-aya-global',8000),('tiny-aya-water',8000),('together-ai/deepseek-v4-pro',1048576),('together-ai/deepseek-v4.1-flash',1048576),('together-ai/deepseek-v4.1-flash-1017',1048576),('together-ai/glm-4.7',202752),('together-ai/glm-5.3',1048576),('together-ai/glm-5.3-flash',1048576),('together-ai/gpt-oss-120b',131072),('together-ai/kimi-k3',1000000),('together-ai/minimax-m3',524288),('together-ai/minimax-m3.1-flash',1048576),('together-ai/muse-glimmer-30b',131072),('together_ai/deepseek-ai/DeepSeek-V4-Pro-0813',1048576),('together_ai/deepseek-ai/DeepSeek-V4.1-Flash',1048576),('together_ai/deepseek-ai/DeepSeek-V4.1-Flash-1017',1048576),('together_ai/meta-models/Muse-Glimmer-30B',131072),('together_ai/openai/gpt-oss-120b',131072),('together_ai/reflection/Beam-1.0-501B-A23B',1048576),('together_ai/thinkingmachines/Inkling',524288),('tongyi-intent-detect-v3',8192)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('topaz/proteus',0),('topaz/starlight-precise-2.6',0),('topaz/wonder-3.5',0),('topazlabs-co/topazlabs',204),('trendyol-asure-12b',40960),('trinity-large-preview-free',131072),('trinity-large-thinking',262144),('trustedrouter/auto',1000000),('trustedrouter/cheap',1000000),('trustedrouter/e2e',1000000),('trustedrouter/fast',1000000),('trustedrouter/synth',1000000),('trustedrouter/synth-code',1000000),('trustedrouter/zdr',1000000),('trytako/tako',2048),('umans-coder',1048576),('umans-deepseek-v4-flash-0731',1048576),('umans-deepseek-v4.1-flash',1048576),('umans-deepseek-v4.1-flash-1017',1048576),('umans-flash',262144),('umans-glm-5.3',1048576),('umans-glm-5.3-flash',1048576),('umans-kimi-k3',1048576),('umans-qwen3.6-35b-a3b',262144),('unbiased/pareto',262144),('unbiased/pareto-26.10',1048576),('unbiased/pareto-26.9',262144),('undi95/remm-slerp-l2-13b',6144),('universal-summarizer',32768),('unsloth/gemma-3-12b-it',131072),('unsloth/qwen3.8-27b-gguf',101072),('upstage/solar-mini4',524288),('upstage/solar-mini4:thinking',524288),('upstage/solar-pro-3',131072),('upstage/solar-pro2',65536),('upstage/solar-pro3',131072),('upstage/solar-pro4',524288),('upstage/solar-pro4:thinking',524288),('us.amazon.nova-2-lite-v1:0',1000000),('us.amazon.nova-lite-v1:0',300000),('us.amazon.nova-premier-v1:0',1000000),('us.amazon.nova-pro-v1:0',300000),('us.anthropic.claude-fable-5',1000000),('us.anthropic.claude-fable-5-1',1000000),('us.anthropic.claude-haiku-4-5-20251001-v1:0',200000),('us.anthropic.claude-haiku-5-5',1000000),('us.anthropic.claude-opus-4-1-20250805-v1:0',200000),('us.anthropic.claude-opus-4-5-20251101-v1:0',200000),('us.anthropic.claude-opus-4-6-v1',1000000),('us.anthropic.claude-opus-4-7',1000000),('us.anthropic.claude-opus-4-8',1000000),('us.anthropic.claude-opus-5',1000000),('us.anthropic.claude-opus-5-5',1000000),('us.anthropic.claude-sonnet-4-20250514-v1:0',200000),('us.anthropic.claude-sonnet-4-5-20250929-v1:0',200000),('us.anthropic.claude-sonnet-4-6',1000000),('us.anthropic.claude-sonnet-5',1000000),('us.anthropic.claude-sonnet-5-5',1000000),('us.meta.llama4-maverick-17b-instruct-v1:0',1000000),('us.meta.llama4-scout-17b-instruct-v1:0',10000000),('us.moonshotai.kimi-k3',1048576),('us.openai.gpt-5.6-luna',1050000),('us.openai.gpt-5.6-sol',1050000),('us.openai.gpt-5.6-terra',1050000),('us.openai.gpt-6-astra',1050000),('us.openai.gpt-6-luna',1050000),('us.openai.gpt-6-sol',1050000),('us.openai.gpt-6.1-sol',1050000),('us.openai.gpt-6.1-terra',1050000),('us.writer.palmyra-x4-v1:0',122880),('us.writer.palmyra-x5-v1:0',1040000),('us.xai.grok-4.6',500000),('us.xai.grok-4.7',500000),('us.zai.glm-5.3',1000000),('vertex-anthropic/claude-haiku-4-5',200000),('vertex-anthropic/claude-opus-4-5-20251101',200000),('vertex-anthropic/claude-opus-4-6',1000000),('vertex-anthropic/claude-opus-4-7',1000000),('vertex-anthropic/claude-sonnet-4-5',200000),('vertex-anthropic/claude-sonnet-4-6',1000000),('vertex-anthropic/claude-sonnet-5',1000000),('vertex-openai/grok-4-20-non-reasoning',2000000),('vertex-openai/grok-4-20-reasoning',2000000),('vertex-openai/grok-4-6',500000),('vertex-openai/grok-4-7',524288),('vertex/gemini-2.5-flash-image',32768),('vertex/gemini-3-flash-preview',1048576),('vertex/gemini-3-pro-image',65536),('vertex/gemini-3.1-flash-image',131072),('vertex/gemini-3.1-flash-lite',1048576),('vertex/gemini-3.1-flash-lite-image',65536),('vertex/gemini-3.1-flash-lite@eu',1048576),('vertex/gemini-3.1-flash-lite@us',1048576),('vertex/gemini-3.1-pro-preview',1048576),('vertex/gemini-3.5-flash',1048576),('vertex/gemini-3.5-flash-lite',1048576),('vertex/gemini-3.5-flash-lite@eu',1048576),('vertex/gemini-3.5-flash-lite@us',1048576),('vertex/gemini-3.5-flash@eu',1048576),('vertex/gemini-3.5-flash@us',1048576)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('vertex/gemini-3.6-flash',1048576),('vertex/gemini-3.6-flash@eu',1048576),('vertex/gemini-3.6-flash@us',1048576),('vertex/gemini-3.7-flash',1048576),('vertex/gemini-3.7-flash@eu',1048576),('vertex/gemini-3.7-flash@us',1048576),('vertex/gemini-3.8-flash',1048576),('vertex/gemini-3.8-flash@eu',1048576),('vertex/gemini-3.8-flash@us',1048576),('vertex/gemini-4-argon',1048576),('vertex/gemini-4-argon@eu',1048576),('vertex/gemini-4-argon@us',1048576),('vertex/gemini-flash-latest',1048576),('vertex/gemini-nano-banana-2.1',131072),('vertex/gemini-pro-latest',1048576),('vispark/vision-large',1000000),('vispark/vision-medium',1000000),('vispark/vision-small',1000000),('viv-fast',1000000),('volcengine/doubao-seed-1.8',256000),('volcengine/doubao-seed-2.0-code',256000),('volcengine/doubao-seed-2.0-lite',256000),('volcengine/doubao-seed-2.0-mini',256000),('volcengine/doubao-seed-2.0-pro',256000),('volcengine/doubao-seed-2.1-pro',256000),('volcengine/doubao-seed-2.1-turbo',256000),('volcengine/doubao-seed-character',256000),('volcengine/doubao-seed-code',256000),('volcengine/doubao-seed-evolving',256000),('voxtral-mini-3b',32000),('voxtral-mini-latest',0),('voxtral-mini-tts-latest',0),('voxtral-small-24b-2507',32768),('voxtral-small-2507',32000),('voxtral-small-latest',32768),('voyage/rerank-2.5',32000),('voyage/rerank-2.5-lite',32000),('voyage/rerank-3',32000),('voyage/rerank-3-lite',32000),('voyage/voyage-3-large',32000),('voyage/voyage-3.5',32000),('voyage/voyage-3.5-lite',32000),('voyage/voyage-4',32000),('voyage/voyage-4-large',32000),('voyage/voyage-4-lite',32000),('voyage/voyage-code-2',16000),('voyage/voyage-code-3',32000),('voyage/voyage-finance-2',32000),('voyage/voyage-law-2',16000),('wan2-2-t2v-a14b',100),('wan2.7-image',8192),('wan2.7-image-pro',8192),('wanx/wan-v2-6',400000),('whisper-large-v3',448),('whisper-large-v3-turbo',448),('writer.palmyra-x4-v1:0',122880),('writer.palmyra-x5-v1:0',1040000),('writer/palmyra-x5',1040000),('x-ai/grok-4',256000),('x-ai/grok-4-20-0309-non-reasoning',2000000),('x-ai/grok-4-fast',2000000),('x-ai/grok-4-fast-non-reasoning',2000000),('x-ai/grok-4-fast-reasoning',2000000),('x-ai/grok-4.1-fast',2000000),('x-ai/grok-4.1-fast-non-reasoning',2000000),('x-ai/grok-4.1-fast-reasoning',20000000),('x-ai/grok-4.2-fast',2000000),('x-ai/grok-4.2-fast-non-reasoning',2000000),('x-ai/grok-4.20',2000000),('x-ai/grok-4.20-multi-agent',2000000),('x-ai/grok-4.3',1000000),('x-ai/grok-4.5',500000),('x-ai/grok-4.6',500000),('x-ai/grok-4.7',500000),('x-ai/grok-build-0.1',256000),('x-ai/grok-code-fast-1',256000),('x-ai/grok-imagine-image-2.0',66000),('x-ai/grok-latest',500000),('x-ai/grok-voice-stt-1.0',15000),('x-ai/grok-voice-tts-1.0',15000),('x-preview-f-free',1000000),('xai.grok-4.20-non-reasoning',1000000),('xai.grok-4.20-reasoning',1000000),('xai.grok-4.3',1000000),('xai.grok-4.6',500000),('xai/grok-3',131072),('xai/grok-3-mini',131072),('xai/grok-4',256000),('xai/grok-4-1-fast-non-reasoning',2000000),('xai/grok-4-20-beta-0309-non-reasoning',2000000),('xai/grok-4-20-beta-0309-reasoning',2000000),('xai/grok-4-3',1000000),('xai/grok-4-5',500000),('xai/grok-4-6',500000),('xai/grok-4-7',500000),('xai/grok-4-fast-non-reasoning',2000000),('xai/grok-4-fast-reasoning',2000000),('xai/grok-4.20-0309-non-reasoning',2000000),('xai/grok-4.20-0309-reasoning',2000000),('xai/grok-4.20-non-reasoning',2000000)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('xai/grok-4.20-reasoning',2000000),('xai/grok-4.3',1000000),('xai/grok-4.5',500000),('xai/grok-4.6',500000),('xai/grok-4.7',500000),('xai/grok-build-0-1',256000),('xai/grok-build-0.1',256000),('xai/grok-code-fast-1',256000),('xai/grok-latest',500000),('xiaomi-mimo-v2-5',1000000),('xiaomi-mimo-v2-6-flash',1000000),('xiaomi-mimo-v2.5',1048576),('xiaomi-mimo-v2.5-free',1048576),('xiaomi-mimo-v2.5-pro',1048576),('xiaomi-mimo-v2.5-pro-free',1048576),('xiaomi-mimo/mimo-v2.6-flash',1048576),('xiaomi-mimo/mimo-v2.6-pro',1048576),('xiaomi-mimo/mimo-v2.6-pro-ultraspeed',1048576),('xiaomi/mimo-v2.5',1000000),('xiaomi/mimo-v2.5-pro',1050000),('xiaomi/mimo-v2.5-pro:thinking',1048576),('xiaomi/mimo-v2.5:thinking',1048576),('xiaomi/mimo-v2.6-flash',1050000),('xiaomi/mimo-v2.6-flash-abliterated',1048576),('xiaomi/mimo-v2.6-flash-uncensored',1048576),('xiaomi/mimo-v2.6-flash-uncensored:thinking',1048576),('xiaomi/mimo-v2.6-pro',1050000),('xiaomi/mimo-v2.6-pro-ultraspeed',1048576),('xiaomimimo/mimo-v2-flash',262144),('xiaomimimo/mimo-v2.5',1048576),('xiaomimimo/mimo-v2.5-pro',1048576),('xiaomimimo/mimo-v2.6-flash',1048576),('xiaomimimo/mimo-v2.6-pro',1048576),('xingchen-agi/xing4.0-29b-a4b',262144),('xingchen-agi/xing4.0-29b-a4b:free',262144),('xpersona-frieren-coder',1000000),('xpersona-gpt-5.5',1000000),('z-ai-glm-5-3',1000000),('z-ai-glm-5-3-flash',1048576),('z-ai-glm-5-turbo',200000),('z-ai-glm-5v-turbo',200000),('z-ai/GLM-4.6-turbo',204800),('z-ai/GLM-4.6-turbo:thinking',204800),('z-ai/autoglm-phone-9b',12800),('z-ai/glm-4.5',131072),('z-ai/glm-4.5-air',131072),('z-ai/glm-4.5v',65536),('z-ai/glm-4.5v:thinking',65536),('z-ai/glm-4.6',204800),('z-ai/glm-4.6-original',256000),('z-ai/glm-4.6:thinking',200000),('z-ai/glm-4.6v',131072),('z-ai/glm-4.6v-flash',200000),('z-ai/glm-4.6v-flash-free',200000),('z-ai/glm-4.7',204800),('z-ai/glm-4.7-flash',200000),('z-ai/glm-4.7-flash-free',200000),('z-ai/glm-4.7-flash:thinking',200000),('z-ai/glm-4.7-flashx',200000),('z-ai/glm-4.7-original',200000),('z-ai/glm-4.7-original:thinking',200000),('z-ai/glm-4.7:thinking',200000),('z-ai/glm-5',204800),('z-ai/glm-5-original',200000),('z-ai/glm-5-original:thinking',200000),('z-ai/glm-5-turbo',202752),('z-ai/glm-5.1',204800),('z-ai/glm-5.1:thinking',200000),('z-ai/glm-5.2',1048576),('z-ai/glm-5.2:thinking',1048576),('z-ai/glm-5.3',1048576),('z-ai/glm-5.3-flash',1048576),('z-ai/glm-5.3-flash-apex',1048576),('z-ai/glm-5.3-flash-apex-abliterated',1048576),('z-ai/glm-5.3-flash-cybersecurity',1048576),('z-ai/glm-5.3-flash-free',1000000),('z-ai/glm-5.3-flash-uncensored',1048576),('z-ai/glm-5.3-flashx',1048576),('z-ai/glm-5.3-flashx-legal',1048576),('z-ai/glm-5.3-free',1000000),('z-ai/glm-5.3-prime',1000000),('z-ai/glm-5.3-uncensored',1048576),('z-ai/glm-5.3:thinking',1048576),('z-ai/glm-5:thinking',200000),('z-ai/glm-5v-turbo',202752),('z-ai/glm-5v-turbo:thinking',202800),('z-ai/glm-image',10240),('z-ai/glm-latest',1048576),('zai-glm-5-1',198000),('zai-glm-5-2',1048576),('zai-glm-5-3',1048576),('zai-glm-5-3-flash',1048576),('zai-glm-5.1',200000),('zai-org-glm-4.6',198000),('zai-org-glm-4.7',198000),('zai-org-glm-5',198000),('zai-org-glm-5-1',200000),('zai-org-glm-5-2',1000000),('zai-org/AutoGLM-Phone-9B-Multilingual',65536),('zai-org/GLM-4.5',131072)",
            "INSERT INTO operation_window_backfill(model_id,context_window) VALUES('zai-org/GLM-4.5-Air',131000),('zai-org/GLM-4.5-FP8',131072),('zai-org/GLM-4.5V',65536),('zai-org/GLM-4.6',200000),('zai-org/GLM-4.6V-Flash',131072),('zai-org/GLM-4.7',204800),('zai-org/GLM-4.7-Flash',200000),('zai-org/GLM-5',205000),('zai-org/GLM-5-FP8',202752),('zai-org/GLM-5.1',205000),('zai-org/GLM-5.1-FP8',202752),('zai-org/GLM-5.1-TEE',202752),('zai-org/GLM-5.2',1048576),('zai-org/GLM-5.2-FP8',1000000),('zai-org/GLM-5.2-Fast',1000000),('zai-org/GLM-5.2-TEE',1048576),('zai-org/GLM-5.3',1048576),('zai-org/GLM-5.3-Fast',1048576),('zai-org/GLM-5.3-Flash',1048576),('zai-org/GLM-5.3-Flash:peft:262144',262144),('zai-org/GLM-5.3:peft:262144',262144),('zai-org/GLM-5V-Turbo',200000),('zai-org/autoglm-phone-9b-multilingual',65536),('zai-org/glm-4.5',131072),('zai-org/glm-4.5-air',131072),('zai-org/glm-4.5v',65536),('zai-org/glm-4.6',204800),('zai-org/glm-4.6v',131072),('zai-org/glm-4.7',204800),('zai-org/glm-4.7-flash',200000),('zai-org/glm-4.7-maas',200000),('zai-org/glm-5',202800),('zai-org/glm-5-maas',200000),('zai-org/glm-5.1',202000),('zai-org/glm-5.2',1048576),('zai-org/glm-5.2-maas',1000000),('zai-org/glm-5.3',1048576),('zai-org/glm-5.3-flash',1048550),('zai.glm-4.7',202752),('zai.glm-4.7-flash',202752),('zai.glm-5',202752),('zai/GLM-5.1',200000),('zai/GLM-5.2',1000000),('zai/glm-4.5-flash',131072),('zai/glm-4.6',200000),('zai/glm-4.7',200000),('zai/glm-4.7-flash',200000),('zai/glm-4.7-flashx',200000),('zai/glm-5',202800),('zai/glm-5-turbo',202800),('zai/glm-5.1',200000),('zai/glm-5.2',1000000),('zai/glm-5.2-fast',1000000),('zai/glm-5.3',1000000),('zai/glm-5.3-fast',1048576),('zai/glm-5.3-flash',1048576),('zai/glm-5.3-flashx',1000000),('zai/glm-5.3-flashx-legal',1000000),('zai/glm-5v-turbo',200000),('zdev',1000000),('zhipu/glm-5.2',1000000),('zhipu/glm-5.3',1024000),('~anthropic/claude-fable-latest',1000000),('~anthropic/claude-haiku-latest',1000000),('~anthropic/claude-opus-latest',1000000),('~anthropic/claude-sonnet-latest',1000000),('~deepseek/deepseek-flash-latest',1048576),('~deepseek/deepseek-pro-latest',1048576),('~deepseek/deepseek-v4-flash-latest',1048576),('~google/gemini-flash-latest',1048576),('~google/gemini-pro-latest',1048576),('~moonshotai/kimi-latest',1048576),('~openai/gpt-astra-latest',1050000),('~openai/gpt-luna-latest',1050000),('~openai/gpt-mini-latest',400000),('~openai/gpt-sol-latest',1050000),('~openai/gpt-terra-latest',1050000),('~unbiased/pareto-latest',1048576),('~x-ai/grok-latest',500000),('~z-ai/glm-flash-latest',1048576),('~z-ai/glm-latest',1048576)",
            "ALTER TABLE model_operation ADD COLUMN context_window BIGINT NULL AFTER first_event_ms",
            "UPDATE model_operation o JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision LEFT JOIN operation_window_backfill pinned ON pinned.model_id=r.model SET o.context_window=coalesce(pinned.context_window,128000)",
            "ALTER TABLE model_operation MODIFY COLUMN context_window BIGINT NOT NULL, ADD CHECK(context_window BETWEEN 0 AND 4294967295)",
            "DROP TEMPORARY TABLE operation_window_backfill",
        },
    },
    .{
        .from = 69,
        .sqlite = &.{
            "UPDATE store_meta SET meta_value='14' WHERE meta_key='wire_version' AND meta_value='13'",
        },
        .mysql = &.{
            "UPDATE store_meta SET meta_value='14' WHERE meta_key='wire_version' AND meta_value='13'",
        },
    },
    .{
        .from = 70,
        .sqlite = &.{
            "UPDATE store_meta SET meta_value='15' WHERE meta_key='wire_version' AND meta_value='14'",
        },
        .mysql = &.{
            "UPDATE store_meta SET meta_value='15' WHERE meta_key='wire_version' AND meta_value='14'",
        },
    },
    .{
        .from = 71,
        .sqlite = &.{
            "UPDATE store_meta SET meta_value='16' WHERE meta_key='wire_version' AND meta_value='15'",
        },
        .mysql = &.{
            "UPDATE store_meta SET meta_value='16' WHERE meta_key='wire_version' AND meta_value='15'",
        },
    },
    .{
        .from = 72,
        .sqlite = &.{
            "ALTER TABLE session ADD COLUMN obligation_since INTEGER CHECK(obligation_since IS NULL OR obligation_since>0)",
            "CREATE INDEX session_obligation_parent ON session(parent_ref,obligation_since,session_ref) WHERE obligation_since IS NOT NULL",
            "CREATE INDEX session_forward_owed_message ON session_forward(target_ref,message_delivered)",
            "WITH RECURSIVE own_owed(session_ref,since) AS (SELECT t.session_ref,m.admitted_at AS since FROM turn t JOIN message_admission m ON m.admission_id=t.first_admission_id WHERE t.outcome_code IS NULL UNION SELECT m.session_ref,m.admitted_at FROM message_admission m WHERE m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM session_stop WHERE session_ref=m.session_ref ORDER BY admission_cutoff DESC LIMIT 1),0) UNION SELECT f.target_ref,m.admitted_at FROM session_forward f LEFT JOIN action_operation a ON f.kind=1 AND a.action_id=f.source_id LEFT JOIN model_operation op ON op.operation_id=a.parent_operation_id JOIN turn t ON t.turn_id=CASE WHEN f.kind=2 THEN f.source_id ELSE op.turn_id END JOIN message_admission m ON m.admission_id=t.first_admission_id WHERE f.position IS NULL OR f.message_delivered=0),owed(session_ref,since) AS (SELECT session_ref,since FROM own_owed UNION SELECT s.parent_ref,o.since FROM owed o JOIN session s ON s.session_ref=o.session_ref WHERE s.parent_ref IS NOT NULL) UPDATE session SET obligation_since=(SELECT min(o.since) FROM owed o WHERE o.session_ref=session.session_ref)",
        },
        .mysql = &.{
            "ALTER TABLE session ADD COLUMN obligation_since BIGINT CHECK(obligation_since IS NULL OR obligation_since>0) AFTER parent_ref",
            "ALTER TABLE session ADD COLUMN session_obligation_parent_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN obligation_since IS NOT NULL THEN parent_ref END) STORED AFTER obligation_since, ADD INDEX session_obligation_parent(session_obligation_parent_lead,obligation_since,session_ref)",
            "CREATE INDEX session_forward_owed_message ON session_forward(target_ref,message_delivered)",
            "WITH RECURSIVE own_owed(session_ref,since) AS (SELECT t.session_ref,m.admitted_at AS since FROM turn t JOIN message_admission m ON m.admission_id=t.first_admission_id WHERE t.outcome_code IS NULL UNION SELECT m.session_ref,m.admitted_at FROM message_admission m WHERE m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM session_stop WHERE session_ref=m.session_ref ORDER BY admission_cutoff DESC LIMIT 1),0) UNION SELECT f.target_ref,m.admitted_at FROM session_forward f LEFT JOIN action_operation a ON f.kind=1 AND a.action_id=f.source_id LEFT JOIN model_operation op ON op.operation_id=a.parent_operation_id JOIN turn t ON t.turn_id=CASE WHEN f.kind=2 THEN f.source_id ELSE op.turn_id END JOIN message_admission m ON m.admission_id=t.first_admission_id WHERE f.position IS NULL OR f.message_delivered=0),owed(session_ref,since) AS (SELECT session_ref,since FROM own_owed UNION SELECT s.parent_ref,o.since FROM owed o JOIN session s ON s.session_ref=o.session_ref WHERE s.parent_ref IS NOT NULL) UPDATE session s JOIN (SELECT session_ref,min(since) AS since FROM owed GROUP BY session_ref) o ON o.session_ref=s.session_ref SET s.obligation_since=o.since",
        },
    },
    .{
        .from = 73,
        .sqlite = &.{
            "DELETE FROM store_meta WHERE meta_key='wire_version'",
        },
        .mysql = &.{
            "DELETE FROM store_meta WHERE meta_key='wire_version'",
        },
    },
    .{
        .from = 74,
        .sqlite = &.{
            "ALTER TABLE core_command RENAME TO core_command_pin_previous",
            "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 7),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0)\n) STRICT",
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command_pin_previous",
            "DROP TABLE core_command_pin_previous",
            "CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)",
            "CREATE TABLE session_pin(\n session_ref TEXT PRIMARY KEY NOT NULL REFERENCES session(session_ref),\n command_key TEXT UNIQUE REFERENCES core_command(command_key)\n) STRICT, WITHOUT ROWID",
            "CREATE TABLE session_pin_command(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n pinned INTEGER NOT NULL CHECK(pinned IN (0,1))\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "SET @rui_pin_kind_ddl=NULL",
            "SET @rui_pin_kind_ddl=(SELECT CONCAT('ALTER TABLE core_command DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, ADD CHECK(kind BETWEEN 1 AND 7)') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='core_command' AND tc.CONSTRAINT_TYPE='CHECK' AND LOWER(TRIM(REPLACE(REPLACE(REPLACE(cc.CHECK_CLAUSE,'`',''),'(',''),')','')))='kind between 1 and 6')",
            "PREPARE rui_pin_kind FROM @rui_pin_kind_ddl",
            "EXECUTE rui_pin_kind",
            "DEALLOCATE PREPARE rui_pin_kind",
            "SET @rui_pin_kind_ddl=NULL",
            "CREATE TABLE session_pin(\n session_ref VARCHAR(6) NOT NULL,\n command_key VARCHAR(128),\n PRIMARY KEY(session_ref),\n UNIQUE(command_key),\n FOREIGN KEY(session_ref) REFERENCES session(session_ref),\n FOREIGN KEY(command_key) REFERENCES core_command(command_key)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE TABLE session_pin_command(\n command_key VARCHAR(128) NOT NULL,\n pinned TINYINT NOT NULL,\n PRIMARY KEY(command_key),\n FOREIGN KEY(command_key) REFERENCES core_command(command_key),\n CHECK(pinned IN (0,1))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 75,
        .sqlite = &.{
            "ALTER TABLE core_command RENAME TO core_command_before_76",
            "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 8),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0)\n) STRICT",
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command_before_76",
            "DROP TABLE core_command_before_76",
            "CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)",
            "ALTER TABLE action_operation ADD COLUMN background_content_id INTEGER REFERENCES content(content_id)",
            "ALTER TABLE action_operation ADD COLUMN background_position INTEGER CHECK((background_content_id IS NULL AND background_position IS NULL) OR (background_content_id IS NOT NULL AND background_position IS NOT NULL AND background_position>0 AND (acceptance_position IS NULL OR background_position<acceptance_position)))",
            "ALTER TABLE action_operation ADD COLUMN background_at INTEGER CHECK((background_position IS NULL AND background_at IS NULL) OR (background_position IS NOT NULL AND background_at IS NOT NULL AND background_at>0))",
            "DROP INDEX action_operation_session_results",
            "CREATE INDEX action_operation_session_results ON action_operation(session_ref,parent_operation_id,acceptance_position) WHERE acceptance_position IS NOT NULL AND background_position IS NULL",
            "CREATE INDEX action_operation_background ON action_operation(session_ref,background_position)",
            "CREATE INDEX action_operation_background_results ON action_operation(session_ref,parent_operation_id,background_position) WHERE background_position IS NOT NULL",
            "CREATE INDEX action_operation_background_ready ON action_operation(parent_operation_id,action_id) WHERE background_position IS NOT NULL AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0",
            "CREATE INDEX action_operation_awaiting ON action_operation(session_ref,action_id) WHERE authorized=0 AND resolution_code IS NULL",
            "ALTER TABLE session_stop RENAME TO session_stop_before_76",
            "CREATE TABLE session_stop(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n selected_turn_id INTEGER REFERENCES turn(turn_id),\n position INTEGER CHECK(position>0),\n admission_cutoff INTEGER NOT NULL CHECK(admission_cutoff>=0),\n stopped_at INTEGER NOT NULL CHECK(stopped_at>0),\n parent_caused INTEGER NOT NULL DEFAULT 0 CHECK(parent_caused IN (0,1)), action_cutoff INTEGER NOT NULL DEFAULT 0 CHECK(action_cutoff>=0)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused,action_cutoff) SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused,0 FROM session_stop_before_76",
            "DROP TABLE session_stop_before_76",
            "CREATE INDEX session_stop_exclusion ON session_stop(session_ref,admission_cutoff,position)",
            "CREATE INDEX session_stop_unpositioned ON session_stop(session_ref) WHERE position IS NULL",
            "CREATE INDEX session_stop_position ON session_stop(session_ref,position)",
            "CREATE INDEX session_stop_turn ON session_stop(selected_turn_id)",
            "CREATE TABLE action_control_command(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n action_id TEXT NOT NULL CHECK(length(CAST(action_id AS BLOB)) BETWEEN 1 AND 20 AND (action_id NOT GLOB '*[^0-9]*' AND length(action_id)=length(CAST(action_id AS BLOB)))),\n selected_action_id INTEGER REFERENCES action_operation(action_id),\n selection TEXT CHECK(selection IS NULL OR selection IN ('background','final')),\n selection_position INTEGER CHECK(selection_position>0),\n CHECK((selected_action_id IS NULL AND selection IS NULL AND selection_position IS NULL) OR (selected_action_id IS NOT NULL AND selection IS NOT NULL AND selection_position IS NOT NULL))\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "SET @rui_background_kind_ddl=NULL",
            "SET @rui_background_kind_ddl=(SELECT CONCAT('ALTER TABLE core_command DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, ADD CHECK(kind BETWEEN 1 AND 8)') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='core_command' AND tc.CONSTRAINT_TYPE='CHECK' AND LOWER(TRIM(REPLACE(REPLACE(REPLACE(cc.CHECK_CLAUSE,'`',''),'(',''),')','')))='kind between 1 and 7')",
            "PREPARE rui_background_kind FROM @rui_background_kind_ddl",
            "EXECUTE rui_background_kind",
            "DEALLOCATE PREPARE rui_background_kind",
            "SET @rui_background_kind_ddl=NULL",
            "ALTER TABLE action_operation ADD COLUMN background_content_id BIGINT AFTER approval_position, ADD COLUMN background_position BIGINT AFTER background_content_id, ADD COLUMN background_at BIGINT AFTER background_position, ADD FOREIGN KEY(background_content_id) REFERENCES content(content_id), ADD CHECK((background_content_id IS NULL AND background_position IS NULL) OR (background_content_id IS NOT NULL AND background_position IS NOT NULL AND background_position>0 AND (acceptance_position IS NULL OR background_position<acceptance_position))), ADD CHECK((background_position IS NULL AND background_at IS NULL) OR (background_position IS NOT NULL AND background_at IS NOT NULL AND background_at>0))",
            "ALTER TABLE action_operation DROP INDEX action_operation_session_results, MODIFY action_operation_session_results_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN acceptance_position IS NOT NULL AND background_position IS NULL THEN session_ref END) STORED, ADD INDEX action_operation_session_results(action_operation_session_results_lead,parent_operation_id,acceptance_position)",
            "CREATE INDEX action_operation_background ON action_operation(session_ref,background_position)",
            "ALTER TABLE action_operation ADD COLUMN action_operation_background_results_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN background_position IS NOT NULL THEN session_ref END) STORED, ADD INDEX action_operation_background_results(action_operation_background_results_lead,parent_operation_id,background_position)",
            "ALTER TABLE action_operation ADD COLUMN action_operation_background_ready_lead BIGINT GENERATED ALWAYS AS (CASE WHEN background_position IS NOT NULL AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0 THEN parent_operation_id END) STORED, ADD INDEX action_operation_background_ready(action_operation_background_ready_lead,action_id)",
            "ALTER TABLE action_operation ADD COLUMN action_operation_awaiting_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN authorized=0 AND resolution_code IS NULL THEN session_ref END) STORED, ADD INDEX action_operation_awaiting(action_operation_awaiting_lead,action_id)",
            "ALTER TABLE session_stop ADD COLUMN action_cutoff BIGINT NOT NULL DEFAULT 0 CHECK(action_cutoff>=0) AFTER parent_caused",
            "CREATE TABLE action_control_command(\n command_key VARCHAR(128) NOT NULL,\n action_id TEXT NOT NULL,\n selected_action_id BIGINT,\n selection VARCHAR(10),\n selection_position BIGINT,\n PRIMARY KEY(command_key),\n FOREIGN KEY(command_key) REFERENCES core_command(command_key),\n FOREIGN KEY(selected_action_id) REFERENCES action_operation(action_id),\n CHECK(OCTET_LENGTH(action_id) BETWEEN 1 AND 20 AND (NOT REGEXP_LIKE(action_id,'[^0-9]','c'))),\n CHECK(selection IS NULL OR selection IN ('background','final')),\n CHECK(selection_position>0),\n CHECK((selected_action_id IS NULL AND selection IS NULL AND selection_position IS NULL) OR (selected_action_id IS NOT NULL AND selection IS NOT NULL AND selection_position IS NOT NULL))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 76,
        .sqlite = &.{
            "ALTER TABLE message_admission RENAME TO message_admission_before_77",
            "CREATE TABLE message_admission(\n admission_id INTEGER PRIMARY KEY NOT NULL CHECK(admission_id>0),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n admission_position INTEGER CHECK(admission_position>0),\n turn_id INTEGER REFERENCES turn(turn_id),\n admitted_at INTEGER NOT NULL CHECK(admitted_at>0),\n sender_session_ref TEXT REFERENCES session(session_ref),\n sender_position INTEGER CHECK(sender_position>0),\n source_action_id INTEGER UNIQUE REFERENCES action_operation(action_id),\n CHECK((sender_session_ref IS NULL)=(sender_position IS NULL)),\n CHECK(source_action_id IS NULL OR sender_session_ref IS NULL)\n) STRICT",
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position) SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position FROM message_admission_before_77",
            "DROP TABLE message_admission_before_77",
            "CREATE UNIQUE INDEX message_admission_sent ON message_admission(sender_session_ref,sender_position) WHERE sender_session_ref IS NOT NULL",
            "CREATE INDEX message_admission_session_order ON message_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX message_admission_pending ON message_admission(admission_id,session_ref) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_session_pending ON message_admission(session_ref,admission_id) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_person ON message_admission(session_ref,admission_position) WHERE sender_session_ref IS NULL AND source_action_id IS NULL",
            "CREATE INDEX message_admission_unpositioned ON message_admission(session_ref) WHERE admission_position IS NULL",
            "CREATE INDEX message_admission_position ON message_admission(session_ref,admission_position)",
        },
        .mysql = &.{
            "ALTER TABLE message_admission ADD COLUMN source_action_id BIGINT AFTER sender_position, ADD UNIQUE(source_action_id), ADD FOREIGN KEY(source_action_id) REFERENCES action_operation(action_id), ADD CHECK(source_action_id IS NULL OR sender_session_ref IS NULL), MODIFY COLUMN message_admission_person_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN sender_session_ref IS NULL AND source_action_id IS NULL THEN session_ref END) STORED",
        },
    },
    .{
        .from = 77,
        .sqlite = &.{
            "CREATE TABLE action_stop(\n source_action_id INTEGER PRIMARY KEY NOT NULL REFERENCES action_operation(action_id),\n target_action_id INTEGER NOT NULL REFERENCES action_operation(action_id),\n CHECK(source_action_id<>target_action_id)\n) STRICT, WITHOUT ROWID",
            "CREATE INDEX action_stop_target ON action_stop(target_action_id)",
        },
        .mysql = &.{
            "CREATE TABLE action_stop(\n source_action_id BIGINT NOT NULL,\n target_action_id BIGINT NOT NULL,\n PRIMARY KEY(source_action_id),\n FOREIGN KEY(source_action_id) REFERENCES action_operation(action_id),\n FOREIGN KEY(target_action_id) REFERENCES action_operation(action_id),\n CHECK(source_action_id<>target_action_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE INDEX action_stop_target ON action_stop(target_action_id)",
        },
    },
    .{
        .from = 78,
        .sqlite = &.{
            "ALTER TABLE content ADD COLUMN form INTEGER NOT NULL DEFAULT 0 CHECK(form IN (0,1) AND (form=0 OR private=0))",
            "CREATE TABLE content_part(\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n ordinal INTEGER NOT NULL CHECK(ordinal>=0),\n part_content_id INTEGER NOT NULL REFERENCES content(content_id),\n PRIMARY KEY(content_id,ordinal),\n CHECK(part_content_id<>content_id)\n) STRICT, WITHOUT ROWID",
            "CREATE INDEX content_part_by_part ON content_part(part_content_id)",
            "UPDATE core_command SET secondary_content_id=primary_content_id,primary_content_id=NULL WHERE kind=2 AND accepted=0",
        },
        .mysql = &.{
            "ALTER TABLE content ADD COLUMN form BIGINT NOT NULL DEFAULT 0, ADD CHECK(form IN (0,1) AND (form=0 OR private=0))",
            "CREATE TABLE content_part(\n content_id BIGINT NOT NULL,\n ordinal BIGINT NOT NULL,\n part_content_id BIGINT NOT NULL,\n PRIMARY KEY(content_id,ordinal),\n FOREIGN KEY(content_id) REFERENCES content(content_id),\n FOREIGN KEY(part_content_id) REFERENCES content(content_id),\n CHECK(ordinal>=0),\n CHECK(part_content_id<>content_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE INDEX content_part_by_part ON content_part(part_content_id)",
            "UPDATE core_command SET secondary_content_id=primary_content_id,primary_content_id=NULL WHERE kind=2 AND accepted=0",
        },
    },
    .{
        .from = 79,
        .sqlite = &.{
            "ALTER TABLE session ADD COLUMN creator_ref TEXT REFERENCES session(session_ref) CHECK(creator_ref IS NULL OR creator_ref<>session_ref)",
            "UPDATE session SET creator_ref=parent_ref",
        },
        .mysql = &.{
            "ALTER TABLE session ADD COLUMN creator_ref VARCHAR(6) AFTER obligation_since, ADD FOREIGN KEY(creator_ref) REFERENCES session(session_ref), ADD CHECK(creator_ref IS NULL OR creator_ref<>session_ref)",
            "UPDATE session SET creator_ref=parent_ref",
        },
    },
    .{
        .from = 80,
        .sqlite = &.{
            "ALTER TABLE core_command RENAME TO core_command_before_81",
            "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 9),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0)\n) STRICT",
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command_before_81",
            "DROP TABLE core_command_before_81",
            "CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)",
            "ALTER TABLE action_stop RENAME TO action_stop_before_81",
            "CREATE TABLE action_stop(\n stop_key TEXT PRIMARY KEY NOT NULL CHECK(length(CAST(stop_key AS BLOB))<=130),\n source_action_id INTEGER UNIQUE REFERENCES action_operation(action_id),\n source_command_key TEXT UNIQUE REFERENCES core_command(command_key),\n target_action_id INTEGER NOT NULL REFERENCES action_operation(action_id),\n CHECK(source_action_id<>target_action_id),\n CHECK((source_action_id IS NULL)<>(source_command_key IS NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO action_stop(stop_key,source_action_id,target_action_id) SELECT 'a/'||source_action_id,source_action_id,target_action_id FROM action_stop_before_81",
            "DROP TABLE action_stop_before_81",
            "CREATE INDEX action_stop_target ON action_stop(target_action_id)",
            "CREATE TABLE action_stop_command(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n action_id TEXT NOT NULL CHECK(length(CAST(action_id AS BLOB)) BETWEEN 1 AND 20 AND (action_id NOT GLOB '*[^0-9]*' AND length(action_id)=length(CAST(action_id AS BLOB)))),\n resolution_position INTEGER CHECK(resolution_position>0)\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "SET @rui_action_stop_kind_ddl=NULL",
            "SET @rui_action_stop_kind_ddl=(SELECT CONCAT('ALTER TABLE core_command DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, ADD CHECK(kind BETWEEN 1 AND 9)') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='core_command' AND tc.CONSTRAINT_TYPE='CHECK' AND LOWER(TRIM(REPLACE(REPLACE(REPLACE(cc.CHECK_CLAUSE,'`',''),'(',''),')','')))='kind between 1 and 8')",
            "PREPARE rui_action_stop_kind FROM @rui_action_stop_kind_ddl",
            "EXECUTE rui_action_stop_kind",
            "DEALLOCATE PREPARE rui_action_stop_kind",
            "SET @rui_action_stop_kind_ddl=NULL",
            "ALTER TABLE action_stop RENAME TO action_stop_before_81",
            "CREATE TABLE action_stop(\n stop_key VARCHAR(130) NOT NULL,\n source_action_id BIGINT,\n source_command_key VARCHAR(128),\n target_action_id BIGINT NOT NULL,\n PRIMARY KEY(stop_key),\n UNIQUE(source_action_id),\n UNIQUE(source_command_key),\n FOREIGN KEY(source_action_id) REFERENCES action_operation(action_id),\n FOREIGN KEY(source_command_key) REFERENCES core_command(command_key),\n FOREIGN KEY(target_action_id) REFERENCES action_operation(action_id),\n CHECK(OCTET_LENGTH(stop_key)<=130),\n CHECK(source_action_id<>target_action_id),\n CHECK((source_action_id IS NULL)<>(source_command_key IS NULL))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO action_stop(stop_key,source_action_id,target_action_id) SELECT CONCAT('a/',source_action_id),source_action_id,target_action_id FROM action_stop_before_81",
            "DROP TABLE action_stop_before_81",
            "CREATE INDEX action_stop_target ON action_stop(target_action_id)",
            "CREATE TABLE action_stop_command(\n command_key VARCHAR(128) NOT NULL,\n action_id TEXT NOT NULL,\n resolution_position BIGINT,\n PRIMARY KEY(command_key),\n FOREIGN KEY(command_key) REFERENCES core_command(command_key),\n CHECK(OCTET_LENGTH(action_id) BETWEEN 1 AND 20 AND (NOT REGEXP_LIKE(action_id,'[^0-9]','c'))),\n CHECK(resolution_position>0)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 81,
        .sqlite = &.{
            "ALTER TABLE message_admission RENAME TO message_admission_before_82",
            "CREATE TABLE message_admission(\n admission_id INTEGER PRIMARY KEY NOT NULL CHECK(admission_id>0),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n admission_position INTEGER CHECK(admission_position>0),\n turn_id INTEGER REFERENCES turn(turn_id),\n admitted_at INTEGER NOT NULL CHECK(admitted_at>0),\n sender_session_ref TEXT REFERENCES session(session_ref),\n sender_position INTEGER CHECK(sender_position>0),\n source_action_id INTEGER UNIQUE REFERENCES action_operation(action_id),\n source_kind INTEGER NOT NULL CHECK(source_kind BETWEEN 1 AND 5),\n CHECK((sender_session_ref IS NULL)=(sender_position IS NULL)),\n CHECK(source_action_id IS NULL OR sender_session_ref IS NULL),\n CHECK((source_kind=1 AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=2 AND sender_session_ref IS NOT NULL) OR (source_kind=3 AND source_action_id IS NOT NULL) OR (source_kind IN (4,5) AND sender_session_ref IS NULL))\n) STRICT",
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id,source_kind) SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id,CASE WHEN sender_session_ref IS NOT NULL THEN 2 WHEN source_action_id IS NOT NULL THEN 3 ELSE 1 END FROM message_admission_before_82",
            "DROP TABLE message_admission_before_82",
            "CREATE UNIQUE INDEX message_admission_sent ON message_admission(sender_session_ref,sender_position) WHERE sender_session_ref IS NOT NULL",
            "CREATE INDEX message_admission_session_order ON message_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX message_admission_pending ON message_admission(admission_id,session_ref) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_session_pending ON message_admission(session_ref,admission_id) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_person ON message_admission(session_ref,admission_position) WHERE source_kind=1",
            "CREATE INDEX message_admission_unpositioned ON message_admission(session_ref) WHERE admission_position IS NULL",
            "CREATE INDEX message_admission_position ON message_admission(session_ref,admission_position)",
        },
        .mysql = &.{
            "ALTER TABLE message_admission ADD COLUMN source_kind BIGINT AFTER source_action_id",
            "UPDATE message_admission SET source_kind=CASE WHEN sender_session_ref IS NOT NULL THEN 2 WHEN source_action_id IS NOT NULL THEN 3 ELSE 1 END",
            "ALTER TABLE message_admission MODIFY COLUMN source_kind BIGINT NOT NULL, ADD CHECK(source_kind BETWEEN 1 AND 5), ADD CHECK((source_kind=1 AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=2 AND sender_session_ref IS NOT NULL) OR (source_kind=3 AND source_action_id IS NOT NULL) OR (source_kind IN (4,5) AND sender_session_ref IS NULL)), MODIFY COLUMN message_admission_person_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN source_kind=1 THEN session_ref END) STORED",
        },
    },
    .{
        .from = 82,
        .sqlite = &.{
            "CREATE TABLE action_value(\n action_id INTEGER NOT NULL REFERENCES action_operation(action_id),\n ordinal INTEGER NOT NULL CHECK(ordinal>0),\n handle TEXT NOT NULL CHECK(length(CAST(handle AS BLOB))=32 AND (handle NOT GLOB '*[^0-9a-f]*' AND length(handle)=length(CAST(handle AS BLOB)))),\n publication_key TEXT NOT NULL CHECK(length(CAST(publication_key AS BLOB)) BETWEEN 1 AND 128),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n admission_id INTEGER UNIQUE REFERENCES message_admission(admission_id),\n published_at INTEGER NOT NULL CHECK(published_at>0),\n PRIMARY KEY(action_id,ordinal),\n UNIQUE(handle,publication_key)\n) STRICT, WITHOUT ROWID",
            "ALTER TABLE message_admission RENAME TO message_admission_before_83",
            "CREATE TABLE message_admission(\n admission_id INTEGER PRIMARY KEY NOT NULL CHECK(admission_id>0),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n admission_position INTEGER CHECK(admission_position>0),\n turn_id INTEGER REFERENCES turn(turn_id),\n admitted_at INTEGER NOT NULL CHECK(admitted_at>0),\n sender_session_ref TEXT REFERENCES session(session_ref),\n sender_position INTEGER CHECK(sender_position>0),\n source_action_id INTEGER UNIQUE REFERENCES action_operation(action_id),\n source_kind INTEGER NOT NULL CHECK(source_kind BETWEEN 1 AND 5),\n UNIQUE(admission_id,source_kind),\n CHECK((sender_session_ref IS NULL)=(sender_position IS NULL)),\n CHECK(source_action_id IS NULL OR sender_session_ref IS NULL),\n CHECK((source_kind=1 AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=2 AND sender_session_ref IS NOT NULL) OR (source_kind=3 AND source_action_id IS NOT NULL) OR (source_kind IN (4,5) AND sender_session_ref IS NULL))\n) STRICT",
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id,source_kind) SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id,source_kind FROM message_admission_before_83",
            "DROP TABLE message_admission_before_83",
            "CREATE UNIQUE INDEX message_admission_sent ON message_admission(sender_session_ref,sender_position) WHERE sender_session_ref IS NOT NULL",
            "CREATE INDEX message_admission_session_order ON message_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX message_admission_pending ON message_admission(admission_id,session_ref) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_session_pending ON message_admission(session_ref,admission_id) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_person ON message_admission(session_ref,admission_position) WHERE source_kind=1",
            "CREATE INDEX message_admission_unpositioned ON message_admission(session_ref) WHERE admission_position IS NULL",
            "CREATE INDEX message_admission_position ON message_admission(session_ref,admission_position)",
            "ALTER TABLE conversation_entry RENAME TO conversation_entry_before_83",
            "CREATE TABLE conversation_entry(\n session_ref TEXT NOT NULL,\n entry_ordinal INTEGER NOT NULL CHECK(entry_ordinal>0),\n session_position INTEGER NOT NULL CHECK(session_position>0),\n entry_kind INTEGER NOT NULL CHECK(entry_kind BETWEEN 1 AND 4),\n turn_id INTEGER REFERENCES turn(turn_id),\n source_admission_id INTEGER UNIQUE REFERENCES message_admission(admission_id),\n source_kind INTEGER,\n source_revision INTEGER,\n source_catalog_position INTEGER,\n source_skill_admission_id INTEGER,\n source_skill_position INTEGER,\n source_operation_id INTEGER REFERENCES model_operation(operation_id),\n source_item_ordinal INTEGER CHECK(source_item_ordinal IS NULL OR source_item_ordinal>=0),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n recorded_at INTEGER NOT NULL CHECK(recorded_at>0),\n PRIMARY KEY(session_ref,entry_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(session_ref,source_revision),\n UNIQUE(session_ref,source_catalog_position),\n UNIQUE(source_skill_admission_id,source_skill_position),\n FOREIGN KEY(source_admission_id,source_kind) REFERENCES message_admission(admission_id,source_kind),\n FOREIGN KEY(session_ref,source_revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(session_ref,source_catalog_position) REFERENCES session_skill_catalog(session_ref,position),\n FOREIGN KEY(source_skill_admission_id,source_skill_position) REFERENCES message_skill(admission_id,position),\n FOREIGN KEY(source_operation_id,source_item_ordinal) REFERENCES model_output_item(operation_id,item_ordinal),\n CHECK((entry_kind=1)=(source_kind IS NOT NULL)),\n CHECK((entry_kind=3)=(source_item_ordinal IS NOT NULL)),\n CHECK((turn_id IS NULL)=(source_catalog_position IS NOT NULL)),\n CHECK(source_catalog_position IS NULL OR source_catalog_position=session_position),\n CHECK((source_skill_admission_id IS NULL)=(source_skill_position IS NULL)),\n CHECK((entry_kind=4)=(source_skill_position IS NOT NULL)),\n CHECK((entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND source_catalog_position IS NULL) OR (source_revision IS NULL AND source_catalog_position IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NOT NULL) OR (entry_kind=4 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) SELECT e.session_ref,e.entry_ordinal,e.session_position,e.entry_kind,e.turn_id,e.source_admission_id,m.source_kind,e.source_revision,e.source_catalog_position,e.source_skill_admission_id,e.source_skill_position,e.source_operation_id,e.source_item_ordinal,e.content_id,e.recorded_at FROM conversation_entry_before_83 e LEFT JOIN message_admission m ON m.admission_id=e.source_admission_id",
            "DROP TABLE conversation_entry_before_83",
            "CREATE INDEX conversation_entry_history ON conversation_entry(session_ref,session_position)",
            "CREATE INDEX conversation_entry_activity_user ON conversation_entry(session_ref,entry_kind,source_kind,session_position)",
            "CREATE INDEX conversation_entry_activity_assistant ON conversation_entry(session_ref,entry_kind,session_position)",
            "CREATE INDEX message_admission_activity ON message_admission(session_ref,source_kind,admission_position)",
        },
        .mysql = &.{
            "CREATE TABLE action_value(action_id BIGINT NOT NULL, ordinal BIGINT NOT NULL, handle VARCHAR(32) NOT NULL, publication_key VARCHAR(128) NOT NULL, content_id BIGINT NOT NULL, admission_id BIGINT, published_at BIGINT NOT NULL, PRIMARY KEY(action_id,ordinal), UNIQUE(handle,publication_key), UNIQUE(admission_id), FOREIGN KEY(action_id) REFERENCES action_operation(action_id), FOREIGN KEY(content_id) REFERENCES content(content_id), FOREIGN KEY(admission_id) REFERENCES message_admission(admission_id), CHECK(ordinal>0), CHECK(OCTET_LENGTH(handle)=32 AND NOT REGEXP_LIKE(handle,'[^0-9a-f]','c')), CHECK(OCTET_LENGTH(publication_key) BETWEEN 1 AND 128), CHECK(published_at>0)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "ALTER TABLE message_admission ADD UNIQUE(admission_id,source_kind)",
            "ALTER TABLE conversation_entry ADD COLUMN source_kind BIGINT NULL AFTER source_admission_id",
            "UPDATE conversation_entry e LEFT JOIN message_admission m ON m.admission_id=e.source_admission_id SET e.source_kind=m.source_kind",
            "ALTER TABLE conversation_entry ADD CHECK((entry_kind=1)=(source_kind IS NOT NULL)), ADD FOREIGN KEY(source_admission_id,source_kind) REFERENCES message_admission(admission_id,source_kind)",
            "CREATE INDEX conversation_entry_activity_user ON conversation_entry(session_ref,entry_kind,source_kind,session_position)",
            "CREATE INDEX conversation_entry_activity_assistant ON conversation_entry(session_ref,entry_kind,session_position)",
            "CREATE INDEX message_admission_activity ON message_admission(session_ref,source_kind,admission_position)",
        },
    },
    .{
        .from = 83,
        .sqlite = &.{"CREATE INDEX session_creator ON session(creator_ref,session_ref)"},
        .mysql = &.{"CREATE INDEX session_creator ON session(creator_ref,session_ref)"},
    },
    .{
        .from = 84,
        .sqlite = &.{
            "ALTER TABLE session ADD COLUMN archive_seq INTEGER REFERENCES core_command(command_seq) CHECK(archive_seq IS NULL OR archive_seq>0)",
            "UPDATE session SET archive_seq=(SELECT c.command_seq FROM session_archive a JOIN core_command c ON c.command_key=a.command_key WHERE a.session_ref=session.session_ref AND a.command_key IS NOT NULL)",
            "CREATE INDEX session_tab ON session(archive_seq,created_seq)",
            "DROP TABLE session_archive",
        },
        .mysql = &.{
            "ALTER TABLE session ADD COLUMN archive_seq BIGINT AFTER creator_ref, ADD CHECK(archive_seq IS NULL OR archive_seq>0), ADD FOREIGN KEY(archive_seq) REFERENCES core_command(command_seq)",
            "UPDATE session s JOIN session_archive a ON a.session_ref=s.session_ref JOIN core_command c ON c.command_key=a.command_key SET s.archive_seq=c.command_seq WHERE a.command_key IS NOT NULL",
            "CREATE INDEX session_tab ON session(archive_seq,created_seq)",
            "DROP TABLE session_archive",
        },
    },
    .{
        .from = 85,
        .sqlite = &.{
            "UPDATE tool_set_member SET tool_record_id=(SELECT min(keep.tool_record_id) FROM tool_record keep JOIN tool_record cur ON cur.tool_record_id=tool_set_member.tool_record_id WHERE keep.name=cur.name AND keep.owner=cur.owner AND keep.server=cur.server AND keep.description_content_id=cur.description_content_id AND keep.input_schema_content_id=cur.input_schema_content_id)",
            "DELETE FROM tool_record WHERE tool_record_id NOT IN (SELECT min(tool_record_id) FROM tool_record GROUP BY name,owner,server,description_content_id,input_schema_content_id)",
            "ALTER TABLE tool_record RENAME TO tool_record_85",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_record_id>0),\n name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 64 AND (name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(name)=length(CAST(name AS BLOB)))),\n owner TEXT NOT NULL CHECK((owner='rui' OR owner='provider' OR owner='mcp')),\n server TEXT NOT NULL CHECK(length(CAST(server AS BLOB))<=64 AND (server NOT GLOB '*[^A-Za-z0-9_-]*' AND length(server)=length(CAST(server AS BLOB))) AND (owner='mcp' AND length(CAST(server AS BLOB))>0 OR owner<>'mcp' AND length(CAST(server AS BLOB))=0)),\n description_content_id INTEGER NOT NULL REFERENCES content(content_id),\n input_schema_content_id INTEGER NOT NULL REFERENCES content(content_id),\n UNIQUE(name,owner,server,description_content_id,input_schema_content_id)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,owner,server,description_content_id,input_schema_content_id) SELECT tool_record_id,name,owner,server,description_content_id,input_schema_content_id FROM tool_record_85",
            "DROP TABLE tool_record_85",
        },
        .mysql = &.{
            "UPDATE tool_set_member member JOIN tool_record cur ON cur.tool_record_id=member.tool_record_id JOIN (SELECT min(tool_record_id) AS keep_id,name,owner,server,description_content_id,input_schema_content_id FROM tool_record GROUP BY name,owner,server,description_content_id,input_schema_content_id) keep ON keep.name=cur.name AND keep.owner=cur.owner AND keep.server=cur.server AND keep.description_content_id=cur.description_content_id AND keep.input_schema_content_id=cur.input_schema_content_id SET member.tool_record_id=keep.keep_id",
            "DELETE cur FROM tool_record cur JOIN (SELECT min(tool_record_id) AS keep_id,name,owner,server,description_content_id,input_schema_content_id FROM tool_record GROUP BY name,owner,server,description_content_id,input_schema_content_id) keep ON keep.name=cur.name AND keep.owner=cur.owner AND keep.server=cur.server AND keep.description_content_id=cur.description_content_id AND keep.input_schema_content_id=cur.input_schema_content_id WHERE cur.tool_record_id<>keep.keep_id",
            "SET @rui_read_only_ddl=NULL",
            "SET @rui_read_only_ddl=IF((SELECT count(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='tool_record' AND COLUMN_NAME='read_only')=0,'DO 0',(SELECT CONCAT('ALTER TABLE tool_record DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, DROP INDEX name, DROP COLUMN read_only, ADD UNIQUE(name,owner,server,description_content_id,input_schema_content_id)') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='tool_record' AND tc.CONSTRAINT_TYPE='CHECK' AND cc.CHECK_CLAUSE LIKE '%read_only%'))",
            "PREPARE rui_read_only FROM @rui_read_only_ddl",
            "EXECUTE rui_read_only",
            "DEALLOCATE PREPARE rui_read_only",
            "SET @rui_read_only_ddl=NULL",
        },
    },
    .{
        .from = 86,
        .sqlite = &.{
            "CREATE INDEX action_operation_unaccepted ON action_operation(session_ref) WHERE acceptance_position IS NULL",
            "CREATE INDEX turn_outcome_unpositioned ON turn(session_ref) WHERE outcome_position IS NULL",
        },
        .mysql = &.{
            "ALTER TABLE action_operation ADD COLUMN action_operation_unaccepted_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN acceptance_position IS NULL THEN session_ref END) STORED AFTER action_operation_approval_lead, ADD INDEX action_operation_unaccepted(action_operation_unaccepted_lead)",
            "ALTER TABLE turn ADD COLUMN turn_outcome_unpositioned_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN outcome_position IS NULL THEN session_ref END) STORED AFTER turn_unpositioned_lead, ADD INDEX turn_outcome_unpositioned(turn_outcome_unpositioned_lead)",
        },
    },
    // A Session whose first Message came from another Session was started by it (Divyansh,
    // 2026-11-20): saved creation before format 88 named a creator only from explicit parent input.
    .{
        .from = 87,
        .sqlite = &.{
            "UPDATE session SET creator_ref=(SELECT opening.sender_session_ref FROM message_admission opening WHERE opening.admission_id=(SELECT MIN(m.admission_id) FROM message_admission m WHERE m.session_ref=session.session_ref)) WHERE creator_ref IS NULL AND EXISTS(SELECT 1 FROM message_admission opening WHERE opening.admission_id=(SELECT MIN(m.admission_id) FROM message_admission m WHERE m.session_ref=session.session_ref) AND opening.sender_session_ref IS NOT NULL AND opening.sender_session_ref<>session.session_ref)",
        },
        .mysql = &.{
            "UPDATE session SET creator_ref=(SELECT opening.sender_session_ref FROM message_admission opening WHERE opening.admission_id=(SELECT MIN(m.admission_id) FROM message_admission m WHERE m.session_ref=session.session_ref)) WHERE creator_ref IS NULL AND EXISTS(SELECT 1 FROM message_admission opening WHERE opening.admission_id=(SELECT MIN(m.admission_id) FROM message_admission m WHERE m.session_ref=session.session_ref) AND opening.sender_session_ref IS NOT NULL AND opening.sender_session_ref<>session.session_ref)",
        },
    },
    // A new Session's refusal names every missing setting (#937): a saved `missing_settings`
    // rejection keeps the set beside its code. Earlier saved refusals did not record which settings
    // were missing, so the step deletes them rather than invent a set (Divyansh, 2026-11-23: no
    // adoption to preserve); their keys become fresh.
    .{
        .from = 88,
        .sqlite = &.{
            "DELETE FROM sent_rejection WHERE command_key IN (SELECT command_key FROM core_command WHERE accepted=0 AND code='incomplete_initial_configuration')",
            "DELETE FROM core_command WHERE accepted=0 AND code='incomplete_initial_configuration'",
            "ALTER TABLE core_command RENAME TO core_command_before_89",
            "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 9),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0),\n missing_settings INTEGER CHECK(missing_settings IS NULL AND code<>'missing_settings' OR missing_settings IS NOT NULL AND code='missing_settings' AND missing_settings BETWEEN 1 AND 7)\n) STRICT",
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command_before_89",
            "DROP TABLE core_command_before_89",
            "CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)",
        },
        .mysql = &.{
            "DELETE FROM sent_rejection WHERE command_key IN (SELECT command_key FROM core_command WHERE accepted=0 AND code='incomplete_initial_configuration')",
            "DELETE FROM core_command WHERE accepted=0 AND code='incomplete_initial_configuration'",
            "ALTER TABLE core_command ADD COLUMN missing_settings BIGINT AFTER command_seq, ADD CHECK(missing_settings IS NULL AND code<>'missing_settings' OR missing_settings IS NOT NULL AND code='missing_settings' AND missing_settings BETWEEN 1 AND 7)",
        },
    },
    // Each MCP tool keeps the name its server listed beside the offered name: a tool whose listed name
    // clashes is offered as `<server>__<name>` (offered.zig), and a call sends the listed name. The column
    // holds a remote name only when it differs from the offered name; empty means the offered name, so
    // every row saved before this step keeps its meaning and its digest.
    .{
        .from = 89,
        .sqlite = &.{
            "ALTER TABLE tool_record RENAME TO tool_record_89",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_record_id>0),\n name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 64 AND (name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(name)=length(CAST(name AS BLOB)))),\n remote_name TEXT NOT NULL CHECK(length(CAST(remote_name AS BLOB))<=64 AND (remote_name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(remote_name)=length(CAST(remote_name AS BLOB)))),\n owner TEXT NOT NULL CHECK((owner='rui' OR owner='provider' OR owner='mcp')),\n server TEXT NOT NULL CHECK(length(CAST(server AS BLOB))<=64 AND (server NOT GLOB '*[^A-Za-z0-9_-]*' AND length(server)=length(CAST(server AS BLOB))) AND (owner='mcp' AND length(CAST(server AS BLOB))>0 OR owner<>'mcp' AND length(CAST(server AS BLOB))=0)),\n description_content_id INTEGER NOT NULL REFERENCES content(content_id),\n input_schema_content_id INTEGER NOT NULL REFERENCES content(content_id),\n UNIQUE(name,remote_name,owner,server,description_content_id,input_schema_content_id)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,description_content_id,input_schema_content_id) SELECT tool_record_id,name,'',owner,server,description_content_id,input_schema_content_id FROM tool_record_89",
            "DROP TABLE tool_record_89",
        },
        .mysql = &.{
            "ALTER TABLE tool_record ADD COLUMN remote_name VARCHAR(64) NOT NULL DEFAULT '' AFTER name",
            "ALTER TABLE tool_record ALTER COLUMN remote_name DROP DEFAULT",
            "ALTER TABLE tool_record DROP INDEX name, ADD UNIQUE(name,remote_name,owner,server,description_content_id,input_schema_content_id)",
            "ALTER TABLE tool_record ADD CHECK(OCTET_LENGTH(remote_name)<=64 AND (NOT REGEXP_LIKE(remote_name,'[^A-Za-z0-9_-]','c')))",
        },
    },
    // The most output tokens a model takes freezes on its Operation beside its context window: the
    // saved-or-shipped catalog's `limit.output` (model_fact), read once at admission, so a retry sends the
    // bytes its first Attempt did after the catalog changes. An Operation admitted before this format
    // took the product default: the shipped catalog stated no output limit, so its request sent that
    // value (model_capability.outputLimit), and the backfill keeps it.
    .{
        .from = 90,
        .sqlite = &.{
            "ALTER TABLE model_fact RENAME TO model_fact_90",
            "CREATE TABLE model_fact(\n model_id TEXT PRIMARY KEY NOT NULL CHECK(length(CAST(model_id AS BLOB)) BETWEEN 1 AND 256),\n context_window INTEGER,\n efforts INTEGER NOT NULL CHECK(efforts BETWEEN 0 AND 63),\n openai_listed INTEGER NOT NULL CHECK(openai_listed IN (0,1)),\n generation INTEGER NOT NULL,\n output_limit INTEGER CHECK(output_limit IS NULL OR output_limit BETWEEN 0 AND 4294967295)\n) STRICT",
            "INSERT INTO model_fact(model_id,context_window,efforts,openai_listed,generation) SELECT model_id,context_window,efforts,openai_listed,generation FROM model_fact_90",
            "DROP TABLE model_fact_90",
            "ALTER TABLE model_operation ADD COLUMN output_limit INTEGER NOT NULL DEFAULT 32000 CHECK(output_limit BETWEEN 0 AND 4294967295)",
        },
        .mysql = &.{
            "ALTER TABLE model_fact ADD COLUMN output_limit BIGINT AFTER generation, ADD CHECK(output_limit IS NULL OR output_limit BETWEEN 0 AND 4294967295)",
            "ALTER TABLE model_operation ADD COLUMN output_limit BIGINT NOT NULL DEFAULT 32000 AFTER context_window, ADD CHECK(output_limit BETWEEN 0 AND 4294967295)",
        },
    },
    // Client tools (app owner): a Session declares app records with a replay policy and a wait limit. Every
    // existing row takes the zero policy, so its meaning and digest are unchanged; the owner value and the
    // policy columns are new, and the unique key includes the policy so two declarations differing only in it
    // are two records.
    .{
        .from = 91,
        .sqlite = &.{
            "ALTER TABLE tool_record RENAME TO tool_record_90",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_record_id>0),\n name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 64 AND (name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(name)=length(CAST(name AS BLOB)))),\n remote_name TEXT NOT NULL CHECK(length(CAST(remote_name AS BLOB))<=64 AND (remote_name NOT GLOB '*[^A-Za-z0-9_-]*' AND length(remote_name)=length(CAST(remote_name AS BLOB)))),\n owner TEXT NOT NULL CHECK((owner='rui' OR owner='provider' OR owner='mcp' OR owner='app')),\n server TEXT NOT NULL CHECK(length(CAST(server AS BLOB))<=64 AND (server NOT GLOB '*[^A-Za-z0-9_-]*' AND length(server)=length(CAST(server AS BLOB))) AND (owner='mcp' AND length(CAST(server AS BLOB))>0 OR owner<>'mcp' AND length(CAST(server AS BLOB))=0)),\n replay TEXT NOT NULL CHECK(length(CAST(replay AS BLOB))<=6 AND replay IN ('','unsafe','safe') AND (owner='app' AND replay<>'' OR owner<>'app' AND replay='')),\n restart_limit INTEGER NOT NULL CHECK((owner='app' AND restart_limit BETWEEN 0 AND 16 OR owner<>'app' AND restart_limit=0)),\n wait_ms INTEGER NOT NULL CHECK((owner='app' AND wait_ms BETWEEN 1000 AND 3600000 OR owner<>'app' AND wait_ms=0)),\n description_content_id INTEGER NOT NULL REFERENCES content(content_id),\n input_schema_content_id INTEGER NOT NULL REFERENCES content(content_id),\n UNIQUE(name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id),\n CHECK(replay<>'unsafe' OR restart_limit=0)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) SELECT tool_record_id,name,remote_name,owner,server,'',0,0,description_content_id,input_schema_content_id FROM tool_record_90",
            "DROP TABLE tool_record_90",
        },
        .mysql = &.{
            "SET @rui_owner_ddl=(SELECT CONCAT('ALTER TABLE tool_record DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='tool_record' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('provider',cc.CHECK_CLAUSE)>0)",
            "PREPARE rui_owner_check FROM @rui_owner_ddl",
            "EXECUTE rui_owner_check",
            "DEALLOCATE PREPARE rui_owner_check",
            "ALTER TABLE tool_record ADD CHECK((owner='rui' OR owner='provider' OR owner='mcp' OR owner='app'))",
            "ALTER TABLE tool_record ADD COLUMN replay VARCHAR(6) NOT NULL DEFAULT '' AFTER server",
            "ALTER TABLE tool_record ALTER COLUMN replay DROP DEFAULT",
            "ALTER TABLE tool_record ADD COLUMN restart_limit BIGINT NOT NULL DEFAULT 0 AFTER replay",
            "ALTER TABLE tool_record ALTER COLUMN restart_limit DROP DEFAULT",
            "ALTER TABLE tool_record ADD COLUMN wait_ms BIGINT NOT NULL DEFAULT 0 AFTER restart_limit",
            "ALTER TABLE tool_record ALTER COLUMN wait_ms DROP DEFAULT",
            "ALTER TABLE tool_record DROP INDEX name, ADD UNIQUE(name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id)",
            "ALTER TABLE tool_record ADD CHECK(OCTET_LENGTH(replay)<=6 AND replay IN ('','unsafe','safe') AND (owner='app' AND replay<>'' OR owner<>'app' AND replay=''))",
            "ALTER TABLE tool_record ADD CHECK((owner='app' AND restart_limit BETWEEN 0 AND 16 OR owner<>'app' AND restart_limit=0))",
            "ALTER TABLE tool_record ADD CHECK((owner='app' AND wait_ms BETWEEN 1000 AND 3600000 OR owner<>'app' AND wait_ms=0))",
            "ALTER TABLE tool_record ADD CHECK(replay<>'unsafe' OR restart_limit=0)",
        },
    },
    // The codec that wrote a revision's bags moves from the Session to each revision, so an Operation's
    // Binding reads its frozen revision (replay_binding.Binding). Every existing revision takes its
    // Session's codec: a Session never changes codec, since a provider change is refused before a Turn.
    .{
        .from = 92,
        .sqlite = &.{
            "ALTER TABLE session_revision RENAME TO session_revision_before_93",
            "CREATE TABLE session_revision(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n revision INTEGER NOT NULL CHECK(revision>0),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n workspace TEXT NOT NULL,\n provider TEXT NOT NULL CHECK(length(CAST(provider AS BLOB)) BETWEEN 1 AND 16 AND provider GLOB '[a-z]*' AND (provider NOT GLOB '*[^a-z0-9_-]*' AND length(provider)=length(CAST(provider AS BLOB)))),\n codec TEXT NOT NULL CHECK(length(CAST(codec AS BLOB)) BETWEEN 3 AND 40),\n codec_options BLOB CHECK(codec_options IS NULL OR length(codec_options) BETWEEN 1 AND 512),\n model TEXT NOT NULL,\n instructions_content_id INTEGER NOT NULL REFERENCES content(content_id),\n instructions_updated INTEGER NOT NULL CHECK(instructions_updated IN (0,1)),\n tool_set_id INTEGER NOT NULL REFERENCES tool_set(tool_set_id) CHECK(tool_set_id>0),\n loaded_tool_set_id INTEGER REFERENCES tool_set(tool_set_id),\n permission_mode INTEGER NOT NULL CHECK(permission_mode BETWEEN 0 AND 1),\n output_schema_content_id INTEGER REFERENCES content(content_id),\n compaction_trigger INTEGER CHECK(compaction_trigger IS NULL OR compaction_trigger>0),\n output_reservation INTEGER CHECK(output_reservation IS NULL OR output_reservation>=0),\n reasoning_effort TEXT CHECK(reasoning_effort IS NULL OR (reasoning_effort='none' OR reasoning_effort='low' OR reasoning_effort='medium' OR reasoning_effort='high' OR reasoning_effort='xhigh' OR reasoning_effort='max')),\n label TEXT CHECK(label IS NULL OR length(CAST(label AS BLOB)) BETWEEN 1 AND 100),\n effort_source_revision INTEGER NOT NULL DEFAULT 1 CHECK(effort_source_revision>0 AND effort_source_revision<=revision),\n PRIMARY KEY(session_ref,revision),\n FOREIGN KEY(session_ref,effort_source_revision) REFERENCES session_revision(session_ref,revision)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,codec,codec_options,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision) SELECT r.session_ref,r.revision,r.command_key,r.workspace,r.provider,s.codec,s.codec_options,r.model,r.instructions_content_id,r.instructions_updated,r.tool_set_id,r.loaded_tool_set_id,r.permission_mode,r.output_schema_content_id,r.compaction_trigger,r.output_reservation,r.reasoning_effort,r.label,r.effort_source_revision FROM session_revision_before_93 r JOIN session s ON s.session_ref=r.session_ref",
            "DROP TABLE session_revision_before_93",
            "CREATE INDEX session_revision_instructions ON session_revision(session_ref,instructions_content_id)",
            "CREATE INDEX session_revision_output_schema ON session_revision(session_ref,output_schema_content_id)",
            "ALTER TABLE session DROP COLUMN codec_options",
            "ALTER TABLE session DROP COLUMN codec",
        },
        .mysql = &.{
            "ALTER TABLE session_revision ADD COLUMN codec TEXT NOT NULL AFTER provider, ADD COLUMN codec_options BLOB AFTER codec",
            "UPDATE session_revision r JOIN session s ON s.session_ref=r.session_ref SET r.codec=s.codec, r.codec_options=s.codec_options",
            "ALTER TABLE session_revision ADD CHECK(OCTET_LENGTH(codec) BETWEEN 3 AND 40), ADD CHECK(codec_options IS NULL OR length(codec_options) BETWEEN 1 AND 512)",
            "SET @rui_codec_ddl=(SELECT CONCAT('ALTER TABLE session ',GROUP_CONCAT(CONCAT('DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`') SEPARATOR ', ')) FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='session' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('codec',cc.CHECK_CLAUSE)>0)",
            "PREPARE rui_codec FROM @rui_codec_ddl",
            "EXECUTE rui_codec",
            "DEALLOCATE PREPARE rui_codec",
            "SET @rui_codec_ddl=NULL",
            "ALTER TABLE session DROP COLUMN codec, DROP COLUMN codec_options",
        },
    },
    .{
        .from = 93,
        .sqlite = &.{
            // Declarations and lanes: a Session names the app records it declares (NULL: none) and the lane it runs on
            // (itself for a root, its parent's for a child). Each existing Session takes the lane of its root, derived
            // from parent_ref by one recursive read.
            "ALTER TABLE session ADD COLUMN app_tool_set_id INTEGER REFERENCES tool_set(tool_set_id) CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0)",
            "ALTER TABLE session ADD COLUMN app_lane TEXT REFERENCES session(session_ref) CHECK(app_lane IS NULL OR length(CAST(app_lane AS BLOB))=6)",
            // A revision keeps the declaration its configure set, so the revision history reads like tool_set_id.
            "ALTER TABLE session_revision ADD COLUMN app_tool_set_id INTEGER REFERENCES tool_set(tool_set_id) CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0)",
            "WITH RECURSIVE lanes(child,root) AS (SELECT session_ref,session_ref FROM session WHERE parent_ref IS NULL UNION ALL SELECT s.session_ref,l.root FROM session s JOIN lanes l ON s.parent_ref=l.child) UPDATE session SET app_lane=(SELECT root FROM lanes WHERE child=session.session_ref)",
            // The field CHECK is generated from revision_fields, so the app_tools tag rebuilds session_change.
            "ALTER TABLE session_change RENAME TO session_change_before_94",
            "CREATE TABLE session_change(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n position INTEGER NOT NULL CHECK(position>0),\n ordinal INTEGER NOT NULL CHECK(ordinal>=0),\n revision INTEGER NOT NULL CHECK(revision>1),\n field TEXT NOT NULL CHECK((field='provider' OR field='model' OR field='instructions' OR field='tools' OR field='loaded_tools' OR field='permission_mode' OR field='output_schema' OR field='compaction_trigger' OR field='output_reservation' OR field='reasoning_effort' OR field='label' OR field='reasoning_effort_refused' OR field='app_tools')),\n changed_at INTEGER NOT NULL CHECK(changed_at>0),\n provider_text TEXT CHECK(provider_text IS NULL OR length(CAST(provider_text AS BLOB))<=520),\n refused_operation_id INTEGER,\n PRIMARY KEY(session_ref,position,ordinal),\n UNIQUE(session_ref,revision,field),\n FOREIGN KEY(session_ref,revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(refused_operation_id,session_ref,revision) REFERENCES model_operation(operation_id,session_ref,effort_source_revision),\n CHECK((field='reasoning_effort_refused')=(provider_text IS NOT NULL)),\n CHECK((field='reasoning_effort_refused')=(refused_operation_id IS NOT NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at,provider_text,refused_operation_id) SELECT session_ref,position,ordinal,revision,field,changed_at,provider_text,refused_operation_id FROM session_change_before_94",
            "DROP TABLE session_change_before_94",
            "CREATE INDEX session_change_refused_operation ON session_change(refused_operation_id,session_ref,revision)",
        },
        .mysql = &.{
            "ALTER TABLE session ADD COLUMN app_tool_set_id BIGINT AFTER archive_seq, ADD CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0), ADD FOREIGN KEY(app_tool_set_id) REFERENCES tool_set(tool_set_id)",
            "ALTER TABLE session ADD COLUMN app_lane VARCHAR(6) AFTER app_tool_set_id, ADD CHECK(app_lane IS NULL OR OCTET_LENGTH(app_lane)=6), ADD FOREIGN KEY(app_lane) REFERENCES session(session_ref)",
            "ALTER TABLE session_revision ADD COLUMN app_tool_set_id BIGINT, ADD CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0), ADD FOREIGN KEY(app_tool_set_id) REFERENCES tool_set(tool_set_id)",
            "WITH RECURSIVE lanes(child,root) AS (SELECT session_ref,session_ref FROM session WHERE parent_ref IS NULL UNION ALL SELECT s.session_ref,l.root FROM session s JOIN lanes l ON s.parent_ref=l.child) UPDATE session s JOIN (SELECT child,root FROM lanes) l ON l.child=s.session_ref SET s.app_lane=l.root",
            "SET @rui_field_ddl=(SELECT CONCAT('ALTER TABLE session_change DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, ADD CHECK((field=''provider'' OR field=''model'' OR field=''instructions'' OR field=''tools'' OR field=''loaded_tools'' OR field=''permission_mode'' OR field=''output_schema'' OR field=''compaction_trigger'' OR field=''output_reservation'' OR field=''reasoning_effort'' OR field=''label'' OR field=''reasoning_effort_refused'' OR field=''app_tools''))') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='session_change' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('loaded_tools',cc.CHECK_CLAUSE)>0)",
            "PREPARE rui_field_check FROM @rui_field_ddl",
            "EXECUTE rui_field_check",
            "DEALLOCATE PREPARE rui_field_check",
        },
    },
    // A tool's row says what the call did once it resolves: the words around one Session it names, and whether it
    // handed work on. Calls resolved before format 95 keep their call line; a delivered Message or a started agent
    // takes its outcome line from the command that admitted it (Divyansh, 2026-11-25).
    .{
        .from = 94,
        .sqlite = &.{
            "ALTER TABLE action_operation ADD COLUMN outcome_text TEXT CHECK(outcome_text IS NULL OR length(CAST(outcome_text AS BLOB))<=200)",
            "ALTER TABLE action_operation ADD COLUMN outcome_link_at INTEGER CHECK(outcome_link_at IS NULL OR outcome_link_at>=0)",
            "ALTER TABLE action_operation ADD COLUMN outcome_link_session TEXT CHECK(outcome_link_session IS NULL OR length(CAST(outcome_link_session AS BLOB)) BETWEEN 1 AND 128)",
            "ALTER TABLE action_operation ADD COLUMN outcome_completion INTEGER CHECK((outcome_text IS NULL AND outcome_link_at IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL) OR (resolution_code IS NOT NULL AND outcome_text IS NOT NULL AND outcome_completion IS NOT NULL AND outcome_completion IN (0,1) AND (outcome_link_at IS NULL)=(outcome_link_session IS NULL)))",
            "UPDATE action_operation SET outcome_text='Messaged ',outcome_link_at=9,outcome_link_session=(SELECT c.target FROM core_command c WHERE c.command_key='rui.core/message_agent/'||action_operation.action_id),outcome_completion=1 WHERE resolution_code='succeeded' AND EXISTS(SELECT 1 FROM core_command c WHERE c.command_key='rui.core/message_agent/'||action_operation.action_id)",
            "UPDATE action_operation SET outcome_text='Started ',outcome_link_at=8,outcome_link_session=(SELECT c.target FROM core_command c WHERE c.command_key='rui.core/start_agent/'||action_operation.action_id),outcome_completion=1 WHERE resolution_code='succeeded' AND EXISTS(SELECT 1 FROM core_command c WHERE c.command_key='rui.core/start_agent/'||action_operation.action_id)",
        },
        .mysql = &.{
            "ALTER TABLE action_operation ADD COLUMN outcome_text TEXT AFTER background_at, ADD COLUMN outcome_link_at BIGINT AFTER outcome_text, ADD COLUMN outcome_link_session TEXT AFTER outcome_link_at, ADD COLUMN outcome_completion BIGINT AFTER outcome_link_session, ADD CHECK(outcome_text IS NULL OR OCTET_LENGTH(outcome_text)<=200), ADD CHECK(outcome_link_at IS NULL OR outcome_link_at>=0), ADD CHECK(outcome_link_session IS NULL OR OCTET_LENGTH(outcome_link_session) BETWEEN 1 AND 128), ADD CHECK((outcome_text IS NULL AND outcome_link_at IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL) OR (resolution_code IS NOT NULL AND outcome_text IS NOT NULL AND outcome_completion IS NOT NULL AND outcome_completion IN (0,1) AND (outcome_link_at IS NULL)=(outcome_link_session IS NULL)))",
            "UPDATE action_operation SET outcome_text='Messaged ',outcome_link_at=9,outcome_link_session=(SELECT c.target FROM core_command c WHERE c.command_key=CONCAT('rui.core/message_agent/',action_operation.action_id)),outcome_completion=1 WHERE resolution_code='succeeded' AND EXISTS(SELECT 1 FROM core_command c WHERE c.command_key=CONCAT('rui.core/message_agent/',action_operation.action_id))",
            "UPDATE action_operation SET outcome_text='Started ',outcome_link_at=8,outcome_link_session=(SELECT c.target FROM core_command c WHERE c.command_key=CONCAT('rui.core/start_agent/',action_operation.action_id)),outcome_completion=1 WHERE resolution_code='succeeded' AND EXISTS(SELECT 1 FROM core_command c WHERE c.command_key=CONCAT('rui.core/start_agent/',action_operation.action_id))",
        },
    },
    // A hosted web search keeps the facts its provider reported (the action, each target, the pattern) and no sentence: a reader
    // derives the line when it reads. A search saved before format 96 kept only its sentence, so it reads as an action of none
    // with no targets, and its line is "Search the web" (Divyansh, 2026-11-25, #2282 open question 4).
    .{
        .from = 95,
        .sqlite = &.{
            "ALTER TABLE model_output_item RENAME TO model_output_item_before_96",
            "CREATE TABLE model_output_item(\n operation_id INTEGER NOT NULL REFERENCES model_operation(operation_id),\n item_ordinal INTEGER NOT NULL CHECK(item_ordinal>=0),\n session_ref TEXT NOT NULL,\n session_position INTEGER NOT NULL CHECK(session_position>0),\n item_kind INTEGER NOT NULL CHECK(item_kind BETWEEN 1 AND 5),\n message_content_id INTEGER REFERENCES content(content_id) CHECK((message_content_id IS NOT NULL)=(item_kind=2)),\n attempt_ordinal INTEGER NOT NULL CHECK(attempt_ordinal>0),\n item_id_digest BLOB NOT NULL CHECK(length(item_id_digest)=32),\n replay_omits_reasoning_text INTEGER NOT NULL CHECK(replay_omits_reasoning_text IN (0,1) AND (replay_omits_reasoning_text=0 OR item_kind=1)),\n phase INTEGER NOT NULL DEFAULT 0 CHECK(phase IN (0,1,2) AND (phase=0 OR item_kind=2)),\n extras_content_id INTEGER NOT NULL REFERENCES content(content_id),\n part_count INTEGER NOT NULL CHECK(part_count>=0 AND (part_count=0 OR item_kind IN (1,2))),\n hosted_action INTEGER CHECK(hosted_action IN (0,1,2,3) AND (hosted_action IS NOT NULL)=(item_kind=5)),\n hosted_pattern_content_id INTEGER REFERENCES content(content_id) CHECK(hosted_pattern_content_id IS NULL OR item_kind=5),\n call_failed INTEGER NOT NULL DEFAULT 0 CHECK(call_failed IN (0,1) AND (call_failed=0 OR item_kind=5)),\n PRIMARY KEY(operation_id,item_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(operation_id,item_id_digest)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,hosted_action,call_failed) SELECT operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,CASE WHEN item_kind=5 THEN 0 END,call_failed FROM model_output_item_before_96",
            "DROP TABLE model_output_item_before_96",
            "CREATE INDEX model_output_history ON model_output_item(session_ref,session_position)",
            "CREATE INDEX model_output_call_history ON model_output_item(session_ref,session_position) WHERE item_kind=3",
            "CREATE INDEX model_output_hosted_history ON model_output_item(session_ref,session_position) WHERE item_kind=5",
            "CREATE INDEX model_output_compaction_history ON model_output_item(session_ref,session_position) WHERE item_kind=4",
            "CREATE INDEX model_output_compaction_anchor ON model_output_item(operation_id,item_ordinal) WHERE item_kind=4",
            "CREATE TABLE hosted_target(\n operation_id INTEGER NOT NULL,\n item_ordinal INTEGER NOT NULL,\n target_ordinal INTEGER NOT NULL CHECK(target_ordinal>=0),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n PRIMARY KEY(operation_id,item_ordinal,target_ordinal),\n FOREIGN KEY(operation_id,item_ordinal) REFERENCES model_output_item(operation_id,item_ordinal)\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "ALTER TABLE model_output_item ADD COLUMN hosted_action BIGINT AFTER part_count, ADD COLUMN hosted_pattern_content_id BIGINT AFTER hosted_action, ADD FOREIGN KEY(hosted_pattern_content_id) REFERENCES content(content_id)",
            "UPDATE model_output_item SET hosted_action=0 WHERE item_kind=5",
            "ALTER TABLE model_output_item ADD CHECK(hosted_action IN (0,1,2,3) AND (hosted_action IS NOT NULL)=(item_kind=5)), ADD CHECK(hosted_pattern_content_id IS NULL OR item_kind=5)",
            "SET @rui_hosted_ddl=(SELECT CONCAT('ALTER TABLE model_output_item ',GROUP_CONCAT(CONCAT('DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`') SEPARATOR ', '),', DROP COLUMN description') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='model_output_item' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('description',cc.CHECK_CLAUSE)>0)",
            "PREPARE rui_hosted FROM @rui_hosted_ddl",
            "EXECUTE rui_hosted",
            "DEALLOCATE PREPARE rui_hosted",
            "SET @rui_hosted_ddl=NULL",
            "CREATE TABLE hosted_target(\n operation_id BIGINT NOT NULL,\n item_ordinal BIGINT NOT NULL,\n target_ordinal BIGINT NOT NULL,\n content_id BIGINT NOT NULL,\n PRIMARY KEY(operation_id,item_ordinal,target_ordinal),\n FOREIGN KEY(operation_id,item_ordinal) REFERENCES model_output_item(operation_id,item_ordinal),\n FOREIGN KEY(content_id) REFERENCES content(content_id),\n CHECK(target_ordinal>=0)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    // A peer send is one record, the tool row of the call that made it (#2269): the sender-side record goes. A Message no
    // longer takes a position in its sender's feed, so `sender_position`, its unique index and the table of refusals saved
    // beside it are dropped; `sender_session_ref` still names the sender. A saved sender position was only the order of that
    // sender's own record, which Activity no longer draws (Divyansh, 2026-11-25).
    .{
        .from = 96,
        .sqlite = &.{
            "DROP TABLE sent_rejection",
            "ALTER TABLE message_admission RENAME TO message_admission_before_97",
            "CREATE TABLE message_admission(\n admission_id INTEGER PRIMARY KEY NOT NULL CHECK(admission_id>0),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n command_key TEXT NOT NULL UNIQUE REFERENCES core_command(command_key),\n content_id INTEGER NOT NULL REFERENCES content(content_id),\n admission_position INTEGER CHECK(admission_position>0),\n turn_id INTEGER REFERENCES turn(turn_id),\n admitted_at INTEGER NOT NULL CHECK(admitted_at>0),\n sender_session_ref TEXT REFERENCES session(session_ref),\n source_action_id INTEGER UNIQUE REFERENCES action_operation(action_id),\n source_kind INTEGER NOT NULL CHECK(source_kind BETWEEN 1 AND 5),\n UNIQUE(admission_id,source_kind),\n CHECK(source_action_id IS NULL OR sender_session_ref IS NULL),\n CHECK((source_kind=1 AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=2 AND sender_session_ref IS NOT NULL) OR (source_kind=3 AND source_action_id IS NOT NULL) OR (source_kind IN (4,5) AND sender_session_ref IS NULL))\n) STRICT",
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,source_action_id,source_kind) SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,source_action_id,source_kind FROM message_admission_before_97",
            "DROP TABLE message_admission_before_97",
            "CREATE INDEX message_admission_session_order ON message_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX message_admission_pending ON message_admission(admission_id,session_ref) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_session_pending ON message_admission(session_ref,admission_id) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_person ON message_admission(session_ref,admission_position) WHERE source_kind=1",
            "CREATE INDEX message_admission_unpositioned ON message_admission(session_ref) WHERE admission_position IS NULL",
            "CREATE INDEX message_admission_position ON message_admission(session_ref,admission_position)",
            "CREATE INDEX message_admission_activity ON message_admission(session_ref,source_kind,admission_position)",
        },
        .mysql = &.{
            "DROP TABLE sent_rejection",
            "SET @rui_sender_ddl=(SELECT CONCAT('ALTER TABLE message_admission ',GROUP_CONCAT(CONCAT('DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`') SEPARATOR ', ')) FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='message_admission' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('sender_position',cc.CHECK_CLAUSE)>0)",
            "PREPARE rui_sender_check FROM @rui_sender_ddl",
            "EXECUTE rui_sender_check",
            "DEALLOCATE PREPARE rui_sender_check",
            "ALTER TABLE message_admission ADD INDEX sender_session_ref(sender_session_ref), DROP INDEX message_admission_sent, DROP COLUMN sender_position",
        },
    },
    // A tool call keeps what the model said about it (a label) and the Session it named (a subject), and no line: a reader derives
    // the line when it reads, so renaming a peer changes the row that names it. A row saved before 98 keeps its words where SQL can
    // tell them apart: the saved line of any call that is not a built-in with fixed words (Bash, MCP) becomes its label, and the
    // Session ID in a saved "Message <id>" or "Read <id>'s transcript" becomes its subject. An app call saved no line and keeps none.
    .{
        .from = 97,
        .sqlite = &.{
            "ALTER TABLE model_tool_call RENAME TO model_tool_call_before_98",
            "CREATE TABLE model_tool_call(\n operation_id INTEGER NOT NULL REFERENCES model_operation(operation_id),\n session_ref TEXT NOT NULL,\n call_ordinal INTEGER NOT NULL CHECK(call_ordinal>=0),\n item_ordinal INTEGER NOT NULL CHECK(item_ordinal>=0),\n name_content_id INTEGER NOT NULL REFERENCES content(content_id),\n call_id_content_id INTEGER NOT NULL REFERENCES content(content_id),\n arguments_content_id INTEGER NOT NULL REFERENCES content(content_id),\n label TEXT CHECK(label IS NULL OR length(CAST(label AS BLOB)) BETWEEN 1 AND 200),\n subject TEXT CHECK(subject IS NULL OR length(CAST(subject AS BLOB)) BETWEEN 1 AND 6),\n field_metadata BLOB NOT NULL CHECK(length(field_metadata)=120),\n rejection_code TEXT CHECK(rejection_code IS NULL OR rejection_code IN ('unknown_tool','invalid_arguments')),\n rejection_content_id INTEGER REFERENCES content(content_id),\n acceptance_position INTEGER CHECK(acceptance_position IS NULL OR acceptance_position>0),\n action_kind INTEGER CHECK(action_kind IS NULL OR action_kind=1),\n PRIMARY KEY(operation_id,call_ordinal),\n UNIQUE(operation_id,item_ordinal),\n UNIQUE(operation_id,call_id_content_id),\n UNIQUE(operation_id,call_ordinal,action_kind),\n FOREIGN KEY(operation_id,session_ref) REFERENCES model_operation(operation_id,session_ref),\n CHECK((rejection_code IS NULL AND rejection_content_id IS NULL AND acceptance_position IS NULL AND (action_kind IS 1)) OR (rejection_code IS NOT NULL AND rejection_content_id IS NOT NULL AND acceptance_position IS NOT NULL AND action_kind IS NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_tool_call(operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,label,subject,field_metadata,rejection_code,rejection_content_id,acceptance_position,action_kind) SELECT old.operation_id,old.session_ref,old.call_ordinal,old.item_ordinal,old.name_content_id,old.call_id_content_id,old.arguments_content_id,CASE WHEN old.description IS NOT NULL AND CAST(name.payload AS TEXT) NOT IN ('find_tools','message_agent','read_image','read_transcript','skill','start_agent','stop_action','watch_github_pr') THEN old.description END,CASE WHEN CAST(name.payload AS TEXT)='message_agent' AND substr(old.description,1,8)='Message ' AND length(CAST(old.description AS BLOB)) BETWEEN 9 AND 14 THEN substr(old.description,9) WHEN CAST(name.payload AS TEXT)='read_transcript' AND substr(old.description,1,5)='Read ' AND substr(old.description,-13)='''s transcript' AND length(CAST(old.description AS BLOB)) BETWEEN 19 AND 24 THEN substr(old.description,6,length(old.description)-18) END,old.field_metadata,old.rejection_code,old.rejection_content_id,old.acceptance_position,old.action_kind FROM model_tool_call_before_98 old JOIN content name ON name.content_id=old.name_content_id",
            "DROP TABLE model_tool_call_before_98",
            "CREATE INDEX model_tool_call_session_order ON model_tool_call(session_ref,operation_id,call_ordinal)",
            "CREATE INDEX model_tool_call_session_results ON model_tool_call(session_ref,operation_id,acceptance_position) WHERE acceptance_position IS NOT NULL",
            "CREATE INDEX model_tool_call_acceptance ON model_tool_call(session_ref,acceptance_position) WHERE acceptance_position IS NOT NULL",
        },
        .mysql = &.{
            "ALTER TABLE model_tool_call ADD COLUMN label TEXT AFTER arguments_content_id, ADD COLUMN subject TEXT AFTER label, ADD CHECK(label IS NULL OR OCTET_LENGTH(label) BETWEEN 1 AND 200), ADD CHECK(subject IS NULL OR OCTET_LENGTH(subject) BETWEEN 1 AND 6)",
            "UPDATE model_tool_call tc JOIN content_chunk name ON name.content_id=tc.name_content_id AND name.chunk_index=0 SET tc.label=CASE WHEN tc.description IS NOT NULL AND name.bytes NOT IN ('find_tools','message_agent','read_image','read_transcript','skill','start_agent','stop_action','watch_github_pr') THEN tc.description END,tc.subject=CASE WHEN name.bytes='message_agent' AND SUBSTRING(tc.description,1,8)='Message ' AND OCTET_LENGTH(tc.description) BETWEEN 9 AND 14 THEN SUBSTRING(tc.description,9) WHEN name.bytes='read_transcript' AND SUBSTRING(tc.description,1,5)='Read ' AND RIGHT(tc.description,13)='''s transcript' AND OCTET_LENGTH(tc.description) BETWEEN 19 AND 24 THEN SUBSTRING(tc.description,6,CHAR_LENGTH(tc.description)-18) END",
            "SET @rui_call_ddl=(SELECT CONCAT('ALTER TABLE model_tool_call ',GROUP_CONCAT(CONCAT('DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`') SEPARATOR ', '),', DROP COLUMN description') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='model_tool_call' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('description',cc.CHECK_CLAUSE)>0)",
            "PREPARE rui_call FROM @rui_call_ddl",
            "EXECUTE rui_call",
            "DEALLOCATE PREPARE rui_call",
            "SET @rui_call_ddl=NULL",
        },
    },
    // A Turn that ended in a provider failure keeps the failure as a code and a message, each with a flag that says it was cut,
    // in the Turn's own row; `outcome_content_id` is the answer of a completed Turn and nothing else. The line saved before
    // format 99 ("code: message", and "…" where a part was cut) becomes the message with no code, and a "…" at its end becomes the cut flag instead,
    // because a saved line cannot be split back into its parts (Divyansh, 2026-11-28, #2282 W6).
    .{
        .from = 98,
        .sqlite = &.{
            "ALTER TABLE turn ADD COLUMN outcome_report_code TEXT CHECK(outcome_report_code IS NULL OR length(CAST(outcome_report_code AS BLOB)) BETWEEN 1 AND 256)",
            "ALTER TABLE turn ADD COLUMN outcome_report_message TEXT CHECK(outcome_report_message IS NULL OR length(CAST(outcome_report_message AS BLOB)) BETWEEN 1 AND 520)",
            "ALTER TABLE turn ADD COLUMN outcome_report_code_cut INTEGER NOT NULL DEFAULT 0 CHECK(outcome_report_code_cut IN (0,1))",
            "ALTER TABLE turn ADD COLUMN outcome_report_message_cut INTEGER NOT NULL DEFAULT 0 CHECK(outcome_report_message_cut IN (0,1))",
            "UPDATE turn SET outcome_report_message=(SELECT CAST(CASE WHEN c.byte_length>3 AND substr(c.payload,-3)=x'e280a6' THEN substr(c.payload,1,c.byte_length-3) ELSE c.payload END AS TEXT) FROM content c WHERE c.content_id=turn.outcome_content_id AND c.byte_length BETWEEN 1 AND 520),outcome_report_message_cut=COALESCE((SELECT c.byte_length>3 AND substr(c.payload,-3)=x'e280a6' FROM content c WHERE c.content_id=turn.outcome_content_id AND c.byte_length BETWEEN 1 AND 520),0) WHERE outcome_code<>'completed' AND outcome_content_id IS NOT NULL",
            "UPDATE turn SET outcome_content_id=NULL WHERE outcome_code<>'completed' AND outcome_content_id IS NOT NULL",
        },
        .mysql = &.{
            "ALTER TABLE turn ADD COLUMN outcome_report_code TEXT AFTER continuation_operation_id, ADD COLUMN outcome_report_message TEXT AFTER outcome_report_code, ADD COLUMN outcome_report_code_cut TINYINT NOT NULL DEFAULT 0 AFTER outcome_report_message, ADD COLUMN outcome_report_message_cut TINYINT NOT NULL DEFAULT 0 AFTER outcome_report_code_cut, ADD CHECK(outcome_report_code IS NULL OR OCTET_LENGTH(outcome_report_code) BETWEEN 1 AND 256), ADD CHECK(outcome_report_message IS NULL OR OCTET_LENGTH(outcome_report_message) BETWEEN 1 AND 520), ADD CHECK(outcome_report_code_cut IN (0,1)), ADD CHECK(outcome_report_message_cut IN (0,1))",
            "UPDATE turn t JOIN content_chunk ch ON ch.content_id=t.outcome_content_id AND ch.chunk_index=0 SET t.outcome_report_message=CONVERT(CASE WHEN OCTET_LENGTH(ch.bytes)>3 AND RIGHT(CAST(ch.bytes AS BINARY),3)=0xE280A6 THEN SUBSTRING(CAST(ch.bytes AS BINARY),1,OCTET_LENGTH(ch.bytes)-3) ELSE CAST(ch.bytes AS BINARY) END USING utf8mb4),t.outcome_report_message_cut=(OCTET_LENGTH(ch.bytes)>3 AND RIGHT(CAST(ch.bytes AS BINARY),3)=0xE280A6) WHERE t.outcome_code<>'completed' AND t.outcome_content_id IS NOT NULL AND OCTET_LENGTH(ch.bytes) BETWEEN 1 AND 520",
            "UPDATE turn SET outcome_content_id=NULL WHERE outcome_code<>'completed' AND outcome_content_id IS NOT NULL",
        },
    },
    // MySQL keeps its strict form until its own step; `DO 0` because a step with no statement sends MySQL an empty query (error 1065).
    .{
        .from = 99,
        .sqlite = &.{
            "ALTER TABLE store_meta RENAME TO store_meta_before_100",
            "CREATE TABLE store_meta(\n meta_key TEXT PRIMARY KEY NOT NULL,\n meta_value TEXT NOT NULL\n) STRICT",
            "INSERT INTO store_meta(meta_key,meta_value) SELECT meta_key,meta_value FROM store_meta_before_100",
            "DROP TABLE store_meta_before_100",
            "ALTER TABLE content RENAME TO content_before_100",
            "CREATE TABLE content(\n content_id INTEGER PRIMARY KEY NOT NULL,\n digest BLOB NOT NULL,\n byte_length INTEGER NOT NULL,\n private INTEGER NOT NULL,\n payload BLOB NOT NULL, form INTEGER NOT NULL DEFAULT 0,\n UNIQUE(digest,byte_length,private)\n) STRICT",
            "INSERT INTO content(content_id,digest,byte_length,private,payload,form) SELECT content_id,digest,byte_length,private,payload,form FROM content_before_100",
            "DROP TABLE content_before_100",
            "ALTER TABLE content_part RENAME TO content_part_before_100",
            "CREATE TABLE content_part(\n content_id INTEGER NOT NULL,\n ordinal INTEGER NOT NULL,\n part_content_id INTEGER NOT NULL,\n PRIMARY KEY(content_id,ordinal)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO content_part(content_id,ordinal,part_content_id) SELECT content_id,ordinal,part_content_id FROM content_part_before_100",
            "DROP TABLE content_part_before_100",
            "ALTER TABLE tool_record RENAME TO tool_record_before_100",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL,\n name TEXT NOT NULL,\n remote_name TEXT NOT NULL,\n owner TEXT NOT NULL,\n server TEXT NOT NULL,\n replay TEXT NOT NULL,\n restart_limit INTEGER NOT NULL,\n wait_ms INTEGER NOT NULL,\n description_content_id INTEGER NOT NULL,\n input_schema_content_id INTEGER NOT NULL,\n UNIQUE(name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) SELECT tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id FROM tool_record_before_100",
            "DROP TABLE tool_record_before_100",
            "ALTER TABLE tool_set RENAME TO tool_set_before_100",
            "CREATE TABLE tool_set(\n tool_set_id INTEGER PRIMARY KEY NOT NULL,\n digest BLOB NOT NULL UNIQUE,\n member_count INTEGER NOT NULL\n) STRICT",
            "INSERT INTO tool_set(tool_set_id,digest,member_count) SELECT tool_set_id,digest,member_count FROM tool_set_before_100",
            "DROP TABLE tool_set_before_100",
            "ALTER TABLE tool_set_member RENAME TO tool_set_member_before_100",
            "CREATE TABLE tool_set_member(\n tool_set_id INTEGER NOT NULL,\n ordinal INTEGER NOT NULL,\n tool_record_id INTEGER NOT NULL,\n PRIMARY KEY(tool_set_id,ordinal)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) SELECT tool_set_id,ordinal,tool_record_id FROM tool_set_member_before_100",
            "DROP TABLE tool_set_member_before_100",
            "ALTER TABLE host_tool_set RENAME TO host_tool_set_before_100",
            "CREATE TABLE host_tool_set(\n slot INTEGER PRIMARY KEY NOT NULL,\n tool_set_id INTEGER NOT NULL\n) STRICT",
            "INSERT INTO host_tool_set(slot,tool_set_id) SELECT slot,tool_set_id FROM host_tool_set_before_100",
            "DROP TABLE host_tool_set_before_100",
            "ALTER TABLE model_fact RENAME TO model_fact_before_100",
            "CREATE TABLE model_fact(\n model_id TEXT PRIMARY KEY NOT NULL,\n context_window INTEGER,\n efforts INTEGER NOT NULL,\n openai_listed INTEGER NOT NULL,\n generation INTEGER NOT NULL,\n output_limit INTEGER\n) STRICT",
            "INSERT INTO model_fact(model_id,context_window,efforts,openai_listed,generation,output_limit) SELECT model_id,context_window,efforts,openai_listed,generation,output_limit FROM model_fact_before_100",
            "DROP TABLE model_fact_before_100",
            "ALTER TABLE model_catalog_source RENAME TO model_catalog_source_before_100",
            "CREATE TABLE model_catalog_source(\n slot INTEGER PRIMARY KEY NOT NULL,\n etag TEXT,\n generation INTEGER NOT NULL,\n fetched_at INTEGER NOT NULL\n) STRICT",
            "INSERT INTO model_catalog_source(slot,etag,generation,fetched_at) SELECT slot,etag,generation,fetched_at FROM model_catalog_source_before_100",
            "DROP TABLE model_catalog_source_before_100",
            "ALTER TABLE session RENAME TO session_before_100",
            "CREATE TABLE session(\n session_ref TEXT PRIMARY KEY NOT NULL,\n workspace TEXT NOT NULL,\n provider TEXT NOT NULL,\n prefix_seal BLOB,\n model TEXT NOT NULL,\n instructions_content_id INTEGER NOT NULL,\n tool_set_id INTEGER NOT NULL,\n loaded_tool_set_id INTEGER,\n permission_mode INTEGER NOT NULL,\n output_schema_content_id INTEGER,\n revision INTEGER NOT NULL,\n compaction_trigger INTEGER,\n output_reservation INTEGER,\n reasoning_effort TEXT,\n label TEXT,\n created_at INTEGER NOT NULL,\n next_position INTEGER NOT NULL,\n created_seq INTEGER NOT NULL UNIQUE,\n workspace_digest BLOB NOT NULL,\n workspace_key INTEGER NOT NULL,\n parent_ref TEXT, obligation_since INTEGER, creator_ref TEXT, archive_seq INTEGER, app_tool_set_id INTEGER, app_lane TEXT\n) STRICT",
            "INSERT INTO session(session_ref,workspace,provider,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref,obligation_since,creator_ref,archive_seq,app_tool_set_id,app_lane) SELECT session_ref,workspace,provider,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref,obligation_since,creator_ref,archive_seq,app_tool_set_id,app_lane FROM session_before_100",
            "DROP TABLE session_before_100",
            "ALTER TABLE core_command RENAME TO core_command_before_100",
            "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE,\n kind INTEGER NOT NULL,\n target TEXT NOT NULL,\n input_digest BLOB NOT NULL,\n primary_content_id INTEGER,\n secondary_content_id INTEGER,\n accepted INTEGER NOT NULL,\n code TEXT NOT NULL,\n revision INTEGER NOT NULL,\n created INTEGER NOT NULL,\n command_seq INTEGER PRIMARY KEY NOT NULL,\n missing_settings INTEGER\n) STRICT",
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq,missing_settings) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq,missing_settings FROM core_command_before_100",
            "DROP TABLE core_command_before_100",
            "ALTER TABLE session_revision RENAME TO session_revision_before_100",
            "CREATE TABLE session_revision(\n session_ref TEXT NOT NULL,\n revision INTEGER NOT NULL,\n command_key TEXT NOT NULL UNIQUE,\n workspace TEXT NOT NULL,\n provider TEXT NOT NULL,\n codec TEXT NOT NULL,\n codec_options BLOB,\n model TEXT NOT NULL,\n instructions_content_id INTEGER NOT NULL,\n instructions_updated INTEGER NOT NULL,\n tool_set_id INTEGER NOT NULL,\n loaded_tool_set_id INTEGER,\n permission_mode INTEGER NOT NULL,\n output_schema_content_id INTEGER,\n compaction_trigger INTEGER,\n output_reservation INTEGER,\n reasoning_effort TEXT,\n label TEXT,\n effort_source_revision INTEGER NOT NULL DEFAULT 1, app_tool_set_id INTEGER,\n PRIMARY KEY(session_ref,revision)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,codec,codec_options,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision,app_tool_set_id) SELECT session_ref,revision,command_key,workspace,provider,codec,codec_options,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision,app_tool_set_id FROM session_revision_before_100",
            "DROP TABLE session_revision_before_100",
            "ALTER TABLE session_change RENAME TO session_change_before_100",
            "CREATE TABLE session_change(\n session_ref TEXT NOT NULL,\n position INTEGER NOT NULL,\n ordinal INTEGER NOT NULL,\n revision INTEGER NOT NULL,\n field TEXT NOT NULL,\n changed_at INTEGER NOT NULL,\n provider_text TEXT,\n refused_operation_id INTEGER,\n PRIMARY KEY(session_ref,position,ordinal),\n UNIQUE(session_ref,revision,field)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at,provider_text,refused_operation_id) SELECT session_ref,position,ordinal,revision,field,changed_at,provider_text,refused_operation_id FROM session_change_before_100",
            "DROP TABLE session_change_before_100",
            "ALTER TABLE message_admission RENAME TO message_admission_before_100",
            "CREATE TABLE message_admission(\n admission_id INTEGER PRIMARY KEY NOT NULL,\n session_ref TEXT NOT NULL,\n command_key TEXT NOT NULL UNIQUE,\n content_id INTEGER NOT NULL,\n admission_position INTEGER,\n turn_id INTEGER,\n admitted_at INTEGER NOT NULL,\n sender_session_ref TEXT,\n source_action_id INTEGER UNIQUE,\n source_kind INTEGER NOT NULL,\n UNIQUE(admission_id,source_kind)\n) STRICT",
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,source_action_id,source_kind) SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,source_action_id,source_kind FROM message_admission_before_100",
            "DROP TABLE message_admission_before_100",
            "ALTER TABLE action_value RENAME TO action_value_before_100",
            "CREATE TABLE action_value(\n action_id INTEGER NOT NULL,\n ordinal INTEGER NOT NULL,\n handle TEXT NOT NULL,\n publication_key TEXT NOT NULL,\n content_id INTEGER NOT NULL,\n admission_id INTEGER UNIQUE,\n published_at INTEGER NOT NULL,\n PRIMARY KEY(action_id,ordinal),\n UNIQUE(handle,publication_key)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO action_value(action_id,ordinal,handle,publication_key,content_id,admission_id,published_at) SELECT action_id,ordinal,handle,publication_key,content_id,admission_id,published_at FROM action_value_before_100",
            "DROP TABLE action_value_before_100",
            "ALTER TABLE turn RENAME TO turn_before_100",
            "CREATE TABLE turn(\n turn_id INTEGER PRIMARY KEY NOT NULL,\n session_ref TEXT NOT NULL,\n first_admission_id INTEGER NOT NULL,\n input_cutoff INTEGER NOT NULL,\n operation_id INTEGER NOT NULL,\n outcome_code TEXT,\n outcome_content_id INTEGER,\n outcome_position INTEGER,\n outcome_at INTEGER,\n continuation_operation_id INTEGER, outcome_report_code TEXT, outcome_report_message TEXT, outcome_report_code_cut INTEGER NOT NULL DEFAULT 0, outcome_report_message_cut INTEGER NOT NULL DEFAULT 0\n) STRICT",
            "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id,outcome_report_code,outcome_report_message,outcome_report_code_cut,outcome_report_message_cut) SELECT turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id,outcome_report_code,outcome_report_message,outcome_report_code_cut,outcome_report_message_cut FROM turn_before_100",
            "DROP TABLE turn_before_100",
            "ALTER TABLE session_stop RENAME TO session_stop_before_100",
            "CREATE TABLE session_stop(\n command_key TEXT PRIMARY KEY NOT NULL,\n session_ref TEXT NOT NULL,\n selected_turn_id INTEGER,\n position INTEGER,\n admission_cutoff INTEGER NOT NULL,\n stopped_at INTEGER NOT NULL,\n parent_caused INTEGER NOT NULL DEFAULT 0, action_cutoff INTEGER NOT NULL DEFAULT 0\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused,action_cutoff) SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused,action_cutoff FROM session_stop_before_100",
            "DROP TABLE session_stop_before_100",
            "ALTER TABLE session_archive_command RENAME TO session_archive_command_before_100",
            "CREATE TABLE session_archive_command(\n command_key TEXT PRIMARY KEY NOT NULL,\n archived INTEGER NOT NULL\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_archive_command(command_key,archived) SELECT command_key,archived FROM session_archive_command_before_100",
            "DROP TABLE session_archive_command_before_100",
            "ALTER TABLE session_pin RENAME TO session_pin_before_100",
            "CREATE TABLE session_pin(\n session_ref TEXT PRIMARY KEY NOT NULL,\n command_key TEXT UNIQUE\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_pin(session_ref,command_key) SELECT session_ref,command_key FROM session_pin_before_100",
            "DROP TABLE session_pin_before_100",
            "ALTER TABLE session_pin_command RENAME TO session_pin_command_before_100",
            "CREATE TABLE session_pin_command(\n command_key TEXT PRIMARY KEY NOT NULL,\n pinned INTEGER NOT NULL\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_pin_command(command_key,pinned) SELECT command_key,pinned FROM session_pin_command_before_100",
            "DROP TABLE session_pin_command_before_100",
            "ALTER TABLE session_stop_owed RENAME TO session_stop_owed_before_100",
            "CREATE TABLE session_stop_owed(\n child_ref TEXT NOT NULL,\n cause_ref TEXT NOT NULL,\n cause_position INTEGER NOT NULL,\n settled INTEGER NOT NULL,\n PRIMARY KEY(child_ref,cause_ref,cause_position)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_stop_owed(child_ref,cause_ref,cause_position,settled) SELECT child_ref,cause_ref,cause_position,settled FROM session_stop_owed_before_100",
            "DROP TABLE session_stop_owed_before_100",
            "ALTER TABLE session_forward RENAME TO session_forward_before_100",
            "CREATE TABLE session_forward(\n forward_id INTEGER PRIMARY KEY NOT NULL,\n target_ref TEXT NOT NULL,\n child_ref TEXT NOT NULL,\n kind INTEGER NOT NULL,\n source_id INTEGER NOT NULL,\n position INTEGER,\n ordinal INTEGER NOT NULL,\n delivered_at INTEGER,\n message_delivered INTEGER,\n suppress_message INTEGER NOT NULL DEFAULT 0,\n UNIQUE(target_ref,kind,source_id)\n) STRICT",
            "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) SELECT forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message FROM session_forward_before_100",
            "DROP TABLE session_forward_before_100",
            "ALTER TABLE model_interruption_command RENAME TO model_interruption_command_before_100",
            "CREATE TABLE model_interruption_command(\n command_key TEXT PRIMARY KEY NOT NULL,\n session_ref TEXT NOT NULL,\n turn_id TEXT NOT NULL,\n operation_id TEXT NOT NULL\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_interruption_command(command_key,session_ref,turn_id,operation_id) SELECT command_key,session_ref,turn_id,operation_id FROM model_interruption_command_before_100",
            "DROP TABLE model_interruption_command_before_100",
            "ALTER TABLE model_operation RENAME TO model_operation_before_100",
            "CREATE TABLE model_operation(\n operation_id INTEGER PRIMARY KEY NOT NULL,\n turn_id INTEGER NOT NULL,\n session_ref TEXT NOT NULL,\n settings_revision INTEGER NOT NULL,\n input_cutoff INTEGER NOT NULL,\n admission_position INTEGER NOT NULL,\n purpose INTEGER NOT NULL DEFAULT 0,\n compaction_trigger INTEGER,\n output_reservation INTEGER NOT NULL,\n reasoning_effort TEXT,\n output_item_count INTEGER,\n attempt_ordinal INTEGER NOT NULL,\n auth_refresh_claimed INTEGER NOT NULL DEFAULT 0,\n retry_due_at_ms INTEGER,\n last_failure_code TEXT,\n resolution_code TEXT,\n resolution_content_id INTEGER,\n response_id TEXT,\n model_evidence BLOB,\n request_id TEXT,\n usage_uncached_tokens INTEGER,\n usage_cache_read_tokens INTEGER,\n usage_cache_write_tokens INTEGER,\n usage_output_tokens INTEGER,\n interrupted_by_command_key TEXT,\n attempt_at INTEGER,\n retry_scheduled_at INTEGER,\n resolved_at INTEGER,\n history_floor INTEGER,\n history_level INTEGER,\n history_dropped INTEGER,\n tool_set_id INTEGER NOT NULL,\n effort_source_revision INTEGER NOT NULL DEFAULT 1,\n previous_reasoning_effort TEXT,\n effort_update INTEGER NOT NULL DEFAULT 0,\n previous_effort_override TEXT, latency_ms INTEGER, first_event_ms INTEGER,\n context_window INTEGER NOT NULL, output_limit INTEGER NOT NULL DEFAULT 32000,\n UNIQUE(operation_id,session_ref)\n) STRICT",
            "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window,output_limit) SELECT operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window,output_limit FROM model_operation_before_100",
            "DROP TABLE model_operation_before_100",
            "ALTER TABLE message_skill RENAME TO message_skill_before_100",
            "CREATE TABLE message_skill(\n admission_id INTEGER NOT NULL,\n position INTEGER NOT NULL,\n name TEXT NOT NULL,\n content_id INTEGER NOT NULL,\n PRIMARY KEY(admission_id,position)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO message_skill(admission_id,position,name,content_id) SELECT admission_id,position,name,content_id FROM message_skill_before_100",
            "DROP TABLE message_skill_before_100",
            "ALTER TABLE session_skill_catalog RENAME TO session_skill_catalog_before_100",
            "CREATE TABLE session_skill_catalog(\n session_ref TEXT NOT NULL,\n position INTEGER NOT NULL,\n catalog_content_id INTEGER NOT NULL,\n PRIMARY KEY(session_ref,position)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_skill_catalog(session_ref,position,catalog_content_id) SELECT session_ref,position,catalog_content_id FROM session_skill_catalog_before_100",
            "DROP TABLE session_skill_catalog_before_100",
            "ALTER TABLE conversation_entry RENAME TO conversation_entry_before_100",
            "CREATE TABLE conversation_entry(\n session_ref TEXT NOT NULL,\n entry_ordinal INTEGER NOT NULL,\n session_position INTEGER NOT NULL,\n entry_kind INTEGER NOT NULL,\n turn_id INTEGER,\n source_admission_id INTEGER UNIQUE,\n source_kind INTEGER,\n source_revision INTEGER,\n source_catalog_position INTEGER,\n source_skill_admission_id INTEGER,\n source_skill_position INTEGER,\n source_operation_id INTEGER,\n source_item_ordinal INTEGER,\n content_id INTEGER NOT NULL,\n recorded_at INTEGER NOT NULL,\n PRIMARY KEY(session_ref,entry_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(session_ref,source_revision),\n UNIQUE(session_ref,source_catalog_position),\n UNIQUE(source_skill_admission_id,source_skill_position)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry_before_100",
            "DROP TABLE conversation_entry_before_100",
            "ALTER TABLE model_output_item RENAME TO model_output_item_before_100",
            "CREATE TABLE model_output_item(\n operation_id INTEGER NOT NULL,\n item_ordinal INTEGER NOT NULL,\n session_ref TEXT NOT NULL,\n session_position INTEGER NOT NULL,\n item_kind INTEGER NOT NULL,\n message_content_id INTEGER,\n attempt_ordinal INTEGER NOT NULL,\n item_id_digest BLOB NOT NULL,\n replay_omits_reasoning_text INTEGER NOT NULL,\n phase INTEGER NOT NULL DEFAULT 0,\n extras_content_id INTEGER NOT NULL,\n part_count INTEGER NOT NULL,\n hosted_action INTEGER,\n hosted_pattern_content_id INTEGER,\n call_failed INTEGER NOT NULL DEFAULT 0,\n PRIMARY KEY(operation_id,item_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(operation_id,item_id_digest)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,hosted_action,hosted_pattern_content_id,call_failed) SELECT operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,hosted_action,hosted_pattern_content_id,call_failed FROM model_output_item_before_100",
            "DROP TABLE model_output_item_before_100",
            "ALTER TABLE hosted_target RENAME TO hosted_target_before_100",
            "CREATE TABLE hosted_target(\n operation_id INTEGER NOT NULL,\n item_ordinal INTEGER NOT NULL,\n target_ordinal INTEGER NOT NULL,\n content_id INTEGER NOT NULL,\n PRIMARY KEY(operation_id,item_ordinal,target_ordinal)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO hosted_target(operation_id,item_ordinal,target_ordinal,content_id) SELECT operation_id,item_ordinal,target_ordinal,content_id FROM hosted_target_before_100",
            "DROP TABLE hosted_target_before_100",
            "ALTER TABLE model_output_part RENAME TO model_output_part_before_100",
            "CREATE TABLE model_output_part(\n operation_id INTEGER NOT NULL,\n item_ordinal INTEGER NOT NULL,\n part_ordinal INTEGER NOT NULL,\n part_array INTEGER NOT NULL,\n part_kind INTEGER NOT NULL,\n text_length INTEGER,\n text_content_id INTEGER,\n extras_content_id INTEGER NOT NULL,\n PRIMARY KEY(operation_id,item_ordinal,part_ordinal)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,text_content_id,extras_content_id) SELECT operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,text_content_id,extras_content_id FROM model_output_part_before_100",
            "DROP TABLE model_output_part_before_100",
            "ALTER TABLE model_tool_call RENAME TO model_tool_call_before_100",
            "CREATE TABLE model_tool_call(\n operation_id INTEGER NOT NULL,\n session_ref TEXT NOT NULL,\n call_ordinal INTEGER NOT NULL,\n item_ordinal INTEGER NOT NULL,\n name_content_id INTEGER NOT NULL,\n call_id_content_id INTEGER NOT NULL,\n arguments_content_id INTEGER NOT NULL,\n label TEXT,\n subject TEXT,\n field_metadata BLOB NOT NULL,\n rejection_code TEXT,\n rejection_content_id INTEGER,\n acceptance_position INTEGER,\n action_kind INTEGER,\n PRIMARY KEY(operation_id,call_ordinal),\n UNIQUE(operation_id,item_ordinal),\n UNIQUE(operation_id,call_id_content_id),\n UNIQUE(operation_id,call_ordinal,action_kind)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO model_tool_call(operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,label,subject,field_metadata,rejection_code,rejection_content_id,acceptance_position,action_kind) SELECT operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,label,subject,field_metadata,rejection_code,rejection_content_id,acceptance_position,action_kind FROM model_tool_call_before_100",
            "DROP TABLE model_tool_call_before_100",
            "ALTER TABLE action_operation RENAME TO action_operation_before_100",
            "CREATE TABLE action_operation(\n action_id INTEGER PRIMARY KEY NOT NULL,\n parent_operation_id INTEGER NOT NULL,\n call_ordinal INTEGER NOT NULL,\n session_ref TEXT NOT NULL,\n tool_kind INTEGER NOT NULL,\n permission_revision INTEGER NOT NULL,\n authorized INTEGER NOT NULL,\n attempt_ordinal INTEGER NOT NULL DEFAULT 0,\n bash_timeout_override_ms INTEGER,\n attempt_timeout_ms INTEGER,\n sender_handle TEXT,\n resolution_code TEXT,\n resolution_content_id INTEGER,\n acceptance_position INTEGER,\n attempt_at INTEGER,\n decided_at INTEGER,\n resolved_at INTEGER,\n approval_position INTEGER, background_content_id INTEGER, background_position INTEGER, background_at INTEGER, outcome_text TEXT, outcome_link_at INTEGER, outcome_link_session TEXT, outcome_completion INTEGER,\n UNIQUE(parent_operation_id,call_ordinal)\n) STRICT",
            "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,attempt_ordinal,bash_timeout_override_ms,attempt_timeout_ms,sender_handle,resolution_code,resolution_content_id,acceptance_position,attempt_at,decided_at,resolved_at,approval_position,background_content_id,background_position,background_at,outcome_text,outcome_link_at,outcome_link_session,outcome_completion) SELECT action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,attempt_ordinal,bash_timeout_override_ms,attempt_timeout_ms,sender_handle,resolution_code,resolution_content_id,acceptance_position,attempt_at,decided_at,resolved_at,approval_position,background_content_id,background_position,background_at,outcome_text,outcome_link_at,outcome_link_session,outcome_completion FROM action_operation_before_100",
            "DROP TABLE action_operation_before_100",
            "ALTER TABLE permission_decision_command RENAME TO permission_decision_command_before_100",
            "CREATE TABLE permission_decision_command(\n command_key TEXT PRIMARY KEY NOT NULL,\n action_id TEXT NOT NULL,\n decision TEXT NOT NULL\n) STRICT, WITHOUT ROWID",
            "INSERT INTO permission_decision_command(command_key,action_id,decision) SELECT command_key,action_id,decision FROM permission_decision_command_before_100",
            "DROP TABLE permission_decision_command_before_100",
            "ALTER TABLE action_stop RENAME TO action_stop_before_100",
            "CREATE TABLE action_stop(\n stop_key TEXT PRIMARY KEY NOT NULL,\n source_action_id INTEGER UNIQUE,\n source_command_key TEXT UNIQUE,\n target_action_id INTEGER NOT NULL\n) STRICT, WITHOUT ROWID",
            "INSERT INTO action_stop(stop_key,source_action_id,source_command_key,target_action_id) SELECT stop_key,source_action_id,source_command_key,target_action_id FROM action_stop_before_100",
            "DROP TABLE action_stop_before_100",
            "ALTER TABLE action_stop_command RENAME TO action_stop_command_before_100",
            "CREATE TABLE action_stop_command(\n command_key TEXT PRIMARY KEY NOT NULL,\n action_id TEXT NOT NULL,\n resolution_position INTEGER\n) STRICT, WITHOUT ROWID",
            "INSERT INTO action_stop_command(command_key,action_id,resolution_position) SELECT command_key,action_id,resolution_position FROM action_stop_command_before_100",
            "DROP TABLE action_stop_command_before_100",
            "ALTER TABLE action_control_command RENAME TO action_control_command_before_100",
            "CREATE TABLE action_control_command(\n command_key TEXT PRIMARY KEY NOT NULL,\n action_id TEXT NOT NULL,\n selected_action_id INTEGER,\n selection TEXT,\n selection_position INTEGER\n) STRICT, WITHOUT ROWID",
            "INSERT INTO action_control_command(command_key,action_id,selected_action_id,selection,selection_position) SELECT command_key,action_id,selected_action_id,selection,selection_position FROM action_control_command_before_100",
            "DROP TABLE action_control_command_before_100",
            "CREATE INDEX message_admission_activity ON message_admission(session_ref,source_kind,admission_position)",
            "CREATE INDEX conversation_entry_activity_user ON conversation_entry(session_ref,entry_kind,source_kind,session_position)",
            "CREATE INDEX conversation_entry_activity_assistant ON conversation_entry(session_ref,entry_kind,session_position)",
            "CREATE INDEX action_stop_target ON action_stop(target_action_id)",
            "CREATE INDEX content_part_by_part ON content_part(part_content_id)",
            "CREATE INDEX session_obligation_parent ON session(parent_ref,obligation_since,session_ref) WHERE obligation_since IS NOT NULL",
            "CREATE INDEX session_forward_owed_message ON session_forward(target_ref,message_delivered)",
            "CREATE INDEX session_workspace_list ON session(workspace_digest,created_seq)",
            "CREATE INDEX session_creator ON session(creator_ref,session_ref)",
            "CREATE INDEX session_tab ON session(archive_seq,created_seq)",
            "CREATE UNIQUE INDEX turn_one_active_per_session ON turn(session_ref) WHERE outcome_code IS NULL",
            "CREATE INDEX turn_tool_continuation ON turn(operation_id) WHERE outcome_code IS NULL AND continuation_operation_id=operation_id",
            "CREATE INDEX message_admission_session_order ON message_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX message_admission_pending ON message_admission(admission_id,session_ref) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_session_pending ON message_admission(session_ref,admission_id) WHERE turn_id IS NULL",
            "CREATE INDEX message_admission_person ON message_admission(session_ref,admission_position) WHERE source_kind=1",
            "CREATE INDEX message_admission_unpositioned ON message_admission(session_ref) WHERE admission_position IS NULL",
            "CREATE INDEX message_admission_position ON message_admission(session_ref,admission_position)",
            "CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)",
            "CREATE INDEX session_revision_instructions ON session_revision(session_ref,instructions_content_id)",
            "CREATE INDEX session_revision_output_schema ON session_revision(session_ref,output_schema_content_id)",
            "CREATE INDEX session_stop_exclusion ON session_stop(session_ref,admission_cutoff,position)",
            "CREATE INDEX session_stop_unpositioned ON session_stop(session_ref) WHERE position IS NULL",
            "CREATE INDEX session_stop_position ON session_stop(session_ref,position)",
            "CREATE INDEX session_stop_turn ON session_stop(selected_turn_id)",
            "CREATE INDEX session_parent ON session(parent_ref) WHERE parent_ref IS NOT NULL",
            "CREATE INDEX session_stop_open ON session_stop_owed(settled,child_ref)",
            "CREATE INDEX session_forward_message ON session_forward(message_delivered,source_id)",
            "CREATE INDEX session_forward_open ON session_forward(forward_id) WHERE position IS NULL",
            "CREATE INDEX session_forward_feed ON session_forward(target_ref,position)",
            "CREATE INDEX action_operation_session_order ON action_operation(session_ref,action_id)",
            "CREATE UNIQUE INDEX action_operation_sender_handle ON action_operation(sender_handle) WHERE sender_handle IS NOT NULL",
            "CREATE INDEX action_operation_acceptance ON action_operation(session_ref,acceptance_position)",
            "CREATE INDEX action_operation_session_results ON action_operation(session_ref,parent_operation_id,acceptance_position) WHERE acceptance_position IS NOT NULL AND background_position IS NULL",
            "CREATE INDEX action_operation_approval ON action_operation(session_ref,approval_position) WHERE approval_position IS NOT NULL",
            "CREATE INDEX action_operation_unaccepted ON action_operation(session_ref) WHERE acceptance_position IS NULL",
            "CREATE INDEX action_operation_executable ON action_operation(action_id) WHERE authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0",
            "CREATE INDEX action_operation_unresolved_attempt ON action_operation(action_id) WHERE resolution_code IS NULL AND attempt_ordinal=1",
            "CREATE INDEX action_operation_indeterminate ON action_operation(session_ref,parent_operation_id,call_ordinal) WHERE resolution_code='indeterminate'",
            "CREATE INDEX model_tool_call_session_order ON model_tool_call(session_ref,operation_id,call_ordinal)",
            "CREATE INDEX model_tool_call_session_results ON model_tool_call(session_ref,operation_id,acceptance_position) WHERE acceptance_position IS NOT NULL",
            "CREATE INDEX model_tool_call_acceptance ON model_tool_call(session_ref,acceptance_position) WHERE acceptance_position IS NOT NULL",
            "CREATE INDEX model_operation_retry_due ON model_operation(retry_due_at_ms,operation_id) WHERE resolution_code IS NULL AND attempt_ordinal<4",
            "CREATE INDEX model_operation_retry_exhausted ON model_operation(operation_id) WHERE resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=4",
            "CREATE INDEX model_operation_session_history ON model_operation(session_ref,operation_id)",
            "CREATE INDEX action_operation_background ON action_operation(session_ref,background_position)",
            "CREATE INDEX action_operation_background_results ON action_operation(session_ref,parent_operation_id,background_position) WHERE background_position IS NOT NULL",
            "CREATE INDEX action_operation_background_ready ON action_operation(parent_operation_id,action_id) WHERE background_position IS NOT NULL AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0",
            "CREATE INDEX action_operation_awaiting ON action_operation(session_ref,action_id) WHERE authorized=0 AND resolution_code IS NULL",
            "CREATE INDEX model_operation_turn_history ON model_operation(turn_id,operation_id)",
            "CREATE INDEX session_change_refused_operation ON session_change(refused_operation_id,session_ref,revision)",
            "CREATE UNIQUE INDEX model_operation_effort_source ON model_operation(operation_id,session_ref,effort_source_revision)",
            "CREATE INDEX model_operation_admission ON model_operation(session_ref,admission_position)",
            "CREATE INDEX model_operation_context_history ON model_operation(session_ref,admission_position) WHERE (resolution_code='answer' OR resolution_code='compacted' OR resolution_code='tool_proposals')",
            "CREATE INDEX model_operation_compaction_bases ON model_operation(session_ref,admission_position) WHERE purpose=1 AND resolution_code='compacted'",
            "CREATE INDEX conversation_entry_history ON conversation_entry(session_ref,session_position)",
            "CREATE INDEX model_output_history ON model_output_item(session_ref,session_position)",
            "CREATE INDEX model_output_call_history ON model_output_item(session_ref,session_position) WHERE item_kind=3",
            "CREATE INDEX model_output_hosted_history ON model_output_item(session_ref,session_position) WHERE item_kind=5",
            "CREATE INDEX model_output_compaction_history ON model_output_item(session_ref,session_position) WHERE item_kind=4",
            "CREATE INDEX model_output_compaction_anchor ON model_output_item(operation_id,item_ordinal) WHERE item_kind=4",
            "CREATE INDEX turn_session_latest ON turn(session_ref,turn_id DESC)",
            "CREATE INDEX turn_unpositioned ON turn(session_ref) WHERE (outcome_code IS NULL)!=(outcome_position IS NULL)",
            "CREATE INDEX turn_outcome_unpositioned ON turn(session_ref) WHERE outcome_position IS NULL",
            "CREATE INDEX turn_outcome_position ON turn(session_ref,outcome_position)",
        },
        .mysql = &.{"DO 0"},
    },
    // A refused effort change keeps the provider's report as a code and a message with cut flags in a side table, as a failed Turn
    // does since 99. The table has no CHECK or FOREIGN KEY, so it reads the same in the strict and the plain form of a SQLite Store.
    // `session_change.provider_text` stays for a later format to drop (a drop ships a release after its replacement): new refusals
    // write '' there, and the line saved before 101 becomes the message with no code, where a "…" at its end becomes the cut flag
    // instead (#2282 W7).
    .{
        .from = 100,
        .sqlite = &.{
            "CREATE TABLE session_change_report(\n session_ref TEXT NOT NULL,\n position INTEGER NOT NULL,\n ordinal INTEGER NOT NULL,\n report_code TEXT,\n report_message TEXT,\n report_code_cut INTEGER NOT NULL DEFAULT 0,\n report_message_cut INTEGER NOT NULL DEFAULT 0,\n PRIMARY KEY(session_ref,position,ordinal)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_change_report(session_ref,position,ordinal,report_message,report_message_cut) SELECT session_ref,position,ordinal,CASE WHEN length(CAST(provider_text AS BLOB))>3 AND substr(CAST(provider_text AS BLOB),-3)=x'e280a6' THEN CAST(substr(CAST(provider_text AS BLOB),1,length(CAST(provider_text AS BLOB))-3) AS TEXT) ELSE provider_text END,length(CAST(provider_text AS BLOB))>3 AND substr(CAST(provider_text AS BLOB),-3)=x'e280a6' FROM session_change WHERE provider_text IS NOT NULL AND length(CAST(provider_text AS BLOB))>0",
        },
        .mysql = &.{
            "CREATE TABLE session_change_report(\n session_ref VARCHAR(6) NOT NULL,\n position BIGINT NOT NULL,\n ordinal BIGINT NOT NULL,\n report_code LONGTEXT,\n report_message LONGTEXT,\n report_code_cut BIGINT NOT NULL DEFAULT 0,\n report_message_cut BIGINT NOT NULL DEFAULT 0,\n PRIMARY KEY(session_ref,position,ordinal)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO session_change_report(session_ref,position,ordinal,report_message,report_message_cut) SELECT session_ref,position,ordinal,CONVERT(CASE WHEN OCTET_LENGTH(provider_text)>3 AND RIGHT(CAST(provider_text AS BINARY),3)=0xE280A6 THEN SUBSTRING(CAST(provider_text AS BINARY),1,OCTET_LENGTH(provider_text)-3) ELSE CAST(provider_text AS BINARY) END USING utf8mb4),OCTET_LENGTH(provider_text)>3 AND RIGHT(CAST(provider_text AS BINARY),3)=0xE280A6 FROM session_change WHERE provider_text IS NOT NULL AND OCTET_LENGTH(provider_text)>0",
        },
    },
    // MySQL reaches the plain form: each CHECK and FOREIGN KEY is dropped by the name MySQL gave it, and the index MySQL made for each foreign key stays. SQLite reached it at 100.
    .{
        .from = 101,
        .sqlite = &.{},
        .mysql = &.{
            "SET @rui_plain_gcml=@@SESSION.group_concat_max_len",
            "SET SESSION group_concat_max_len=1048576",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE action_control_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='action_control_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE action_operation ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='action_operation' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE action_stop ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='action_stop' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE action_stop_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='action_stop_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE action_value ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='action_value' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE content ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='content' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE content_chunk ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='content_chunk' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE content_part ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='content_part' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE conversation_entry ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='conversation_entry' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE core_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='core_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE host_tool_set ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='host_tool_set' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE hosted_target ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='hosted_target' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE message_admission ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='message_admission' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE message_skill ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='message_skill' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_catalog_source ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_catalog_source' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_fact ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_fact' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_interruption_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_interruption_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_operation ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_operation' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_output_item ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_output_item' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_output_part ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_output_part' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE model_tool_call ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='model_tool_call' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE permission_decision_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='permission_decision_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_archive_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_archive_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_change ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_change' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_forward ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_forward' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_pin ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_pin' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_pin_command ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_pin_command' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_revision ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_revision' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_skill_catalog ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_skill_catalog' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_stop ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_stop' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE session_stop_owed ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='session_stop_owed' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE store_meta ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='store_meta' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE store_owner ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='store_owner' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE tool_record ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='tool_record' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE tool_set ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='tool_set' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE tool_set_member ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='tool_set_member' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "SET @rui_plain=(SELECT COALESCE(CONCAT('ALTER TABLE turn ',GROUP_CONCAT(IF(CONSTRAINT_TYPE='CHECK','DROP CHECK `','DROP FOREIGN KEY `'),REPLACE(CONSTRAINT_NAME,'`','``'),'`' ORDER BY CONSTRAINT_TYPE,CONSTRAINT_NAME SEPARATOR ',')),'DO 0') FROM information_schema.TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=DATABASE() AND TABLE_NAME='turn' AND CONSTRAINT_TYPE IN ('CHECK','FOREIGN KEY'))",
            "PREPARE rui_plain FROM @rui_plain",
            "EXECUTE rui_plain",
            "DEALLOCATE PREPARE rui_plain",
            "SET SESSION group_concat_max_len=@rui_plain_gcml",
            "SET @rui_plain=NULL,@rui_plain_gcml=NULL",
        },
    },
    // AGENTS.md files a Session captured wait in agents_md_capture until the next assistant-response request projects each as a
    // Conversation entry naming its capture (`source_capture_sequence`). Plain SQLite Stores check exact table SQL, so the column
    // rebuilds conversation_entry.
    .{
        .from = 102,
        .sqlite = &.{
            "CREATE TABLE agents_md_capture(\n session_ref TEXT NOT NULL,\n sequence INTEGER NOT NULL,\n directory TEXT NOT NULL,\n directory_digest BLOB NOT NULL,\n content_id INTEGER NOT NULL,\n source_admission_id INTEGER NOT NULL,\n recorded_at INTEGER NOT NULL,\n PRIMARY KEY(session_ref,sequence)\n) STRICT, WITHOUT ROWID",
            "CREATE INDEX agents_md_capture_directory ON agents_md_capture(session_ref,directory_digest)",
            "ALTER TABLE conversation_entry RENAME TO conversation_entry_before_103",
            "CREATE TABLE conversation_entry(\n session_ref TEXT NOT NULL,\n entry_ordinal INTEGER NOT NULL,\n session_position INTEGER NOT NULL,\n entry_kind INTEGER NOT NULL,\n turn_id INTEGER,\n source_admission_id INTEGER UNIQUE,\n source_kind INTEGER,\n source_revision INTEGER,\n source_catalog_position INTEGER,\n source_skill_admission_id INTEGER,\n source_skill_position INTEGER,\n source_operation_id INTEGER,\n source_item_ordinal INTEGER,\n content_id INTEGER NOT NULL,\n recorded_at INTEGER NOT NULL,\n source_capture_sequence INTEGER,\n PRIMARY KEY(session_ref,entry_ordinal),\n UNIQUE(session_ref,session_position),\n UNIQUE(session_ref,source_revision),\n UNIQUE(session_ref,source_catalog_position),\n UNIQUE(source_skill_admission_id,source_skill_position),\n UNIQUE(session_ref,source_capture_sequence)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry_before_103",
            "DROP TABLE conversation_entry_before_103",
            "CREATE INDEX conversation_entry_activity_user ON conversation_entry(session_ref,entry_kind,source_kind,session_position)",
            "CREATE INDEX conversation_entry_activity_assistant ON conversation_entry(session_ref,entry_kind,session_position)",
            "CREATE INDEX conversation_entry_history ON conversation_entry(session_ref,session_position)",
        },
        .mysql = &.{
            "CREATE TABLE agents_md_capture(\n session_ref VARCHAR(6) NOT NULL,\n sequence BIGINT NOT NULL,\n directory TEXT NOT NULL,\n directory_digest VARBINARY(32) NOT NULL,\n content_id BIGINT NOT NULL,\n source_admission_id BIGINT NOT NULL,\n recorded_at BIGINT NOT NULL,\n PRIMARY KEY(session_ref,sequence),\n KEY(content_id),\n KEY(source_admission_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "CREATE INDEX agents_md_capture_directory ON agents_md_capture(session_ref,directory_digest)",
            "ALTER TABLE conversation_entry ADD COLUMN source_capture_sequence BIGINT AFTER recorded_at, ADD UNIQUE(session_ref,source_capture_sequence)",
        },
    },
    // A capture belongs to its Session, not to the door that found it: a Bash call's capture has no Message to name, and
    // nothing read source_admission_id. SQLite keeps exact table SQL, so the column's removal rebuilds the table.
    .{
        .from = 103,
        .sqlite = &.{
            "ALTER TABLE agents_md_capture RENAME TO agents_md_capture_before_104",
            "CREATE TABLE agents_md_capture(\n session_ref TEXT NOT NULL,\n sequence INTEGER NOT NULL,\n directory TEXT NOT NULL,\n directory_digest BLOB NOT NULL,\n content_id INTEGER NOT NULL,\n recorded_at INTEGER NOT NULL,\n PRIMARY KEY(session_ref,sequence)\n) STRICT, WITHOUT ROWID",
            "INSERT INTO agents_md_capture(session_ref,sequence,directory,directory_digest,content_id,recorded_at) SELECT session_ref,sequence,directory,directory_digest,content_id,recorded_at FROM agents_md_capture_before_104",
            "DROP TABLE agents_md_capture_before_104",
            "CREATE INDEX agents_md_capture_directory ON agents_md_capture(session_ref,directory_digest)",
        },
        .mysql = &.{
            "ALTER TABLE agents_md_capture DROP COLUMN source_admission_id",
        },
    },
    .{
        .from = 104,
        .sqlite = &.{
            "CREATE TABLE session_compaction_choice(\n session_ref TEXT PRIMARY KEY NOT NULL,\n default_derived INTEGER NOT NULL\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "CREATE TABLE session_compaction_choice(\n session_ref VARCHAR(6) NOT NULL,\n default_derived TINYINT NOT NULL,\n PRIMARY KEY(session_ref)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 105,
        .sqlite = &.{
            "CREATE TABLE session_admission(\n admission_id INTEGER PRIMARY KEY NOT NULL,\n session_ref TEXT NOT NULL,\n command_key TEXT NOT NULL UNIQUE,\n turn_id INTEGER,\n admitted_at INTEGER NOT NULL,\n retry_turn_id INTEGER UNIQUE,\n UNIQUE(session_ref,admission_id)\n) STRICT",
            "INSERT INTO session_admission(admission_id,session_ref,command_key,turn_id,admitted_at) SELECT admission_id,session_ref,command_key,turn_id,admitted_at FROM message_admission",
            "CREATE INDEX message_admission_session_id ON message_admission(session_ref,admission_id)",
            "CREATE INDEX session_admission_session_order ON session_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX session_admission_pending ON session_admission(admission_id,session_ref) WHERE turn_id IS NULL",
            "CREATE INDEX session_admission_session_pending ON session_admission(session_ref,admission_id) WHERE turn_id IS NULL",
        },
        .mysql = &.{
            "CREATE TABLE session_admission(\n admission_id BIGINT NOT NULL,\n session_ref VARCHAR(6) NOT NULL,\n command_key VARCHAR(128) NOT NULL,\n turn_id BIGINT,\n admitted_at BIGINT NOT NULL,\n retry_turn_id BIGINT,\n session_admission_pending_lead BIGINT GENERATED ALWAYS AS (CASE WHEN turn_id IS NULL THEN admission_id END) STORED,\n session_admission_session_pending_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN turn_id IS NULL THEN session_ref END) STORED,\n PRIMARY KEY(admission_id),\n UNIQUE(command_key),\n UNIQUE(retry_turn_id),\n UNIQUE(session_ref,admission_id),\n KEY(turn_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
            "INSERT INTO session_admission(admission_id,session_ref,command_key,turn_id,admitted_at) SELECT admission_id,session_ref,command_key,turn_id,admitted_at FROM message_admission",
            "CREATE INDEX message_admission_session_id ON message_admission(session_ref,admission_id)",
            "CREATE INDEX session_admission_session_order ON session_admission(session_ref,turn_id,admission_id)",
            "CREATE INDEX session_admission_pending ON session_admission(session_admission_pending_lead,session_ref)",
            "CREATE INDEX session_admission_session_pending ON session_admission(session_admission_session_pending_lead,admission_id)",
        },
    },
    .{
        .from = 106,
        .sqlite = &.{
            "CREATE TABLE corpus_publication(key INTEGER PRIMARY KEY, session_ref TEXT NOT NULL, position INTEGER NOT NULL, kind INTEGER NOT NULL, UNIQUE(session_ref,position)) STRICT",
            "CREATE TABLE corpus_checkpoint(slot INTEGER PRIMARY KEY CHECK(slot=1), generation TEXT NOT NULL, indexed INTEGER NOT NULL, initial INTEGER NOT NULL, field INTEGER NOT NULL, byte_offset INTEGER NOT NULL, chunk INTEGER NOT NULL, skipping INTEGER NOT NULL) STRICT",
            "CREATE VIRTUAL TABLE corpus_fts USING fts5(body, field UNINDEXED, part UNINDEXED, byte_offset UNINDEXED, linked, tokenize='ascii')",
            "INSERT INTO corpus_checkpoint VALUES(1,lower(hex(randomblob(16))),0,0,0,0,0,0)",
            "INSERT INTO corpus_publication(session_ref,position,kind) SELECT session_ref,position,kind FROM (SELECT m.session_ref,m.admission_position AS position,1 AS kind,a.admitted_at AS time FROM message_admission m JOIN session_admission a ON a.admission_id=m.admission_id AND a.session_ref=m.session_ref WHERE m.source_kind=1 AND m.admission_position IS NOT NULL UNION ALL SELECT session_ref,session_position,2,recorded_at FROM conversation_entry WHERE entry_kind=3 UNION ALL SELECT item.session_ref,item.session_position,3,op.resolved_at FROM model_output_item item JOIN model_operation op USING(operation_id) WHERE item.item_kind IN (3,5)) ORDER BY time,session_ref,position",
            "UPDATE corpus_checkpoint SET initial=coalesce((SELECT max(key) FROM corpus_publication),0)",
        },
        .mysql = &.{},
    },
    .{
        .from = 107,
        .sqlite = &.{
            "CREATE TABLE action_task(\n action_id INTEGER PRIMARY KEY NOT NULL,\n server TEXT NOT NULL,\n task_id TEXT NOT NULL,\n ttl_ms INTEGER,\n poll_interval_ms INTEGER,\n handed_at INTEGER NOT NULL\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "CREATE TABLE action_task(\n action_id BIGINT NOT NULL,\n server TEXT NOT NULL,\n task_id TEXT NOT NULL,\n ttl_ms BIGINT,\n poll_interval_ms BIGINT,\n handed_at BIGINT NOT NULL,\n PRIMARY KEY(action_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 108,
        .sqlite = &.{
            "CREATE TABLE history_import(\n import_id INTEGER PRIMARY KEY NOT NULL,\n session_ref TEXT NOT NULL UNIQUE,\n source_system TEXT NOT NULL,\n source_version TEXT NOT NULL,\n source_id TEXT NOT NULL,\n transcript_version INTEGER NOT NULL,\n next_ordinal INTEGER NOT NULL,\n lost_calls INTEGER NOT NULL,\n dropped_reasoning INTEGER NOT NULL,\n begun_at INTEGER NOT NULL,\n sealed_at INTEGER,\n UNIQUE(source_system,source_id)\n) STRICT",
        },
        .mysql = &.{
            "CREATE TABLE history_import(\n import_id BIGINT NOT NULL,\n session_ref VARCHAR(6) NOT NULL,\n source_system VARCHAR(64) NOT NULL,\n source_version TEXT NOT NULL,\n source_id VARCHAR(256) NOT NULL,\n transcript_version BIGINT NOT NULL,\n next_ordinal BIGINT NOT NULL,\n lost_calls BIGINT NOT NULL,\n dropped_reasoning BIGINT NOT NULL,\n begun_at BIGINT NOT NULL,\n sealed_at BIGINT,\n PRIMARY KEY(import_id),\n UNIQUE(session_ref),\n UNIQUE(source_system,source_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 109,
        .sqlite = &.{
            // Host-written compaction instructions (#1650) are a Session setting kept beside the revision it belongs to.
            "CREATE TABLE session_compaction_instructions(\n session_ref TEXT NOT NULL,\n revision INTEGER NOT NULL,\n content_id INTEGER,\n PRIMARY KEY(session_ref,revision)\n) STRICT, WITHOUT ROWID",
            // A strict Store's field CHECK is generated from revision_fields, so the new tag rebuilds session_change.
            "ALTER TABLE session_change RENAME TO session_change_before_110",
            "CREATE TABLE session_change(\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n position INTEGER NOT NULL CHECK(position>0),\n ordinal INTEGER NOT NULL CHECK(ordinal>=0),\n revision INTEGER NOT NULL CHECK(revision>1),\n field TEXT NOT NULL CHECK((field='provider' OR field='model' OR field='instructions' OR field='tools' OR field='loaded_tools' OR field='permission_mode' OR field='output_schema' OR field='compaction_trigger' OR field='output_reservation' OR field='reasoning_effort' OR field='label' OR field='reasoning_effort_refused' OR field='app_tools' OR field='compaction_instructions')),\n changed_at INTEGER NOT NULL CHECK(changed_at>0),\n provider_text TEXT CHECK(provider_text IS NULL OR length(CAST(provider_text AS BLOB))<=520),\n refused_operation_id INTEGER,\n PRIMARY KEY(session_ref,position,ordinal),\n UNIQUE(session_ref,revision,field),\n FOREIGN KEY(session_ref,revision) REFERENCES session_revision(session_ref,revision),\n FOREIGN KEY(refused_operation_id,session_ref,revision) REFERENCES model_operation(operation_id,session_ref,effort_source_revision),\n CHECK((field='reasoning_effort_refused')=(provider_text IS NOT NULL)),\n CHECK((field='reasoning_effort_refused')=(refused_operation_id IS NOT NULL))\n) STRICT, WITHOUT ROWID",
            "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at,provider_text,refused_operation_id) SELECT session_ref,position,ordinal,revision,field,changed_at,provider_text,refused_operation_id FROM session_change_before_110",
            "DROP TABLE session_change_before_110",
            "CREATE INDEX session_change_refused_operation ON session_change(refused_operation_id,session_ref,revision)",
        },
        .mysql = &.{
            "CREATE TABLE session_compaction_instructions(\n session_ref VARCHAR(6) NOT NULL,\n revision BIGINT NOT NULL,\n content_id BIGINT,\n PRIMARY KEY(session_ref,revision),\n KEY(content_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
    .{
        .from = 110,
        .sqlite = &.{
            "CREATE INDEX model_output_reasoning_history ON model_output_item(session_ref,session_position) WHERE item_kind=1",
        },
        .mysql = &.{
            "ALTER TABLE model_output_item ADD COLUMN model_output_reasoning_history_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN item_kind=1 THEN session_ref END) STORED AFTER model_output_compaction_history_lead, ADD INDEX model_output_reasoning_history(model_output_reasoning_history_lead,session_position)",
        },
    },
    // An imported call keeps the tool its source named under the imported owner. SQLite keeps exact table SQL, so a strict
    // Store rebuilds tool_record to take the wider owner CHECK; a plain one copies it unchanged. MySQL Stores are plain.
    .{
        .from = 111,
        .sqlite = &.{
            "ALTER TABLE tool_record RENAME TO tool_record_before_112",
            "CREATE TABLE tool_record(\n tool_record_id INTEGER PRIMARY KEY NOT NULL,\n name TEXT NOT NULL,\n remote_name TEXT NOT NULL,\n owner TEXT NOT NULL,\n server TEXT NOT NULL,\n replay TEXT NOT NULL,\n restart_limit INTEGER NOT NULL,\n wait_ms INTEGER NOT NULL,\n description_content_id INTEGER NOT NULL,\n input_schema_content_id INTEGER NOT NULL,\n UNIQUE(name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id)\n) STRICT",
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) SELECT tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id FROM tool_record_before_112",
            "DROP TABLE tool_record_before_112",
            "CREATE TABLE history_import_turn(\n turn_id INTEGER PRIMARY KEY NOT NULL,\n import_id INTEGER NOT NULL\n) STRICT, WITHOUT ROWID",
        },
        .mysql = &.{
            "CREATE TABLE history_import_turn(\n turn_id BIGINT NOT NULL,\n import_id BIGINT NOT NULL,\n PRIMARY KEY(turn_id),\n KEY(import_id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        },
    },
};

comptime {
    if (schema_version < migration_baseline) @compileError("schema_version is below migration_baseline");
    for (migrations, 0..) |step, position| {
        const expected = migration_baseline + position;
        if (step.from != expected) @compileError(std.fmt.comptimePrint(
            "migrations: step {d} moves from {d}; the step after {d} must move from {d}",
            .{ position, step.from, expected -| 1, expected },
        ));
        if (step.from >= schema_version) @compileError(std.fmt.comptimePrint(
            "migrations: the step from {d} moves past schema_version {d}: set schema_version to {d} and append its bootstrap_digests row, or drop the step",
            .{ step.from, schema_version, step.from + 1 },
        ));
    }
    if (migrations.len < schema_version - migration_baseline) @compileError(std.fmt.comptimePrint(
        "migrations: schema_version is {d}, and no step moves a Store from {d}: append .{{ .from = {d}, .sqlite = ..., .mysql = ... }}",
        .{ schema_version, migration_baseline + migrations.len, migration_baseline + migrations.len },
    ));
}

const mysql_migration_metadata = "UPDATE store_meta SET meta_value='" ++ format_text ++ "' WHERE meta_key='format';\n";

const MysqlMigrations = struct {
    script: [:0]const u8,
    starts: [schema_version - migration_baseline + 1]usize,
};

pub fn mysqlMigration(comptime from: u32) [:0]const u8 {
    return comptime blk: {
        if (from < migration_baseline or from - migration_baseline >= migrations.len)
            @compileError(std.fmt.comptimePrint("migrations: no step moves a Store from {d}", .{from}));
        const index = from - migration_baseline;
        if (rsql.generatedSchema()) |generated| {
            const starts = generated.mysql_migration_starts;
            const end = if (index + 1 == starts.len - 1) starts[index + 1] - mysql_migration_metadata.len else starts[index + 1];
            const terminated = generated.mysql_migration[starts[index]..end] ++ "\x00";
            break :blk terminated[0 .. terminated.len - 1 :0];
        }
        var text: []const u8 = "";
        for (migrations[index].mysql) |statement| text = text ++ statement ++ ";\n";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

pub fn mysqlMigrationFrom(from: u64) ?[:0]const u8 {
    if (from < migration_baseline or from > schema_version) return null;
    const migration = comptime mysqlMigrations();
    const start = migration.starts[@intCast(from - migration_baseline)];
    std.debug.assert(start <= migration.script.len);
    // Zig's x86 backend mischecks the terminator when reslicing a sentinel
    // slice with a runtime start. The checked pointer range includes it.
    return migration.script.ptr[start..migration.script.len :0];
}

fn mysqlMigrations() MysqlMigrations {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk .{
            .script = generated.mysql_migration,
            .starts = generated.mysql_migration_starts,
        };
        var starts: [schema_version - migration_baseline + 1]usize = undefined;
        var script: []const u8 = "";
        for (migrations, starts[0..migrations.len]) |step, *start| {
            start.* = script.len;
            script = script ++ mysqlMigration(step.from);
        }
        if (migrations.len != 0) script = script ++ mysql_migration_metadata;
        starts[migrations.len] = script.len;
        const terminated = script ++ "\x00";
        break :blk .{ .script = terminated[0..script.len :0], .starts = starts };
    };
}

test "SH-8 MySQL schema export emits bootstrap and requested migrations" {
    var bootstrap_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bootstrap_output.deinit();
    for (objects(.mysql)) |object| {
        try bootstrap_output.writer.writeAll(object.sql);
        try bootstrap_output.writer.writeAll(";\n");
    }
    try std.testing.expectEqualStrings(bootstrap_output.written(), ddl(.mysql));
    inline for (migrations) |step| {
        var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        for (step.mysql) |statement| {
            try expected.writer.writeAll(statement);
            try expected.writer.writeAll(";\n");
        }
        try std.testing.expectEqualStrings(expected.written(), mysqlMigration(step.from));
    }
    for (migration_baseline..schema_version + 1) |from| {
        var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        inline for (migrations) |step| {
            if (step.from >= from) for (step.mysql) |statement| {
                try expected.writer.writeAll(statement);
                try expected.writer.writeAll(";\n");
            };
        }
        if (from < schema_version) try expected.writer.print(
            "UPDATE store_meta SET meta_value='{d}' WHERE meta_key='format';\n",
            .{schema_version},
        );
        try std.testing.expectEqualStrings(expected.written(), mysqlMigrationFrom(@intCast(from)).?);
    }
    try std.testing.expectEqualStrings("", mysqlMigrationFrom(schema_version).?);
    try std.testing.expect(mysqlMigrationFrom(migration_baseline - 1) == null);
    try std.testing.expect(mysqlMigrationFrom(schema_version + 1) == null);
    try std.testing.expect(mysqlMigrationFrom(std.math.maxInt(u64)) == null);
}

const catalog = @import("catalog.zig");
const rules = @import("rules/rule.zig");
pub const retryAllowanceOpen = catalog.retryAllowanceOpen;
pub const retryExhausted = catalog.retryExhausted;
pub const oneOf = catalog.oneOf;
pub const accepted_resolutions = catalog.accepted_resolutions;
pub const resolutionIs = catalog.resolutionIs;
pub const Octets = catalog.Octets;
pub const Range = catalog.Range;
pub const ColumnType = catalog.ColumnType;
pub const Column = catalog.Column;
pub const Engines = catalog.Engines;
pub const ReadBy = catalog.ReadBy;
pub const ForeignKey = catalog.ForeignKey;
pub const Table = catalog.Table;
pub const Index = catalog.Index;
pub const tables = catalog.tables;
const references = catalog.references;
pub const indexes = catalog.indexes;

pub const MetaKey = catalog.MetaKey;
pub const MetaPresence = std.EnumSet(MetaKey);

const MetaSeed = struct {
    key: MetaKey,
    value: union(enum) { binding: u8, literal: []const u8, random_id },
};

pub fn metaSeed(comptime dialect: rsql.Dialect) []const MetaSeed {
    return comptime blk: {
        var seed: []const MetaSeed = &.{};
        for (std.enums.values(MetaKey)) |key| {
            const value: @FieldType(MetaSeed, "value") = switch (key) {
                .store_selector => .{ .binding = 1 },
                .format => .{ .literal = format_text },
                .store_id => if (dialect == .sqlite) .random_id else .{ .binding = 2 },
            };
            seed = seed ++ .{MetaSeed{ .key = key, .value = value }};
        }
        break :blk seed;
    };
}

pub fn drawStoreId(io: std.Io) [2 * store_id_bytes]u8 {
    var random: [store_id_bytes]u8 = undefined;
    io.random(&random);
    return std.fmt.bytesToHex(random, .lower);
}

pub fn writeMissingMeta(w: *std.Io.Writer, seen: MetaPresence, id: *const [2 * store_id_bytes]u8, selector: []const u8) !void {
    for (comptime metaSeed(.mysql)) |entry| {
        if (seen.contains(entry.key)) continue;
        const value = switch (entry.value) {
            .literal => |value| value,
            .binding => |binding| if (binding == 1) selector else id,
            .random_id => unreachable,
        };
        if (entry.key == .store_selector) {
            try w.writeAll("INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector',_utf8mb4 X'");
            try @import("mysql_literal.zig").writeHex(w, value);
            try w.writeAll("' COLLATE utf8mb4_0900_bin);");
            continue;
        }
        try w.print("INSERT INTO store_meta(meta_key,meta_value) VALUES('{s}','{s}');", .{ @tagName(entry.key), value });
    }
}

pub const content_chunk_bytes = catalog.content_chunk_bytes;

pub fn carriesSessions(comptime table: []const u8) bool {
    return comptime session_ownership.get(table) orelse @compileError("schema: no table named " ++ table);
}

const session_ownership = std.StaticStringMap(bool).initComptime(blk: {
    var entries: [tables.len]struct { []const u8, bool } = undefined;
    for (tables, &entries) |table, *entry| entry.* = .{ table.name, tableCarriesSessions(table) };
    break :blk entries;
});

pub const session_column_names = [_][]const u8{ "session_ref", "sender_session_ref" };

fn tableCarriesSessions(comptime table: Table) bool {
    if (std.mem.eql(u8, table.name, "model_interruption_command")) return false;
    for (table.columns) |column| if (contains(&session_column_names, column.name)) return true;
    return false;
}

pub fn lacks(comptime dialect: rsql.Dialect, comptime table: []const u8, comptime column: []const u8) bool {
    comptime {
        @setEvalBranchQuota(10_000);
        for (tables) |candidate| if (std.mem.eql(u8, candidate.name, table)) {
            for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return !each.engines.on(dialect);
        };
        return false;
    }
}

pub fn hasColumn(comptime table: []const u8, comptime column: []const u8) bool {
    comptime {
        @setEvalBranchQuota(10_000);
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return true;
            return false;
        }
        @compileError("schema: no table named " ++ table);
    }
}

pub fn sessionColumns(comptime table: []const u8) []const []const u8 {
    comptime {
        var columns: []const []const u8 = &.{};
        for (session_column_names) |column| {
            if (hasColumn(table, column)) columns = columns ++ .{column};
        }
        return columns;
    }
}

pub fn readByBoth(comptime table: []const u8) []const []const u8 {
    comptime {
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            var names: []const []const u8 = &.{};
            for (candidate.columns) |column| if (column.read_by == .both) {
                names = names ++ .{column.name};
            };
            if (names.len != 0 and sessionColumns(table).len != 2) @compileError("schema: only a table that names two Sessions reads a column by both: " ++ table);
            return names;
        }
        @compileError("schema: no table named " ++ table);
    }
}

/// The CHECK expression a column's own rules render to on an engine, null when it carries none.
/// The cross-column rules of a table, each as the expression its CHECK holds, in the order the catalog lists them.
pub fn tableRuleSql(comptime dialect: rsql.Dialect, comptime table: []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(100_000_000);
        const found = tables[tablePosition(&tables, table)];
        var texts: []const []const u8 = &.{};
        for (tableChecks(found)) |check| texts = texts ++ .{expression(dialect, found, check)};
        return texts;
    }
}

pub fn columnRuleSql(comptime dialect: rsql.Dialect, comptime table: []const u8, comptime column: Column) ?[]const u8 {
    comptime {
        const text = columnCheck(column) orelse return null;
        return expression(dialect, tables[tablePosition(&tables, table)], text);
    }
}

pub fn columnOf(comptime table: []const u8, comptime column: []const u8) Column {
    comptime {
        @setEvalBranchQuota(100_000);
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return each;
            @compileError("schema: no column " ++ column ++ " in " ++ table);
        }
        @compileError("schema: no table named " ++ table);
    }
}

pub fn isNullable(comptime table: []const u8, comptime column: []const u8) bool {
    comptime {
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return each.nullable;
            @compileError("schema: no column " ++ column ++ " in " ++ table);
        }
        @compileError("schema: no table named " ++ table);
    }
}

pub fn keys(comptime table: []const u8) []const []const []const u8 {
    comptime {
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            var found: []const []const []const u8 = &.{candidate.primary_key};
            found = found ++ candidate.uniques;
            for (indexes) |index| {
                if (index.unique and index.where == null and std.mem.eql(u8, index.table, table)) found = found ++ .{index.columns};
            }
            return found;
        }
        @compileError("schema: no table named " ++ table);
    }
}

pub const objects_quota = 120_000 * (tables.len + indexes.len);

pub fn hasIndex(comptime name: []const u8) bool {
    comptime {
        for (indexes) |index| if (std.mem.eql(u8, index.name, name)) return true;
        return false;
    }
}

/// The partial index named `name`, or null when no index has that name or it has no WHERE. rsql's
/// `@in_index` states the rows of exactly these indexes.
pub fn partialIndex(comptime name: []const u8) ?Index {
    comptime {
        for (indexes) |index| if (std.mem.eql(u8, index.name, name)) return if (index.where == null) null else index;
        return null;
    }
}

/// Whether the column `column` of table `table` admits NULL.
pub fn columnNullable(comptime table: []const u8, comptime column: []const u8) bool {
    comptime {
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            for (candidate.columns) |found| if (std.mem.eql(u8, found.name, column)) return found.nullable;
        }
        @compileError("schema: no column " ++ table ++ "." ++ column);
    }
}

/// The MySQL generated column that a `.leading` partial index is built on, as the DDL names it.
pub fn leadingColumnName(comptime index: Index) []const u8 {
    return leadingColumn(index);
}

/// One key part of a `.unique_when` partial index on MySQL: `predicate` (already rendered) decides whether
/// `column` is kept. The index DDL and rsql's `@in_index` both build their key parts with this function.
pub fn mysqlKeyPart(comptime predicate: []const u8, comptime column: []const u8) []const u8 {
    return "(CASE WHEN " ++ predicate ++ " THEN " ++ column ++ " END)";
}

const mysql_index_names: []const []const u8 = blk: {
    @setEvalBranchQuota(objects_quota);
    var names: []const []const u8 = &.{};
    for (objects(.mysql)) |object| if (object.kind == .index) {
        names = names ++ .{object.name};
    };
    break :blk names;
};

pub fn mysqlCanForceIndex(comptime name: []const u8) bool {
    comptime {
        @setEvalBranchQuota(objects_quota);
        return canForceMysqlIndex(&tables, &indexes, name) and contains(mysql_index_names, name);
    }
}

fn canForceMysqlIndex(comptime every: []const Table, comptime all_indexes: []const Index, comptime name: []const u8) bool {
    for (all_indexes) |index| {
        if (!std.mem.eql(u8, index.name, name)) continue;
        if (mysqlIndexForm(index)) |form| if (form != .plain_unique) return false;
        for (every) |table| {
            if (!std.mem.eql(u8, table.name, index.table)) continue;
            if (!table.engines.on(.mysql)) return false;
            for (index.columns) |part| {
                const column_name = indexColumn(part).name;
                const found = for (table.columns) |column| {
                    if (std.mem.eql(u8, column.name, column_name)) break column.engines.on(.mysql);
                } else false;
                if (!found) return false;
            }
            return index.columns.len != 0;
        }
        return false;
    }
    return false;
}

pub fn ddl(comptime dialect: rsql.Dialect) [:0]const u8 {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_ddl else generated.mysql_ddl;
        @setEvalBranchQuota(objects_quota);
        var text: []const u8 = "";
        for (objects(dialect)) |object| text = text ++ object.sql ++ ";\n";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

/// The DDL of one form: `strict` is the schema as it is stored; `plain` leaves out every FOREIGN KEY and CHECK, so a
/// database team can hold the tables, keys and indexes alone while the Host and `store check` hold the rules.
pub fn ddlIn(comptime dialect: rsql.Dialect, comptime form: Form) [:0]const u8 {
    if (form == .strict) return ddl(dialect);
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_plain_ddl else generated.mysql_plain_ddl;
        @setEvalBranchQuota(objects_quota);
        var text: []const u8 = "";
        for (plainObjects(dialect)) |object| text = text ++ object.sql ++ ";\n";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

fn onEngine(comptime all: []const Table, comptime dialect: rsql.Dialect) []const Table {
    comptime {
        var result: []const Table = &.{};
        for (all) |table| if (table.engines.on(dialect)) {
            var columns: []const Column = &.{};
            for (table.columns) |column| if (column.engines.on(dialect)) {
                columns = columns ++ .{column};
            };
            var kept = table;
            kept.columns = columns;
            result = result ++ .{kept};
        };
        return result;
    }
}

/// The schema values a collect build records, one separator between items; counted then filled, not grown by `++`.
fn joined(comptime items: []const []const u8, comptime separator: []const u8) []const u8 {
    comptime {
        var length: usize = 0;
        for (items, 0..) |item, position| length += item.len + if (position == 0) 0 else separator.len;
        var buffer: [length]u8 = undefined;
        var at: usize = 0;
        for (items, 0..) |item, position| {
            if (position != 0) {
                @memcpy(buffer[at..][0..separator.len], separator);
                at += separator.len;
            }
            @memcpy(buffer[at..][0..item.len], item);
            at += item.len;
        }
        const result = buffer;
        return &result;
    }
}

pub const Form = enum { strict, plain };

pub const Object = struct { kind: enum { table, index, foreign_key }, name: []const u8, sql: []const u8 };

pub fn objects(comptime dialect: rsql.Dialect) []const Object {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_objects else generated.mysql_objects;
        @setEvalBranchQuota(objects_quota);
        const result = renderedObjects(dialect, .strict);
        break :blk result;
    };
}

/// The plain form's objects: no CHECK, no FOREIGN KEY. Served from the statement table with the strict form's, rendered at comptime when the table is stale.
pub fn plainObjects(comptime dialect: rsql.Dialect) []const Object {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_plain_objects else generated.mysql_plain_objects;
        @setEvalBranchQuota(objects_quota);
        const result = renderedObjects(dialect, .plain);
        break :blk result;
    };
}

pub fn objectsIn(comptime dialect: rsql.Dialect, comptime form: Form) []const Object {
    return if (form == .strict) objects(dialect) else plainObjects(dialect);
}

fn renderedObjects(comptime dialect: rsql.Dialect, comptime form: Form) []const Object {
    comptime {
        if (dialect == .mysql) return switch (mysqlObjects(&tables, &indexes, form)) {
            .refused => |message| @compileError(message),
            .objects => |result| result,
        };
        var result: []const Object = &.{};
        for (onEngine(&tables, .sqlite)) |table| result = result ++ .{Object{ .kind = .table, .name = table.name, .sql = createTable(table, form) }};
        for (indexes) |index| result = result ++ .{Object{ .kind = .index, .name = index.name, .sql = createIndex(index) }};
        return result ++ &[_]Object{
            .{ .kind = .table, .name = "corpus_publication", .sql = corpus.publications },
            .{ .kind = .table, .name = "corpus_checkpoint", .sql = corpus.checkpoint(form == .strict) },
            .{ .kind = .table, .name = "corpus_fts", .sql = corpus.words },
        };
    }
}

pub const mysql_recursive_limit: u64 = blk: {
    var ids: u64 = 1;
    for (0..session_id.bytes) |_| ids = std.math.mul(u64, ids, session_id.alphabet.len) catch @compileError("Session ID domain exceeds MySQL recursion capacity");
    const limit = std.math.add(u64, ids, 1) catch @compileError("Session ID domain exceeds MySQL recursion capacity");
    if (limit > std.math.maxInt(u32)) @compileError("Session ID domain exceeds MySQL recursion capacity");
    break :blk limit;
};

pub const mysql_session = [_][:0]const u8{
    "SET NAMES utf8mb4 COLLATE utf8mb4_0900_bin",
    "SET SESSION sql_mode='ONLY_FULL_GROUP_BY,STRICT_ALL_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION,NO_BACKSLASH_ESCAPES'",
    std.fmt.comptimePrint("SET SESSION group_concat_max_len={d}", .{tool_name.max_offered_names_bytes}),
    std.fmt.comptimePrint("SET SESSION cte_max_recursion_depth={d}", .{mysql_recursive_limit}),
    "SET SESSION autocommit=1",
};

const MysqlObjects = union(enum) { refused: []const u8, objects: []const Object };

fn mysqlObjects(comptime every: []const Table, comptime all_indexes: []const Index, comptime form: Form) MysqlObjects {
    comptime {
        @setEvalBranchQuota(50_000 * (every.len + all_indexes.len));
        const all = onEngine(every, .mysql);
        var result: []const Object = &.{};
        var later: []const Object = &.{};
        for (all, 0..) |table, position| {
            var lines: []const []const u8 = &.{};
            var checks: []const []const u8 = &.{};
            for (table.columns) |column| {
                const column_type = switch (mysqlColumnType(all, all_indexes, table, column)) {
                    .refused => |message| return .{ .refused = message },
                    .type => |found| found,
                };
                lines = lines ++ .{" " ++ column.name ++ " " ++ column_type.name ++ (if (column.nullable) "" else " NOT NULL") ++
                    (if (column.default) |value| " DEFAULT " ++ value else "")};
                if (form == .strict) if (columnCheck(column)) |check| {
                    checks = checks ++ .{check};
                };
            }
            for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name) and mysqlIndexForm(index) == .leading) {
                const lead = indexColumn(index.columns[0]).name;
                const lead_type = switch (mysqlColumnType(all, all_indexes, table, columnNamed(table, lead))) {
                    .refused => |message| return .{ .refused = message },
                    .type => |found| found,
                };
                lines = lines ++ .{" " ++ leadingColumn(index) ++ " " ++ lead_type.name ++ " GENERATED ALWAYS AS (" ++ leadingValue(all, index) ++ ") STORED"};
            };
            var keys_of: []const []const []const u8 = &.{table.primary_key};
            keys_of = keys_of ++ table.uniques;
            for (table.foreign_keys) |key| keys_of = keys_of ++ .{key.columns};
            for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
                var names: []const []const u8 = &.{};
                for (index.columns) |column| names = names ++ .{indexColumn(column).name};
                keys_of = keys_of ++ .{names};
            };
            for (keys_of) |key| if (mysqlKeyError(all, all_indexes, table, key)) |message| return .{ .refused = message };
            lines = lines ++ .{" PRIMARY KEY(" ++ list(table.primary_key) ++ ")"};
            for (table.uniques) |unique| lines = lines ++ .{" UNIQUE(" ++ list(unique) ++ ")"};
            // A strict Store migrated to plain keeps these after DROP FOREIGN KEY, so a fresh plain one creates them.
            if (form == .plain) for (implicitForeignKeyIndexes(all_indexes, table)) |columns| {
                lines = lines ++ .{" KEY(" ++ list(columns) ++ ")"};
            };
            if (form == .strict) for (table.foreign_keys) |key| {
                const clause = "FOREIGN KEY(" ++ list(key.columns) ++ ") " ++ referenceClause(key);
                if (tablePosition(all, key.references) <= position) {
                    lines = lines ++ .{" " ++ clause};
                } else later = later ++ .{Object{ .kind = .foreign_key, .name = table.name ++ "(" ++ list(key.columns) ++ ")", .sql = "ALTER TABLE " ++ table.name ++ " ADD " ++ clause }};
            };
            if (form == .strict) {
                for (checks ++ tableChecks(table)) |check| lines = lines ++ .{" CHECK(" ++ expression(.mysql, table, check) ++ ")"};
            }
            result = result ++ .{Object{ .kind = .table, .name = table.name, .sql = "CREATE TABLE " ++ table.name ++ "(\n" ++ joinLines(lines) ++
                "\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin" }};
        }
        for (all_indexes) |index| result = result ++ .{Object{ .kind = .index, .name = index.name, .sql = createMysqlIndex(all, index) }};
        return .{ .objects = result ++ later };
    }
}

pub fn catalogSql(comptime database: []const u8) [:0]const u8 {
    return comptime blk: {
        @setEvalBranchQuota(objects_quota);
        var forced: []const u8 = "FALSE";
        for (indexes) |index| if (mysqlCanForceIndex(index.name)) {
            forced = forced ++ " OR (" ++ binary("TABLE_NAME") ++ "='" ++ index.table ++ "' AND " ++ binary("INDEX_NAME") ++ "='" ++ index.name ++ "')";
        };
        const in = "information_schema.";
        const text = "SELECT CONCAT('t '," ++ binary("TABLE_NAME") ++ ",' '," ++ binary("ENGINE") ++ ",' '," ++ binary("TABLE_COLLATION") ++ ") FROM " ++ in ++
            "TABLES WHERE TABLE_SCHEMA=" ++ database ++ " AND TABLE_TYPE='BASE TABLE'" ++
            " UNION ALL SELECT CONCAT('c '," ++ binary("TABLE_NAME") ++ ",' '," ++ binary("COLUMN_NAME") ++ ",' '," ++ binary("COLUMN_TYPE") ++ ",' '," ++ binary("IS_NULLABLE") ++
            ",' '," ++ binary("COALESCE(COLLATION_NAME,'-')") ++ ",IF(EXTRA IN ('STORED GENERATED','VIRTUAL GENERATED'),' generated','')) FROM " ++ in ++
            "COLUMNS WHERE TABLE_SCHEMA=" ++ database ++
            " UNION ALL SELECT CONCAT('i '," ++ binary("TABLE_NAME") ++ ",IF(MAX(NON_UNIQUE)=0,' u ',' n '),GROUP_CONCAT(" ++ binary("COALESCE(COLUMN_NAME,'*')") ++
            ",IF(SUB_PART IS NULL,'',CONCAT('(',SUB_PART,')')),CASE COLLATION WHEN 'A' THEN '' WHEN 'D' THEN ' desc' ELSE ' unordered' END," ++
            "IF(PACKED IS NULL,'',CONCAT(' packed='," ++ binary("PACKED") ++ ")) ORDER BY SEQ_IN_INDEX SEPARATOR ','),' '," ++ binary("MAX(INDEX_TYPE)") ++
            ",' '," ++ binary("MAX(IS_VISIBLE)") ++ ",IF(" ++ forced ++ ",CONCAT(' '," ++ binary("INDEX_NAME") ++ "),'')) FROM " ++ in ++ "STATISTICS WHERE TABLE_SCHEMA=" ++ database ++ " GROUP BY TABLE_NAME,INDEX_NAME" ++
            " UNION ALL SELECT CONCAT('f '," ++ binary("TABLE_NAME") ++ ",' ',GROUP_CONCAT(" ++ binary("COLUMN_NAME") ++ " ORDER BY ORDINAL_POSITION SEPARATOR ','),' '," ++
            binary("MAX(REFERENCED_TABLE_NAME)") ++ ",' ',GROUP_CONCAT(" ++ binary("REFERENCED_COLUMN_NAME") ++ " ORDER BY ORDINAL_POSITION SEPARATOR ',')) FROM " ++ in ++
            "KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=" ++ database ++ " AND REFERENCED_TABLE_NAME IS NOT NULL GROUP BY TABLE_NAME,CONSTRAINT_NAME" ++
            " UNION ALL SELECT CONCAT('k '," ++ binary("TABLE_NAME") ++ ",' ',COUNT(*)) FROM " ++ in ++ "TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=" ++ database ++
            " AND CONSTRAINT_TYPE='CHECK' GROUP BY TABLE_NAME";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

fn binary(comptime column: []const u8) []const u8 {
    return "CAST(" ++ column ++ " AS BINARY)";
}

pub fn catalogLineDigest(line: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(line);
}

pub fn catalogDigest(comptime form: Form) u64 {
    return comptime blk: {
        @setEvalBranchQuota(objects_quota);
        var sum: u64 = 0;
        for (catalogLines(&tables, &indexes, form)) |line| sum +%= catalogLineDigest(line);
        break :blk sum;
    };
}

pub fn catalogAdmits(observed: u64) bool {
    return observed == catalogDigest(.strict) or observed == catalogDigest(.plain);
}

comptime {
    if (catalogDigest(.strict) == catalogDigest(.plain)) @compileError("strict and plain MySQL catalogs must differ");
}

/// The key column lists the catalog holds for a table before any foreign key: primary key, uniques, then explicit indexes,
/// each part named as the MySQL catalog names it.
fn catalogKeyParts(comptime all_indexes: []const Index, comptime table: Table) []const []const []const u8 {
    comptime {
        @setEvalBranchQuota(50_000 * (all_indexes.len + 1));
        var parts: []const []const []const u8 = &.{table.primary_key};
        for (table.uniques) |unique| parts = parts ++ .{unique};
        for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
            var names: []const []const u8 = &.{};
            for (index.columns, 0..) |column, position| {
                const part = indexColumn(column);
                const order = if (part.order.len == 0) "" else " desc";
                names = names ++ .{switch (mysqlIndexForm(index) orelse MysqlIndexForm.plain_unique) {
                    .plain_unique => part.name ++ order,
                    .leading => (if (position == 0) leadingColumn(index) else part.name) ++ order,
                    .unique_when => "*" ++ order,
                }};
            }
            parts = parts ++ .{names};
        };
        return parts;
    }
}

/// The column lists of the implicit indexes MySQL makes for a table's foreign keys that the catalog keeps: a key an
/// earlier key or explicit key leads with is led, and a key that is a prefix of a longer implicit key is covered.
fn implicitForeignKeyIndexes(comptime all_indexes: []const Index, comptime table: Table) []const []const []const u8 {
    comptime {
        @setEvalBranchQuota(50_000 * (all_indexes.len + 1));
        var parts = catalogKeyParts(all_indexes, table);
        var implicit: []const []const []const u8 = &.{};
        for (table.foreign_keys) |key| {
            const led = for (parts) |index_parts| {
                if (index_parts.len >= key.columns.len and eqlList(index_parts[0..key.columns.len], key.columns)) break true;
            } else false;
            if (!led) {
                parts = parts ++ .{key.columns};
                implicit = implicit ++ .{key.columns};
            }
        }
        var kept: []const []const []const u8 = &.{};
        for (implicit) |index_parts| {
            const covered = for (implicit) |other| {
                if (other.len > index_parts.len and eqlList(other[0..index_parts.len], index_parts)) break true;
            } else false;
            if (!covered) kept = kept ++ .{index_parts};
        }
        return kept;
    }
}

fn catalogLines(comptime every: []const Table, comptime all_indexes: []const Index, comptime form: Form) []const []const u8 {
    comptime {
        @setEvalBranchQuota(50_000 * (every.len + all_indexes.len));
        const all = onEngine(every, .mysql);
        const collation = "utf8mb4_0900_bin";
        var lines: []const []const u8 = &.{};
        for (all) |table| {
            lines = lines ++ .{"t " ++ table.name ++ " InnoDB " ++ collation};
            var checks: usize = table.checks.len;
            for (table.columns) |column| {
                const found = mysqlColumnType(all, all_indexes, table, column).type;
                lines = lines ++ .{"c " ++ table.name ++ " " ++ column.name ++ " " ++ catalogType(found.name) ++ (if (column.nullable) " YES " else " NO ") ++ catalogCollation(found.name)};
                if (columnCheck(column) != null) checks += 1;
            }
            if (checks != 0 and form == .strict) lines = lines ++ .{std.fmt.comptimePrint("k {s} {d}", .{ table.name, checks })};
            for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name) and mysqlIndexForm(index) == .leading) {
                const found = mysqlColumnType(all, all_indexes, table, columnNamed(table, indexColumn(index.columns[0]).name)).type;
                lines = lines ++ .{"c " ++ table.name ++ " " ++ leadingColumn(index) ++ " " ++ catalogType(found.name) ++ " YES " ++ catalogCollation(found.name) ++ " generated"};
            };
            var flags: []const bool = &.{true};
            var forced_names: []const []const u8 = &.{""};
            for (table.uniques) |_| {
                flags = flags ++ .{true};
                forced_names = forced_names ++ .{""};
            }
            for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
                flags = flags ++ .{index.unique};
                forced_names = forced_names ++ .{if (canForceMysqlIndex(every, all_indexes, index.name)) " " ++ index.name else ""};
            };
            for (table.foreign_keys) |key| if (form == .strict) {
                lines = lines ++ .{"f " ++ table.name ++ " " ++ list(key.columns) ++ " " ++ key.references ++ " " ++ list(key.referenced)};
            };
            for (catalogKeyParts(all_indexes, table), flags, forced_names) |index_parts, unique, forced_name| {
                lines = lines ++ .{"i " ++ table.name ++ (if (unique) " u " else " n ") ++ list(index_parts) ++ " BTREE YES" ++ forced_name};
            }
            for (implicitForeignKeyIndexes(all_indexes, table)) |index_parts| {
                lines = lines ++ .{"i " ++ table.name ++ " n " ++ list(index_parts) ++ " BTREE YES"};
            }
        }
        return lines;
    }
}

pub fn catalogLinesForTesting(comptime form: Form) []const []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(objects_quota);
        break :blk catalogLines(&tables, &indexes, form);
    };
}

fn catalogType(comptime name: []const u8) []const u8 {
    var lower: [name.len]u8 = undefined;
    for (name, &lower) |byte, *out| out.* = std.ascii.toLower(byte);
    const result = lower;
    return &result;
}

fn catalogCollation(comptime name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "VARCHAR") or std.mem.endsWith(u8, name, "TEXT")) "utf8mb4_0900_bin" else "-";
}

const innodb_key_bytes = 3072;

fn mysqlKeyError(comptime all: []const Table, comptime all_indexes: []const Index, comptime table: Table, comptime key: []const []const u8) ?[]const u8 {
    var bytes: usize = 0;
    for (key) |name| bytes += switch (mysqlColumnType(all, all_indexes, table, columnNamed(table, name))) {
        .refused => 0,
        .type => |found| found.key_bytes,
    };
    if (bytes <= innodb_key_bytes) return null;
    return std.fmt.comptimePrint("schema: the key {s}({s}) is {d} bytes on MySQL, past InnoDB's {d}", .{ table.name, list(key), bytes, innodb_key_bytes });
}

const MysqlType = struct { name: []const u8, key_bytes: usize };
const MysqlColumnType = union(enum) { refused: []const u8, type: MysqlType };

fn mysqlColumnType(comptime all: []const Table, comptime all_indexes: []const Index, comptime table: Table, comptime column: Column) MysqlColumnType {
    comptime {
        for (table.foreign_keys) |key| for (key.columns, key.referenced) |name, referenced| if (std.mem.eql(u8, name, column.name)) {
            const parent = all[tablePosition(all, key.references)];
            return mysqlColumnType(all, all_indexes, parent, columnNamed(parent, referenced));
        };
        const keyed = mysqlKeyed(all, all_indexes, table, column.name);
        const octets, const text = switch (column.type) {
            .int => return .{ .type = .{ .name = "BIGINT", .key_bytes = 8 } },
            .flag => return .{ .type = .{ .name = "TINYINT", .key_bytes = 1 } },
            .tag => |values| {
                var longest: usize = 0;
                for (values) |value| longest = @max(longest, value.len);
                return .{ .type = .{ .name = std.fmt.comptimePrint("VARCHAR({d})", .{longest}), .key_bytes = 4 * longest } };
            },
            .text => |bound| .{ bound, true },
            .bytes => |bound| .{ bound, false },
        };
        if (octets) |bounds| return .{ .type = if (keyed) .{
            .name = std.fmt.comptimePrint("{s}({d})", .{ if (text) "VARCHAR" else "VARBINARY", bounds.max }),
            .key_bytes = if (text) 4 * bounds.max else bounds.max,
        } else .{
            .name = if (bounds.max <= 65_535) (if (text) "TEXT" else "BLOB") else if (text) "LONGTEXT" else "LONGBLOB",
            .key_bytes = 0,
        } };
        if (contains(&session_column_names, column.name) and tableCarriesSessions(table)) {
            const session = all[tablePosition(all, "session")];
            return mysqlColumnType(all, all_indexes, session, columnNamed(session, "session_ref"));
        }
        if (keyed) return .{ .refused = "schema: " ++ table.name ++ "." ++ column.name ++ " is in a key with no bound; MySQL keys only bounded values: give its type a .max" };
        return .{ .type = .{ .name = if (text) "LONGTEXT" else "LONGBLOB", .key_bytes = 0 } };
    }
}

fn mysqlKeyed(comptime all: []const Table, comptime all_indexes: []const Index, comptime table: Table, comptime name: []const u8) bool {
    comptime {
        if (contains(table.primary_key, name)) return true;
        for (table.uniques) |unique| if (contains(unique, name)) return true;
        for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
            for (index.columns) |column| if (std.mem.eql(u8, indexColumn(column).name, name)) return true;
        };
        for (all) |other| for (other.foreign_keys) |key| {
            if (std.mem.eql(u8, key.references, table.name) and contains(key.referenced, name)) return true;
        };
        return false;
    }
}

pub const MysqlIndexForm = enum {
    leading,
    plain_unique,
    unique_when,
};

pub fn mysqlIndexForm(comptime index: Index) ?MysqlIndexForm {
    const where = index.where orelse return null;
    if (!index.unique) return .leading;
    for (index.columns) |column| if (std.mem.eql(u8, where, column ++ " IS NOT NULL")) return .plain_unique;
    return .unique_when;
}

fn leadingColumn(comptime index: Index) []const u8 {
    const name = index.name ++ "_lead";
    checkIdentifier(name);
    if (name.len > 64) @compileError("schema: MySQL names are at most 64 characters: " ++ name);
    return name;
}

fn leadingValue(comptime all: []const Table, comptime index: Index) []const u8 {
    return "CASE WHEN " ++ expression(.mysql, all[tablePosition(all, index.table)], index.where.?) ++ " THEN " ++ indexColumn(index.columns[0]).name ++ " END";
}

fn createMysqlIndex(comptime all: []const Table, comptime index: Index) []const u8 {
    checkIdentifier(index.name);
    var parts: []const u8 = list(index.columns);
    if (mysqlIndexForm(index) == .leading) parts = leadingColumn(index) ++ indexColumn(index.columns[0]).order ++
        (if (index.columns.len > 1) "," ++ list(index.columns[1..]) else "");
    if (mysqlIndexForm(index) == .unique_when) {
        parts = "";
        for (index.columns, 0..) |column, position| {
            const part = indexColumn(column);
            parts = parts ++ (if (position == 0) "" else ",") ++ mysqlKeyPart(expression(.mysql, all[tablePosition(all, index.table)], index.where.?), part.name) ++ part.order;
        }
    }
    return "CREATE " ++ (if (index.unique) "UNIQUE " else "") ++ "INDEX " ++ index.name ++ " ON " ++ index.table ++ "(" ++ parts ++ ")";
}

fn indexColumn(comptime column: []const u8) struct { name: []const u8, order: []const u8 } {
    const space = std.mem.indexOfScalar(u8, column, ' ') orelse return .{ .name = column, .order = "" };
    return .{ .name = column[0..space], .order = column[space..] };
}

fn expression(comptime dialect: rsql.Dialect, comptime table: Table, comptime text: []const u8) []const u8 {
    var bytes: []const []const u8 = &.{};
    for (table.columns) |column| if (column.type == .bytes) {
        bytes = bytes ++ .{column.name};
    };
    if (rsql.expressionError(text, bytes)) |message| @compileError(message ++ ": " ++ text);
    return rsql.render(dialect, text);
}

fn tablePosition(comptime all: []const Table, comptime name: []const u8) usize {
    for (all, 0..) |table, position| if (std.mem.eql(u8, table.name, name)) return position;
    @compileError("schema: no table named " ++ name);
}

fn columnNamed(comptime table: Table, comptime name: []const u8) Column {
    for (table.columns) |column| if (std.mem.eql(u8, column.name, name)) return column;
    @compileError("schema: no column " ++ name ++ " in " ++ table.name);
}

fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

fn joinLines(comptime lines: []const []const u8) []const u8 {
    var body: []const u8 = "";
    for (lines, 0..) |line, position| body = body ++ (if (position == 0) "" else ",\n") ++ line;
    return body;
}

pub fn digest() u64 {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk generated.digest;
        var text: []const u8 = "";
        for (bootstrap_sql) |statement| text = text ++ statement ++ "\x00";
        @setEvalBranchQuota(10 * text.len + 1000);
        const hash = std.hash.Fnv1a_64.hash(text);
        break :blk hash;
    };
}

const identity_sql = std.fmt.comptimePrint("PRAGMA application_id={d}", .{application_id});
const version_sql = std.fmt.comptimePrint("PRAGMA user_version={d}", .{schema_version});
const format_text = std.fmt.comptimePrint("{d}", .{schema_version});
pub fn sqliteMetaSeedSql() [:0]const u8 {
    return comptime blk: {
        var sql: []const u8 = "INSERT INTO store_meta(meta_key,meta_value) VALUES";
        for (metaSeed(.sqlite), 0..) |entry, index| {
            sql = sql ++ (if (index == 0) "" else ",") ++ "('" ++ @tagName(entry.key) ++ "',";
            sql = sql ++ switch (entry.value) {
                .binding => |slot| std.fmt.comptimePrint("?{d}", .{slot}),
                .literal => |value| "'" ++ value ++ "'",
                .random_id => std.fmt.comptimePrint("lower(hex(randomblob({d})))", .{store_id_bytes}),
            } ++ ")";
        }
        break :blk sql ++ "";
    };
}
const store_meta_sql = sqliteMetaSeedSql();
pub const store_id_bytes = 16;
const bootstrap_sql = [_][:0]const u8{ ddl(.sqlite), identity_sql, version_sql, store_meta_sql, corpus.initialize };

fn createTable(comptime table: Table, comptime form: Form) []const u8 {
    if (!table.engines.on(.sqlite)) @compileError("schema: " ++ table.name ++ " is not on SQLite");
    var lines: []const []const u8 = &.{};
    for (table.columns) |column| {
        if (column.sqlite_added) {
            if (lines.len == 0) @compileError("schema: an added column must follow an existing column");
            lines = lines[0 .. lines.len - 1] ++ .{lines[lines.len - 1] ++ "," ++ columnDefinition(table, column, form)};
        } else lines = lines ++ .{columnDefinition(table, column, form)};
    }
    if (table.primary_key.len > 1) lines = lines ++ .{" PRIMARY KEY(" ++ list(table.primary_key) ++ ")"};
    for (table.uniques) |unique| {
        if (unique.len > 1) lines = lines ++ .{" UNIQUE(" ++ list(unique) ++ ")"};
    }
    if (form == .strict) for (table.foreign_keys) |key| {
        if (key.columns.len > 1) lines = lines ++ .{" FOREIGN KEY(" ++ list(key.columns) ++ ") " ++ referenceClause(key)};
    };
    if (form == .strict) {
        for (tableChecks(table)) |check| lines = lines ++ .{" CHECK(" ++ expression(.sqlite, table, check) ++ ")"};
    }
    const body = joinLines(lines);
    checkIdentifier(table.name);
    return "CREATE TABLE " ++ table.name ++ "(\n" ++ body ++ "\n) STRICT" ++ (if (table.without_rowid) ", WITHOUT ROWID" else "");
}

fn columnDefinition(comptime table: Table, comptime column: Column, comptime form: Form) []const u8 {
    checkIdentifier(column.name);
    const only = &[_][]const u8{column.name};
    const primary = eqlList(table.primary_key, only);
    if (primary and column.nullable) @compileError("schema: primary key " ++ table.name ++ "." ++ column.name ++ " is nullable");
    var text: []const u8 = " " ++ column.name ++ " " ++ switch (column.type) {
        .int, .flag => "INTEGER",
        .text, .tag => "TEXT",
        .bytes => "BLOB",
    };
    if (primary) text = text ++ " PRIMARY KEY";
    if (!column.nullable) text = text ++ " NOT NULL";
    if (column.default) |value| text = text ++ " DEFAULT " ++ value;
    for (table.uniques) |unique| {
        if (eqlList(unique, only)) text = text ++ " UNIQUE";
    }
    if (form == .strict) for (table.foreign_keys) |key| {
        if (eqlList(key.columns, only)) text = text ++ " " ++ referenceClause(key);
    };
    if (form == .strict) {
        if (columnCheck(column)) |check| text = text ++ " CHECK(" ++ expression(.sqlite, table, check) ++ ")";
    }
    return text;
}

/// The CHECK text of each cross-column rule a table carries.
fn tableChecks(comptime table: Table) []const []const u8 {
    comptime {
        var texts: []const []const u8 = &.{};
        for (table.checks) |check| texts = texts ++ .{rules.render(check)};
        return texts;
    }
}

pub fn columnCheck(comptime column: Column) ?[]const u8 {
    const name = column.name;
    const type_bound: ?[]const u8 = switch (column.type) {
        .int => null,
        .flag => name ++ " IN (0,1)",
        .text => |octets| if (octets) |bounds| lengthBound("@octets(" ++ name ++ ")", bounds) else null,
        .bytes => |octets| if (octets) |bounds| lengthBound("length(" ++ name ++ ")", bounds) else null,
        .tag => |values| oneOf(name, values),
    };
    var body: ?[]const u8 = type_bound;
    if (column.range) |range| body = joinRule(body, rangeBound(name, range));
    if (column.initial) |set| body = joinRule(body, "@initial(" ++ name ++ ",'" ++ set ++ "')");
    if (column.charset) |set| body = joinRule(body, "@charset(" ++ name ++ ",'" ++ set ++ "')");
    const written: ?[]const u8 = if (column.check) |check| rules.render(check) else null;
    const own = body orelse return written;
    const all = if (written) |check| own ++ " AND " ++ check else own;
    if (!column.nullable) return all;
    const lifted = column.range != null or column.initial != null or column.charset != null;
    const grouped = column.check != null or (type_bound != null and lifted);
    return name ++ " IS NULL OR " ++ (if (grouped) "(" ++ all ++ ")" else all);
}

fn joinRule(comptime before: ?[]const u8, comptime rule: []const u8) []const u8 {
    return if (before) |text| text ++ " AND " ++ rule else rule;
}

fn rangeBound(comptime name: []const u8, comptime range: Range) []const u8 {
    if (range.max) |max| {
        if (range.min == max) return std.fmt.comptimePrint("{s}={d}", .{ name, max });
        return std.fmt.comptimePrint("{s} BETWEEN {d} AND {d}", .{ name, range.min, max });
    }
    if (range.min == 1) return name ++ ">0";
    return std.fmt.comptimePrint("{s}>={d}", .{ name, range.min });
}

fn lengthBound(comptime length: []const u8, comptime bounds: Octets) []const u8 {
    if (bounds.min == bounds.max) return std.fmt.comptimePrint("{s}={d}", .{ length, bounds.max });
    if (bounds.min == 0) return std.fmt.comptimePrint("{s}<={d}", .{ length, bounds.max });
    return std.fmt.comptimePrint("{s} BETWEEN {d} AND {d}", .{ length, bounds.min, bounds.max });
}

fn referenceClause(comptime key: ForeignKey) []const u8 {
    return "REFERENCES " ++ key.references ++ "(" ++ list(key.referenced) ++ ")";
}

fn createIndex(comptime index: Index) []const u8 {
    checkIdentifier(index.name);
    return "CREATE " ++ (if (index.unique) "UNIQUE " else "") ++ "INDEX " ++ index.name ++ " ON " ++ index.table ++ "(" ++ list(index.columns) ++ ")" ++
        (if (index.where) |where| " WHERE " ++ expression(.sqlite, tables[tablePosition(&tables, index.table)], where) else "");
}

fn checkIdentifier(comptime name: []const u8) void {
    if (rsql.identifierError(name, rsql.reserved_names_checked)) |message| @compileError(message);
}

fn list(comptime names: []const []const u8) []const u8 {
    var text: []const u8 = "";
    for (names, 0..) |name, position| text = text ++ (if (position == 0) "" else ",") ++ name;
    return text;
}

fn eqlList(comptime a: []const []const u8, comptime b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

/// Tests create strict Stores so every CHECK and FOREIGN KEY guards the Host in CI; production creates plain ones, which a database team can hold.
pub const created_form: Form = if (@import("builtin").is_test) .strict else .plain;

pub fn bootstrap(database: *c.sqlite3, selector: []const u8) !void {
    try bootstrapIn(database, selector, created_form);
}

pub fn bootstrapIn(database: *c.sqlite3, selector: []const u8, comptime form: Form) !void {
    try sqlite.exec(database, "BEGIN EXCLUSIVE");
    errdefer sqlite.rollback(database);
    try sqlite.exec(database, ddlIn(.sqlite, form));
    try sqlite.exec(database, corpus.initialize);
    try sqlite.exec(database, identity_sql);
    try sqlite.exec(database, version_sql);
    const statement = try sqlite.prepare(database, store_meta_sql);
    defer _ = c.sqlite3_finalize(statement);
    try sqlite.bindText(statement, 1, selector);
    try sqlite.expectDone(statement);
    try sqlite.exec(database, "COMMIT");
}

pub const MigrationNotice = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, event: Event) void,

    pub const Event = union(enum) { begin: u32, end };
};

pub fn openExisting(io: std.Io, database: *c.sqlite3, selector: []const u8, identity_mismatch: ?*IdentityMismatch, notice: ?MigrationNotice) !void {
    if (try sqlite.pragmaInt(database, "PRAGMA application_id") != application_id) return error.WrongStoreIdentity;
    const found = try sqlite.pragmaInt(database, "PRAGMA user_version");
    if (found == schema_version) return validateCurrent(database, selector, identity_mismatch);
    if (found < migration_baseline or found > schema_version) return error.WrongStoreVersion;
    if (notice) |told| told.notify(told.context, .{ .begin = found });
    try migrate(io, database, selector, found, migrations[found - migration_baseline ..], identity_mismatch);
    if (notice) |told| told.notify(told.context, .end);
}

pub noinline fn migrate(io: std.Io, database: *c.sqlite3, selector: []const u8, from: u32, steps: []const Migration, identity_mismatch: ?*IdentityMismatch) !void {
    try migrationBackup(io, database);
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    defer sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF") catch {};
    try sqlite.exec(database, "BEGIN EXCLUSIVE");
    errdefer sqlite.rollback(database);
    var from_text: [10]u8 = undefined;
    if (!try metaEquals(database, "format", std.fmt.bufPrint(&from_text, "{d}", .{from}) catch unreachable)) return error.WrongStoreVersion;
    for (steps) |step| try applySqliteStep(database, step);
    {
        const violations = try sqlite.prepare(database, "PRAGMA foreign_key_check");
        defer _ = c.sqlite3_finalize(violations);
        switch (c.sqlite3_step(violations)) {
            c.SQLITE_DONE => {},
            c.SQLITE_ROW => return error.MigrationBrokeForeignKey,
            else => return error.StatementFailed,
        }
    }
    try sqlite.exec(database, version_sql);
    try sqlite.exec(database, "UPDATE store_meta SET meta_value='" ++ format_text ++ "' WHERE meta_key='format'");
    try validateCurrent(database, selector, identity_mismatch);
    try sqlite.exec(database, "COMMIT");
}

pub fn applySqliteStep(database: *c.sqlite3, step: Migration) !void {
    // From format 106 tool_set tells a Store's form, and a table a step
    // creates takes that form so the whole catalog validates.
    if (step.from < 106) {
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
        return;
    }
    const strict = try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='tool_set' AND instr(sql,'CHECK(')>0") != 0;
    for (step.sqlite) |statement| try sqlite.exec(database, if (strict) inForm(statement, .strict) else inForm(statement, .plain));
}

fn inForm(statement: [:0]const u8, comptime form: Form) [:0]const u8 {
    const Pair = struct { other: []const u8, sql: [:0]const u8 };
    const pairs = comptime blk: {
        @setEvalBranchQuota(4 * objects_quota);
        const other: Form = if (form == .strict) .plain else .strict;
        var result: []const Pair = &.{};
        for (objectsIn(.sqlite, form)) |object| if (object.kind == .table) {
            for (objectsIn(.sqlite, other)) |found| if (std.mem.eql(u8, found.name, object.name)) {
                result = result ++ .{Pair{ .other = found.sql, .sql = std.fmt.comptimePrint("{s}", .{object.sql}) }};
            };
        };
        break :blk result;
    };
    for (pairs) |pair| if (std.mem.eql(u8, statement, pair.other)) return pair.sql;
    return statement;
}

fn migrationBackup(io: std.Io, database: *c.sqlite3) !void {
    return writeMigrationBackup(io, database) catch |err| switch (err) {
        error.MigrationBackupFailed => err,
        else => {
            std.log.warn("Store migration backup failed: {s}", .{@errorName(err)});
            return error.MigrationBackupFailed;
        },
    };
}

const store_extension = ".sqlite3";
const backup_extension = ".backup";
comptime {
    if (backup_extension.len >= store_extension.len) @compileError("a backup's path must be shorter than its Store's");
}

fn writeMigrationBackup(io: std.Io, database: *c.sqlite3) !void {
    const path = std.mem.span(c.sqlite3_db_filename(database, "main") orelse return error.MigrationBackupFailed);
    if (!std.mem.endsWith(u8, path, store_extension)) return error.MigrationBackupFailed;
    const directory_path = std.fs.path.dirname(path) orelse return error.MigrationBackupFailed;
    const directory = try std.Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true });
    defer directory.close(io);
    const store_name = std.fs.path.basename(path);
    const directory_prefix = path[0 .. path.len - store_name.len];
    var backup_name_buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const backup_name = try std.fmt.bufPrint(&backup_name_buffer, "{s}" ++ backup_extension, .{store_name[0 .. store_name.len - store_extension.len]});
    var sidecar_buffer: [backup_name_buffer.len + "-journal".len]u8 = undefined;
    for ([_][]const u8{ "-journal", "-wal", "-shm" }) |suffix| {
        const sidecar = try std.fmt.bufPrint(&sidecar_buffer, "{s}{s}", .{ backup_name, suffix });
        _ = directory.statFile(io, sidecar, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NameTooLong => continue,
            else => return err,
        };
        std.log.warn("Store migration backup blocked by existing SQLite sidecar {s}{s}", .{ directory_prefix, sidecar });
        return error.MigrationBackupFailed;
    }

    const stage_file = "b";
    var stage_name: [6]u8 = ".00000".*;
    // SQLite must have room for its sidecars even at the maximum Store path.
    comptime std.debug.assert(stage_name.len + 1 + stage_file.len <= store_extension.len);
    const alphabet = std.base64.url_safe_no_pad.alphabet_chars;
    while (true) {
        var random: [stage_name.len - 1]u8 = undefined;
        try std.Io.randomSecure(io, &random);
        for (random, stage_name[1..]) |byte, *letter| letter.* = alphabet[byte & 63];
        directory.createDir(io, &stage_name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        break;
    }
    defer directory.deleteTree(io, &stage_name) catch |err| {
        std.log.warn("Store migration backup could not remove staging directory {s}{s} ({s})", .{ directory_prefix, stage_name, @errorName(err) });
    };
    const stage = try directory.openDir(io, &stage_name, .{});
    defer stage.close(io);
    const reserved = try stage.createFile(io, stage_file, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    reserved.close(io);
    var stage_buffer: [store_path.max_database_path_bytes + 1]u8 = undefined;
    const stage_path = try std.fmt.bufPrintSentinel(&stage_buffer, "{s}{s}/" ++ stage_file, .{ directory_prefix, &stage_name }, 0);
    try copyMigrationBackup(database, stage_path);
    {
        const copy = try stage.openFile(io, stage_file, .{});
        defer copy.close(io);
        try copy.sync(io);
    }
    try stage.rename(stage_file, directory, backup_name, io);
    // Only the directory sync can confirm durability after rename makes the copy visible.
    const directory_file: std.Io.File = .{ .handle = directory.handle, .flags = .{ .nonblocking = false } };
    try directory_file.sync(io);
}

pub threadlocal var testing_backup_fault: enum { none, partial_copy, busy_close } = .none;

fn copyMigrationBackup(database: *c.sqlite3, stage_path: [:0]const u8) !void {
    var target: ?*c.sqlite3 = null;
    errdefer _ = c.sqlite3_close(target);
    if (c.sqlite3_open_v2(stage_path, &target, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK)
        return error.MigrationBackupFailed;
    const copying = c.sqlite3_backup_init(target, "main", database, "main") orelse return error.MigrationBackupFailed;
    const pages: c_int = if (@import("builtin").is_test and testing_backup_fault == .partial_copy) 1 else -1;
    const stepped = c.sqlite3_backup_step(copying, pages);
    if (c.sqlite3_backup_finish(copying) != c.SQLITE_OK or stepped != c.SQLITE_DONE) return error.MigrationBackupFailed;
    const journal = sqlite.diagnosticTextPragma(target.?, "PRAGMA journal_mode=DELETE") orelse return error.MigrationBackupFailed;
    if (!journal.eql("delete")) return error.MigrationBackupFailed;
    const pending = if (@import("builtin").is_test and testing_backup_fault == .busy_close) try sqlite.prepare(target.?, "SELECT 1") else null;
    defer if (pending) |statement| {
        _ = c.sqlite3_finalize(statement);
    };
    if (c.sqlite3_close(target) != c.SQLITE_OK) return error.MigrationBackupFailed;
}

fn validateObjects(database: *c.sqlite3, comptime form: Form, report: bool) !void {
    const expected = comptime objectsIn(.sqlite, form);
    const statement = try sqlite.prepare(database, "SELECT type,name,tbl_name,sql FROM sqlite_schema");
    defer _ = c.sqlite3_finalize(statement);
    var matched: usize = 0;
    var shadow_matched: usize = 0;
    rows: while (true) {
        switch (c.sqlite3_step(statement)) {
            c.SQLITE_DONE => break,
            c.SQLITE_ROW => {},
            else => return error.StatementFailed,
        }
        const kind = try columnText(statement, 0);
        if (c.sqlite3_column_type(statement, 3) == c.SQLITE_NULL) {
            if (!std.mem.eql(u8, kind, "index")) return error.WrongStoreSchema;
            for (expected) |object| {
                if (object.kind == .table and std.mem.eql(u8, object.name, try columnText(statement, 2))) continue :rows;
            }
            return error.WrongStoreSchema;
        }
        const name = try columnText(statement, 1);
        inline for (corpus.shadow) |shadow| {
            if (std.mem.eql(u8, name, shadow[0])) {
                if (!std.mem.eql(u8, kind, "table") or !std.mem.eql(u8, shadow[1], try columnText(statement, 3))) return error.WrongStoreSchema;
                shadow_matched += 1;
                continue :rows;
            }
        }
        for (expected) |object| {
            if (!std.mem.eql(u8, object.name, name)) continue;
            if (!std.mem.eql(u8, @tagName(object.kind), kind) or !std.mem.eql(u8, object.sql, try columnText(statement, 3))) {
                if (report and @import("builtin").is_test) std.debug.print("SQLite canonical object mismatch {s}\nexpected: {s}\nfound: {s}\n", .{ name, object.sql, try columnText(statement, 3) });
                return error.WrongStoreSchema;
            }
            matched += 1;
            continue :rows;
        }
        return error.WrongStoreSchema;
    }
    if (matched != expected.len or shadow_matched != corpus.shadow.len) return error.WrongStoreSchema;
}

fn validateCurrent(database: *c.sqlite3, selector: []const u8, identity_mismatch: ?*IdentityMismatch) !void {
    validateObjects(database, created_form, false) catch |first| {
        if (first != error.WrongStoreSchema) return first;
        const other: Form = if (created_form == .strict) .plain else .strict;
        validateObjects(database, other, false) catch |second| {
            if (second != error.WrongStoreSchema) return second;
            return validateObjects(database, created_form, true);
        };
    };
    if (!try metaEquals(database, "format", format_text)) return error.WrongStoreVersion;
    {
        const statement = try sqlite.prepare(database, "SELECT meta_value FROM store_meta WHERE meta_key='store_id'");
        defer _ = c.sqlite3_finalize(statement);
        if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.WrongStoreIdentity;
        if (!validStoreId(try columnText(statement, 0))) return error.WrongStoreIdentity;
    }
    {
        const statement = try sqlite.prepare(database, "SELECT meta_value FROM store_meta WHERE meta_key='store_selector'");
        defer _ = c.sqlite3_finalize(statement);
        if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.WrongStoreIdentity;
        var stored_selector: Bounded(store_path.max_bytes) = .{};
        try sqlite.readText(statement, 0, &stored_selector);
        if (!stored_selector.eql(selector)) {
            if (identity_mismatch) |out| out.saved_selector = stored_selector;
            return error.StoreIdentityMismatch;
        }
    }
}

fn columnText(statement: *c.sqlite3_stmt, column: c_int) ![]const u8 {
    const text = c.sqlite3_column_text(statement, column) orelse return error.OutOfMemory;
    return text[0..@intCast(c.sqlite3_column_bytes(statement, column))];
}

fn metaEquals(database: *c.sqlite3, comptime key: []const u8, expected: []const u8) !bool {
    const statement = try sqlite.prepare(database, "SELECT meta_value FROM store_meta WHERE meta_key='" ++ key ++ "'");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return false;
    if (c.sqlite3_column_type(statement, 0) != c.SQLITE_TEXT) return false;
    const text = c.sqlite3_column_text(statement, 0) orelse return error.OutOfMemory;
    return std.mem.eql(u8, text[0..@intCast(c.sqlite3_column_bytes(statement, 0))], expected);
}

const mysql_test_order: Table = .{
    .name = "turn",
    .columns = &.{
        .{ .name = "turn_id", .type = .int },
        .{ .name = "code", .type = .{ .text = null } },
        .{ .name = "live", .type = .flag, .default = "0" },
    },
    .primary_key = &.{"turn_id"},
    .foreign_keys = &.{references("code", "content", &.{"label"})},
};
const mysql_test_label: Table = .{
    .name = "content",
    .columns = &.{
        .{ .name = "label", .type = .{ .text = .{ .min = 1, .max = 8 } } },
        .{ .name = "note", .type = .{ .text = .{ .max = 100 } }, .nullable = true },
        .{ .name = "body", .type = .{ .bytes = null }, .check = rules.of("length(body)<10", .{}) },
        .{ .name = "first_turn", .type = .int },
    },
    .primary_key = &.{"label"},
    .foreign_keys = &.{references("first_turn", "turn", &.{"turn_id"})},
};

test "MySQL types come from foreign keys, bounds and keys, and a key cycle closes after its tables" {
    const rendered = comptime mysqlObjects(&[_]Table{ mysql_test_order, mysql_test_label }, &.{}, .strict).objects;
    try std.testing.expectEqual(3, rendered.len);
    try std.testing.expectEqualStrings(
        "CREATE TABLE turn(\n turn_id BIGINT NOT NULL,\n code VARCHAR(8) NOT NULL,\n live TINYINT NOT NULL DEFAULT 0,\n PRIMARY KEY(turn_id),\n" ++
            " CHECK(live IN (0,1))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        rendered[0].sql,
    );
    try std.testing.expectEqualStrings(
        "CREATE TABLE content(\n label VARCHAR(8) NOT NULL,\n note TEXT,\n body LONGBLOB NOT NULL,\n first_turn BIGINT NOT NULL,\n PRIMARY KEY(label),\n" ++
            " FOREIGN KEY(first_turn) REFERENCES turn(turn_id),\n CHECK(OCTET_LENGTH(label) BETWEEN 1 AND 8),\n" ++
            " CHECK(note IS NULL OR OCTET_LENGTH(note)<=100),\n CHECK(length(body)<10)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        rendered[1].sql,
    );
    try std.testing.expectEqualStrings("ALTER TABLE turn ADD FOREIGN KEY(code) REFERENCES content(label)", rendered[2].sql);
    const unbounded = [_]Table{.{ .name = "content", .columns = &.{.{ .name = "label", .type = .{ .text = null } }}, .primary_key = &.{"label"} }};
    try std.testing.expectEqualStrings(
        "schema: content.label is in a key with no bound; MySQL keys only bounded values: give its type a .max",
        comptime mysqlObjects(&unbounded, &.{}, .strict).refused,
    );
}

test "each partial index takes its MySQL form" {
    const open: Index = .{ .name = "open", .table = "turn", .columns = &.{ "session_ref", "turn_id DESC" }, .where = "outcome_code IS NULL" };
    try std.testing.expectEqualStrings("CREATE INDEX open ON turn(open_lead,turn_id DESC)", comptime createMysqlIndex(&tables, open));
    try std.testing.expectEqualStrings("CASE WHEN outcome_code IS NULL THEN session_ref END", comptime leadingValue(&tables, open));
    try std.testing.expectEqualStrings(
        "CREATE UNIQUE INDEX handle ON action_operation(sender_handle,action_id)",
        comptime createMysqlIndex(&tables, .{ .name = "handle", .table = "action_operation", .columns = &.{ "sender_handle", "action_id" }, .unique = true, .where = "sender_handle IS NOT NULL" }),
    );
    try std.testing.expectEqualStrings(
        "CREATE UNIQUE INDEX active ON turn((CASE WHEN outcome_code IS NULL THEN session_ref END),(CASE WHEN outcome_code IS NULL THEN turn_id END) DESC)",
        comptime createMysqlIndex(&tables, .{ .name = "active", .table = "turn", .columns = &.{ "session_ref", "turn_id DESC" }, .unique = true, .where = "outcome_code IS NULL" }),
    );
    try std.testing.expectEqualStrings(
        "CREATE UNIQUE INDEX other ON turn((CASE WHEN outcome_code IS NOT NULL THEN session_ref END))",
        comptime createMysqlIndex(&tables, .{ .name = "other", .table = "turn", .columns = &.{"session_ref"}, .unique = true, .where = "outcome_code IS NOT NULL" }),
    );
}

test "the schema's MySQL DDL keeps each foreign key once and no SQLite spelling" {
    const rendered = comptime objects(.mysql);
    for (rendered) |object| {
        for ([_][]const u8{ "STRICT", "ROWID", "GLOB", "FILTER", "rui_served", "rui_admits", "INDEXED", "WHERE" }) |sqlite_only| {
            try std.testing.expect(std.mem.indexOf(u8, object.sql, sqlite_only) == null);
        }
    }
    inline for (tables) |table| {
        inline for (table.foreign_keys) |key| {
            const clause = comptime "FOREIGN KEY(" ++ list(key.columns) ++ ") " ++ referenceClause(key);
            var found: usize = 0;
            for (rendered) |object| {
                const owner = switch (object.kind) {
                    .table => std.mem.eql(u8, object.name, table.name),
                    .foreign_key => std.mem.startsWith(u8, object.sql, "ALTER TABLE " ++ table.name ++ " "),
                    .index => false,
                };
                if (owner) found += std.mem.count(u8, object.sql, clause);
            }
            try std.testing.expectEqual(@as(usize, 1), found);
        }
    }
    const output_items = for (rendered) |object| {
        if (std.mem.eql(u8, object.name, "model_output_item")) break object.sql;
    } else unreachable;
    try std.testing.expect(std.mem.indexOf(u8, output_items, " session_ref VARCHAR(6) NOT NULL,") != null);
}

test "each engine's DDL holds only its own tables and columns" {
    const sqlite_ddl = comptime ddl(.sqlite);
    const mysql_ddl = comptime ddl(.mysql);
    for ([_][]const u8{ "CREATE TABLE store_owner(", "CREATE TABLE content_chunk(" }) |mysql_only| {
        try std.testing.expect(std.mem.indexOf(u8, sqlite_ddl, mysql_only) == null);
        try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, mysql_only) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, sqlite_ddl, " payload BLOB NOT NULL CHECK(length(payload)=byte_length)") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, "payload") == null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, " bytes LONGBLOB NOT NULL,") != null);
    try std.testing.expect(comptime lacks(.mysql, "content", "payload"));
    try std.testing.expect(!comptime lacks(.sqlite, "content", "payload"));
    try std.testing.expect(!comptime lacks(.mysql, "content", "digest"));
}

test "a leading index's MySQL table computes its first column" {
    const mysql_ddl = comptime ddl(.mysql);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, " session_stop_unpositioned_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN position IS NULL THEN session_ref END) STORED,") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, "CREATE INDEX session_stop_unpositioned ON session_stop(session_stop_unpositioned_lead);") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, " action_operation_indeterminate_lead VARCHAR(6) GENERATED ALWAYS AS (CASE WHEN resolution_code='indeterminate' THEN session_ref END) STORED,") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, "CREATE INDEX action_operation_indeterminate ON action_operation(action_operation_indeterminate_lead,parent_operation_id,call_ordinal);") != null);
    try std.testing.expect(std.mem.indexOf(u8, comptime ddl(.sqlite), "CREATE INDEX action_operation_indeterminate ON action_operation(session_ref,parent_operation_id,call_ordinal) WHERE resolution_code='indeterminate';") != null);
    try std.testing.expect(std.mem.indexOf(u8, comptime ddl(.sqlite), "CREATE INDEX session_stop_unpositioned ON session_stop(session_ref) WHERE position IS NULL;") != null);
}

const mysql_plain_slot: Table = .{
    .name = "slot",
    .columns = &.{
        .{ .name = "p", .type = .int },
        .{ .name = "q", .type = .int },
    },
    .primary_key = &.{ "p", "q" },
};
const mysql_plain_loan: Table = .{
    .name = "loan",
    .columns = &.{
        .{ .name = "owner", .type = .int },
        .{ .name = "made", .type = .int },
        .{ .name = "x", .type = .int },
        .{ .name = "y", .type = .int },
        .{ .name = "z", .type = .int },
    },
    .primary_key = &.{ "owner", "made" },
    .foreign_keys = &.{
        references("owner", "slot", &.{"p"}),
        references("z", "slot", &.{"q"}),
        references("x", "slot", &.{"p"}),
        .{ .columns = &.{ "x", "y" }, .references = "slot", .referenced = &.{ "p", "q" } },
    },
};
const mysql_plain_hold: Table = .{
    .name = "hold",
    .columns = &.{
        .{ .name = "id", .type = .int },
        .{ .name = "owner", .type = .int },
        .{ .name = "made", .type = .int },
        .{ .name = "note", .type = .{ .text = .{ .max = 8 } }, .nullable = true },
    },
    .primary_key = &.{"id"},
    .foreign_keys = &.{references("owner", "slot", &.{"p"})},
};

test "a plain MySQL table keys each foreign key no existing key leads, once" {
    const rendered = comptime mysqlObjects(
        &[_]Table{ mysql_plain_slot, mysql_plain_loan, mysql_plain_hold },
        &.{.{ .name = "by_owner", .table = "hold", .columns = &.{ "owner", "made" } }},
        .plain,
    ).objects;
    try std.testing.expectEqual(4, rendered.len);
    // slot: no foreign key, so no KEY line.
    try std.testing.expectEqualStrings(
        "CREATE TABLE slot(\n p BIGINT NOT NULL,\n q BIGINT NOT NULL,\n PRIMARY KEY(p,q)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        rendered[0].sql,
    );
    // loan: owner is a leading prefix of the primary key (no KEY); z is uncovered (KEY(z)); x is a prefix of (x,y),
    // so only KEY(x,y) remains.
    try std.testing.expectEqualStrings(
        "CREATE TABLE loan(\n owner BIGINT NOT NULL,\n made BIGINT NOT NULL,\n x BIGINT NOT NULL,\n y BIGINT NOT NULL,\n z BIGINT NOT NULL,\n" ++
            " PRIMARY KEY(owner,made),\n KEY(z),\n KEY(x,y)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        rendered[1].sql,
    );
    // hold: owner leads the explicit index by_owner (no KEY); the index renders as its own CREATE INDEX object.
    try std.testing.expectEqualStrings(
        "CREATE TABLE hold(\n id BIGINT NOT NULL,\n owner BIGINT NOT NULL,\n made BIGINT NOT NULL,\n note TEXT,\n PRIMARY KEY(id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
        rendered[2].sql,
    );
    try std.testing.expectEqualStrings("CREATE INDEX by_owner ON hold(owner,made)", rendered[3].sql);
    const plain = comptime ddlIn(.mysql, .plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "FOREIGN KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, " CHECK(") == null);
}

test "a catalog line names each table, column, index, foreign key and CHECK count MySQL keeps" {
    const lines = comptime catalogLines(&[_]Table{ mysql_test_order, mysql_test_label }, &.{
        .{ .name = "open", .table = "turn", .columns = &.{ "code", "turn_id DESC" }, .where = "live=1" },
        .{ .name = "one", .table = "turn", .columns = &.{"code"}, .unique = true, .where = "live=1" },
        .{ .name = "by_live", .table = "turn", .columns = &.{"live"} },
        .{ .name = "by_note", .table = "content", .columns = &.{"label"}, .unique = true },
    }, .strict);
    const expected = [_][]const u8{
        "t turn InnoDB utf8mb4_0900_bin",
        "c turn turn_id bigint NO -",
        "c turn code varchar(8) NO utf8mb4_0900_bin",
        "c turn live tinyint NO -",
        "k turn 1",
        "c turn open_lead varchar(8) YES utf8mb4_0900_bin generated",
        "f turn code content label",
        "i turn u turn_id BTREE YES",
        "i turn n open_lead,turn_id desc BTREE YES",
        "i turn u * BTREE YES",
        "i turn n live BTREE YES by_live",
        "i turn n code BTREE YES",
        "t content InnoDB utf8mb4_0900_bin",
        "c content label varchar(8) NO utf8mb4_0900_bin",
        "c content note text YES utf8mb4_0900_bin",
        "c content body longblob NO -",
        "c content first_turn bigint NO -",
        "k content 3",
        "f content first_turn turn turn_id",
        "i content u label BTREE YES",
        "i content u label BTREE YES by_note",
        "i content n first_turn BTREE YES",
    };
    try std.testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, line| try std.testing.expectEqualStrings(want, line);
    try std.testing.expect(catalogLineDigest("t turn") != catalogLineDigest("t content"));
}

test "the plain MySQL catalog is the strict one without its foreign key and CHECK lines" {
    const strict = comptime catalogLinesForTesting(.strict);
    const plain = comptime catalogLinesForTesting(.plain);
    const strict_without_keys = comptime blk: {
        var kept: []const []const u8 = &.{};
        for (strict) |line| {
            if (std.mem.startsWith(u8, line, "f ") or std.mem.startsWith(u8, line, "k ")) continue;
            kept = kept ++ .{line};
        }
        break :blk kept;
    };
    var strict_foreign_keys: usize = 0;
    var strict_checks: usize = 0;
    for (strict) |line| {
        if (std.mem.startsWith(u8, line, "f ")) strict_foreign_keys += 1;
        if (std.mem.startsWith(u8, line, "k ")) strict_checks += 1;
    }
    try std.testing.expect(strict_foreign_keys > 0);
    try std.testing.expect(strict_checks > 0);
    for (plain) |line| {
        try std.testing.expect(!std.mem.startsWith(u8, line, "f "));
        try std.testing.expect(!std.mem.startsWith(u8, line, "k "));
    }
    try std.testing.expectEqual(strict_without_keys.len, plain.len);
    for (strict_without_keys, plain) |want, line| try std.testing.expectEqualStrings(want, line);
}

test "a MySQL key wider than InnoDB keeps is refused" {
    const wide = [_]Table{.{ .name = "content", .columns = &.{.{ .name = "label", .type = .{ .text = .{ .max = 769 } } }}, .primary_key = &.{"label"} }};
    try std.testing.expectEqualStrings("schema: the key content(label) is 3076 bytes on MySQL, past InnoDB's 3072", comptime mysqlObjects(&wide, &.{}, .strict).refused);
    const fits = [_]Table{.{ .name = "content", .columns = &.{.{ .name = "label", .type = .{ .text = .{ .max = 768 } } }}, .primary_key = &.{"label"} }};
    try std.testing.expectEqual(1, comptime mysqlObjects(&fits, &.{}, .strict).objects.len);
}

test "MySQL sessions read literals as rsql copies them, and strictly" {
    const prefix = "SET SESSION sql_mode='";
    const mode = for (mysql_session) |statement| {
        if (std.mem.startsWith(u8, statement, prefix)) break statement[prefix.len .. statement.len - 1];
    } else return error.NoSqlMode;
    for ([_][]const u8{ "NO_BACKSLASH_ESCAPES", "STRICT_ALL_TABLES", "ERROR_FOR_DIVISION_BY_ZERO", "ONLY_FULL_GROUP_BY" }) |wanted| {
        var names = std.mem.tokenizeScalar(u8, mode, ',');
        const found = while (names.next()) |name| {
            if (std.mem.eql(u8, name, wanted)) break true;
        } else false;
        try std.testing.expect(found);
    }
}

/// Formats 75 and 76 retained the baseline command table and extended only its kind range.
fn historicalCoreCommand(comptime max_kind: []const u8) []const u8 {
    const baseline = @embedFile("migration_baseline.sqlite.sql");
    @setEvalBranchQuota(10 * baseline.len + 1000);
    const create = "CREATE TABLE core_command(";
    const body = std.mem.cut(u8, baseline, create).?[1];
    const statement = std.mem.cutScalar(u8, body, ';').?[0];
    const before, const after = std.mem.cut(u8, statement, "kind BETWEEN 1 AND 5").?;
    return create ++ before ++ "kind BETWEEN 1 AND " ++ max_kind ++ after;
}

test "schema 76 migration creates canonical promotion objects on SQLite and MySQL" {
    const step = migrations[75 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 75), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const expected = comptime objects(dialect);
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        var matched: usize = 0;
        for (statements) |statement| {
            if (!std.mem.startsWith(u8, statement, "CREATE ")) continue;
            for (expected) |object| {
                const sql = if (dialect == .sqlite and std.mem.eql(u8, object.name, "core_command"))
                    comptime historicalCoreCommand("8")
                else
                    object.sql;
                if (std.mem.eql(u8, sql, statement)) {
                    matched += 1;
                    break;
                }
            } else {
                std.debug.print("schema 76 noncanonical {s}: {s}\n", .{ @tagName(dialect), statement });
                for (expected) |object| if (std.mem.indexOf(u8, statement, object.name) != null) {
                    std.debug.print("canonical {s}: {s}\n", .{ object.name, object.sql });
                };
                return error.NoncanonicalMigrationObject;
            }
        }
        try std.testing.expectEqual(@as(usize, if (dialect == .sqlite) 13 else 2), matched);
    }
}

test "schema 75 migration creates canonical pin objects on SQLite and MySQL" {
    const step = migrations[74 - migration_baseline];
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const expected = comptime objects(dialect);
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        var matched: usize = 0;
        for (statements) |statement| {
            if (!std.mem.startsWith(u8, statement, "CREATE ")) continue;
            for (expected) |object| {
                const sql = if (dialect == .sqlite and std.mem.eql(u8, object.name, "core_command"))
                    comptime historicalCoreCommand("7")
                else
                    object.sql;
                if (std.mem.eql(u8, sql, statement)) {
                    matched += 1;
                    break;
                }
            } else return error.NoncanonicalMigrationObject;
        }
        try std.testing.expectEqual(@as(usize, if (dialect == .sqlite) 4 else 2), matched);
    }
}

test "schema 75 preserves Commands and references while adding empty pin organization" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 74) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE original_commands AS SELECT * FROM core_command");
    try sqlite.exec(database, "CREATE TEMP TABLE original_stops AS SELECT * FROM session_stop");
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=74");
    try sqlite.exec(database, identity_sql);
    const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector',?1),('format','74')");
    defer _ = c.sqlite3_finalize(meta);
    try sqlite.bindText(meta, 1, root);
    try sqlite.expectDone(meta);
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_commands EXCEPT SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command EXCEPT SELECT * FROM original_commands)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_stops EXCEPT SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused FROM session_stop)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_pin"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_pin_command"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try sqlite.exec(database, "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES('pin-migration',7,'d8mv7p',zeroblob(32),1,'',0,0,100)");
    try sqlite.exec(database, "INSERT INTO session_pin_command(command_key,pinned) VALUES('pin-migration',1)");
    try sqlite.exec(database, "INSERT INTO session_pin(session_ref,command_key) VALUES('d8mv7p','pin-migration')");
    try sqlite.exec(database, "UPDATE session_pin SET command_key=NULL WHERE session_ref='d8mv7p'");
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_pin WHERE command_key IS NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT pinned FROM session_pin_command WHERE command_key='pin-migration'"));
}

test "schema 74 migration only deletes the saved wire label on SQLite and MySQL" {
    const step = migrations[73 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 73), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        try std.testing.expectEqualStrings("DELETE FROM store_meta WHERE meta_key='wire_version'", statements[0]);
    }
    try std.testing.expectEqualStrings("DELETE FROM store_meta WHERE meta_key='wire_version';\n", mysqlMigration(73));
    try std.testing.expect(std.mem.endsWith(u8, mysqlMigrationFrom(migration_baseline).?, "UPDATE store_meta SET meta_value='" ++ format_text ++ "' WHERE meta_key='format';\n"));
}

test "schema 72 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[71 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 71), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (statements) |statement| try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='16' WHERE meta_key='wire_version' AND meta_value='15'", statement);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='16' WHERE meta_key='wire_version' AND meta_value='15';\n", mysqlMigration(71));
}

test "schema 71 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[70 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 70), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (statements) |statement| try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='15' WHERE meta_key='wire_version' AND meta_value='14'", statement);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='15' WHERE meta_key='wire_version' AND meta_value='14';\n", mysqlMigration(70));
}

test "schema 70 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[69 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 69), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (statements) |statement| try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='14' WHERE meta_key='wire_version' AND meta_value='13'", statement);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='14' WHERE meta_key='wire_version' AND meta_value='13';\n", mysqlMigration(69));
}

test "schema 58 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[57 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 57), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='10' WHERE meta_key='wire_version' AND meta_value='9'", statements[0]);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='10' WHERE meta_key='wire_version' AND meta_value='9';\n", mysqlMigration(57));
}

test "schema 57 migration creates the canonical archive objects on SQLite and MySQL" {
    const step = migrations[56 - migration_baseline];
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const expected = comptime objects(dialect);
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        var matched: usize = 0;
        for (statements) |statement| {
            if (!std.mem.startsWith(u8, statement, "CREATE ")) continue;
            for (expected) |object| {
                if (std.mem.eql(u8, object.sql, statement)) {
                    matched += 1;
                    break;
                }
            } else {
                const retired = [_][]const u8{
                    "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 6),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0)\n) STRICT",
                    "CREATE TABLE session_ending_owed(\n turn_id INTEGER PRIMARY KEY NOT NULL REFERENCES turn(turn_id) CHECK(turn_id>0),\n delivered INTEGER NOT NULL CHECK(delivered BETWEEN 0 AND 1),\n suppress_message INTEGER NOT NULL DEFAULT 0 CHECK(suppress_message IN (0,1))\n) STRICT, WITHOUT ROWID",
                    "CREATE INDEX session_ending_open ON session_ending_owed(delivered,turn_id)",
                    "CREATE TABLE session_stop(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n selected_turn_id INTEGER REFERENCES turn(turn_id),\n position INTEGER CHECK(position>0),\n admission_cutoff INTEGER NOT NULL CHECK(admission_cutoff>=0),\n stopped_at INTEGER NOT NULL CHECK(stopped_at>0),\n parent_caused INTEGER NOT NULL DEFAULT 0 CHECK(parent_caused IN (0,1))\n) STRICT, WITHOUT ROWID",
                    "CREATE TABLE session_archive(\n session_ref TEXT PRIMARY KEY NOT NULL REFERENCES session(session_ref),\n command_key TEXT REFERENCES session_stop(command_key)\n) STRICT, WITHOUT ROWID",
                    "CREATE TABLE session_archive(\n session_ref VARCHAR(6) NOT NULL,\n command_key VARCHAR(128),\n PRIMARY KEY(session_ref),\n FOREIGN KEY(session_ref) REFERENCES session(session_ref),\n FOREIGN KEY(command_key) REFERENCES session_stop(command_key)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
                };
                for (retired) |object| {
                    if (std.mem.eql(u8, object, statement)) {
                        matched += 1;
                        break;
                    }
                } else return error.NoncanonicalMigrationObject;
            }
        }
        try std.testing.expectEqual(@as(usize, if (dialect == .sqlite) 11 else 2), matched);
    }
}

const MigrationRecorder = struct {
    begun: ?u32 = null,
    ended: bool = false,

    fn notice(self: *@This()) MigrationNotice {
        return .{ .context = self, .notify = notify };
    }

    fn notify(context: *anyopaque, event: MigrationNotice.Event) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        switch (event) {
            .begin => |from| {
                std.debug.assert(self.begun == null and !self.ended);
                self.begun = from;
            },
            .end => {
                std.debug.assert(self.begun != null and !self.ended);
                self.ended = true;
            },
        }
    }
};

test "schema 57 preserves Commands and stop references while adding nullable archive intent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 56) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=56");
    try sqlite.exec(database, identity_sql);
    {
        const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','9'),('store_selector',?1),('format','56')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
    }
    try sqlite.exec(database, "UPDATE core_command SET primary_content_id=1,secondary_content_id=2,revision=17,code='retained' WHERE command_key='fixture-stop'");
    const legacy_stops = [_]struct { key: []const u8, parent_caused: bool }{
        .{ .key = "rui.core/stop/", .parent_caused = true },
        .{ .key = "rui.core/stop/d8mv7p/rhvzwc/1", .parent_caused = true },
        .{ .key = "rui.core/stop/0", .parent_caused = true },
        .{ .key = "rui.core/stop", .parent_caused = false },
        .{ .key = "rui.core/stop.", .parent_caused = false },
        .{ .key = "rui.core/stop0", .parent_caused = false },
        .{ .key = "rui.core/stop0/next", .parent_caused = false },
        .{ .key = "rui.core/archive/d8mv7p", .parent_caused = false },
    };
    for (legacy_stops, 0..) |each, index| {
        const command = try sqlite.prepare(database, "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT ?1,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,?2 FROM core_command WHERE command_key='fixture-stop'");
        defer _ = c.sqlite3_finalize(command);
        try sqlite.bindText(command, 1, each.key);
        try sqlite.bindU64(command, 2, 20 + index);
        try sqlite.expectDone(command);
        const ending_stop = try sqlite.prepare(database, "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at) VALUES(?1,'d8mv7p',1,?2,?2,?2)");
        defer _ = c.sqlite3_finalize(ending_stop);
        try sqlite.bindText(ending_stop, 1, each.key);
        try sqlite.bindU64(ending_stop, 2, 10 + index);
        try sqlite.expectDone(ending_stop);
    }
    try sqlite.exec(database, "UPDATE session_stop SET position=NULL WHERE command_key='rui.core/stop0'");
    try sqlite.exec(database, "CREATE TEMP TABLE original_stops AS SELECT * FROM session_stop");
    try sqlite.exec(database, "CREATE TEMP TABLE original_commands AS SELECT * FROM core_command");
    try sqlite.exec(database, "UPDATE session SET parent_ref='rhvzwc' WHERE session_ref IN ('d8mv7p','brhkcj')");
    try sqlite.exec(database, "INSERT INTO session_ending_owed(turn_id,delivered) VALUES(1,0),(2,1)");
    try sqlite.exec(database, "CREATE TEMP TABLE original_endings AS SELECT * FROM session_ending_owed");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE core_command SET kind=6 WHERE command_key='fixture-stop'"));
    var told: MigrationRecorder = .{};
    try openExisting(std.testing.io, database, root, null, told.notice());
    try std.testing.expectEqual(@as(?u32, 56), told.begun);
    try std.testing.expect(told.ended);
    var reopened: MigrationRecorder = .{};
    try openExisting(std.testing.io, database, root, null, reopened.notice());
    try std.testing.expectEqual(@as(?u32, null), reopened.begun);
    try std.testing.expect(!reopened.ended);
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    try std.testing.expect(try metaEquals(database, "format", format_text));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM store_meta WHERE meta_key='wire_version'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_commands EXCEPT SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM core_command EXCEPT SELECT * FROM original_commands)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_stops EXCEPT SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at FROM session_stop)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at FROM session_stop EXCEPT SELECT * FROM original_stops)"));
    for (legacy_stops) |each| {
        const provenance = try sqlite.prepare(database, "SELECT parent_caused FROM session_stop WHERE command_key=?1");
        defer _ = c.sqlite3_finalize(provenance);
        try sqlite.bindText(provenance, 1, each.key);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(provenance));
        try std.testing.expectEqual(@as(c_int, @intFromBool(each.parent_caused)), c.sqlite3_column_int(provenance, 0));
    }
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT parent_caused FROM session_stop WHERE command_key='fixture-stop'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_endings EXCEPT SELECT source_id,message_delivered FROM session_forward WHERE message_delivered IS NOT NULL)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT source_id,message_delivered FROM session_forward WHERE message_delivered IS NOT NULL EXCEPT SELECT * FROM original_endings)"));
    try std.testing.expectEqual(@as(u32, 2), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_forward WHERE suppress_message=0"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='session_forward_message' AND sql='CREATE INDEX session_forward_message ON session_forward(message_delivered,source_id)'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE archive_seq IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_archive_command"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='core_command_target_order' AND sql='CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq)'"));
    try sqlite.exec(database, "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('archive-request',6,'rhvzwc',zeroblob(32),NULL,NULL,1,'',0,0,10),('restore-request',6,'rhvzwc',zeroblob(32),NULL,NULL,1,'',0,0,11)");
    try sqlite.exec(database, "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at) VALUES('archive-request','rhvzwc',NULL,NULL,0,1)");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT parent_caused FROM session_stop WHERE command_key='archive-request'"));
    try sqlite.exec(database, "UPDATE session SET archive_seq=10 WHERE session_ref='rhvzwc'");
    try sqlite.exec(database, "INSERT INTO session_archive_command(command_key,archived) VALUES('archive-request',1),('restore-request',0)");
    try sqlite.exec(database, "UPDATE session_forward SET suppress_message=1 WHERE source_id=1");
    try sqlite.exec(database, "UPDATE session SET archive_seq=NULL WHERE session_ref='rhvzwc'");
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='rhvzwc' AND archive_seq IS NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT archived FROM session_archive_command WHERE command_key='archive-request'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT archived FROM session_archive_command WHERE command_key='restore-request'"));
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT suppress_message FROM session_forward WHERE source_id=1"));
}

test "schema 61 migration preserves saved call rows and accepts 200 UTF-8 bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 60) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=60");
    try sqlite.exec(database, identity_sql);
    {
        const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','11'),('store_selector',?1),('format','60')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
    }
    try sqlite.exec(database, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) VALUES(2,2,'brhkcj',6,5,NULL,1,zeroblob(32),0,0,7,0,'" ++ @as([100]u8, @splat('h')) ++ "',1)");
    try sqlite.exec(database, "UPDATE model_tool_call SET description=NULL WHERE call_ordinal=1");
    const ascii_line: [200]u8 = @splat('a');
    const ascii_overlong = ascii_line ++ "a";
    const utf8_line: [200]u8 = comptime line: {
        var bytes: [200]u8 = undefined;
        for (0..100) |index| bytes[index * 2 ..][0..2].* = "é".*;
        break :line bytes;
    };
    {
        const statement = try sqlite.prepare(database, "UPDATE model_tool_call SET description=?1 WHERE operation_id=2 AND call_ordinal=0");
        defer _ = c.sqlite3_finalize(statement);
        try sqlite.bindText(statement, 1, ascii_overlong[0..101]);
        try std.testing.expectEqual(c.SQLITE_CONSTRAINT, c.sqlite3_step(statement));
    }
    inline for (.{ "model_output_item", "model_tool_call", "model_output_part", "action_operation", "conversation_entry" }) |name| {
        try sqlite.exec(database, "CREATE TEMP TABLE original_" ++ name ++ " AS SELECT * FROM " ++ name);
    }
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    try std.testing.expect(try metaEquals(database, "format", format_text));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM store_meta WHERE meta_key='wire_version'"));
    inline for (.{ "model_output_item", "model_tool_call", "model_output_part", "action_operation", "conversation_entry" }) |name| {
        const columns_read = try sqlite.prepare(database, "SELECT group_concat('\"'||replace(name,'\"','\"\"')||'\"',',') FROM pragma_table_info('original_" ++ name ++ "')");
        defer _ = c.sqlite3_finalize(columns_read);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(columns_read));
        const read_columns = try columnText(columns_read, 0);
        try std.testing.expect(read_columns.len > 0);
        // Format 96 drops the sentence a hosted search kept: every other column of the item must come through the steps unchanged.
        // Format 98 drops the line a tool call kept (its label and subject are checked below): every other column must come through unchanged.
        const columns = if (comptime std.mem.eql(u8, name, "model_output_item") or std.mem.eql(u8, name, "model_tool_call")) dropped: {
            try std.testing.expect(std.mem.indexOf(u8, read_columns, "\"description\",") != null);
            break :dropped try std.mem.replaceOwned(u8, std.testing.allocator, read_columns, "\"description\",", "");
        } else try std.testing.allocator.dupe(u8, read_columns);
        defer std.testing.allocator.free(columns);
        const current_columns = if (comptime std.mem.eql(u8, name, "action_operation")) columns: {
            try std.testing.expect(std.mem.indexOf(u8, columns, "\"bash_timeout_ms\"") != null);
            break :columns try std.mem.replaceOwned(u8, std.testing.allocator, columns, "\"bash_timeout_ms\"", "\"attempt_timeout_ms\"");
        } else try std.testing.allocator.dupe(u8, columns);
        defer std.testing.allocator.free(current_columns);
        const forward = try std.fmt.allocPrintSentinel(std.testing.allocator, "SELECT count(*) FROM (SELECT {s} FROM original_{s} EXCEPT SELECT {s} FROM {s})", .{ columns, name, current_columns, name }, 0);
        defer std.testing.allocator.free(forward);
        const reverse = try std.fmt.allocPrintSentinel(std.testing.allocator, "SELECT count(*) FROM (SELECT {s} FROM {s} EXCEPT SELECT {s} FROM original_{s})", .{ current_columns, name, columns, name }, 0);
        defer std.testing.allocator.free(reverse);
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, forward));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, reverse));
    }
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM action_operation WHERE background_content_id IS NOT NULL OR background_position IS NOT NULL OR background_at IS NOT NULL"));
    // The saved Bash line is the call's label, and a call that said nothing has none.
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_tool_call WHERE operation_id=2 AND call_ordinal=0 AND label='Run first command' AND subject IS NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_tool_call WHERE operation_id=2 AND call_ordinal=1 AND label IS NULL AND subject IS NULL"));
    inline for (.{"UPDATE model_tool_call SET label=?1 WHERE operation_id=2 AND call_ordinal=0"}) |sql| {
        for ([_][]const u8{ &ascii_line, &utf8_line }) |line| {
            const statement = try sqlite.prepare(database, sql);
            defer _ = c.sqlite3_finalize(statement);
            try sqlite.bindText(statement, 1, line);
            try sqlite.expectDone(statement);
        }
    }
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_tool_call WHERE operation_id=2 AND call_ordinal=0 AND length(CAST(label AS BLOB))=200 AND label='" ++ utf8_line ++ "'"));
    // The hosted item the step carried reads as an action of none: its old sentence is not kept.
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item WHERE operation_id=2 AND item_ordinal=2 AND hosted_action=0 AND hosted_pattern_content_id IS NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM hosted_target"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try openExisting(std.testing.io, database, root, null, null);
}

test "MySQL index hints require a named real-column index on that engine" {
    const table: Table = .{
        .name = "fixture",
        .columns = &.{ .{ .name = "id", .type = .int }, .{ .name = "value", .type = .int } },
        .primary_key = &.{"id"},
    };
    const index: Index = .{ .name = "by_value", .table = "fixture", .columns = &.{"value DESC"} };
    try std.testing.expect(comptime canForceMysqlIndex(&.{table}, &.{index}, "by_value"));
    const unique = comptime blk: {
        var copy = index;
        copy.unique = true;
        copy.columns = &.{"value"};
        copy.where = "value IS NOT NULL";
        break :blk copy;
    };
    try std.testing.expect(comptime canForceMysqlIndex(&.{table}, &.{unique}, "by_value"));
    const plain_unique = comptime blk: {
        var copy = unique;
        copy.where = null;
        break :blk copy;
    };
    try std.testing.expect(comptime canForceMysqlIndex(&.{table}, &.{plain_unique}, "by_value"));
    const trailing_sqlite_column = comptime blk: {
        var copy = index;
        copy.columns = &.{ "id", "value DESC" };
        break :blk copy;
    };
    const sqlite_table = comptime blk: {
        var copy = table;
        copy.engines = .sqlite;
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{sqlite_table}, &.{index}, "by_value"));
    const sqlite_column = comptime blk: {
        var copy = table;
        var columns = table.columns[0..2].*;
        columns[1].engines = .sqlite;
        copy.columns = &columns;
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{sqlite_column}, &.{index}, "by_value"));
    try std.testing.expect(!comptime canForceMysqlIndex(&.{sqlite_column}, &.{trailing_sqlite_column}, "by_value"));
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{index}, "absent"));
    try std.testing.expect(!comptime canForceMysqlIndex(&.{}, &.{index}, "by_value"));
    const missing_column = comptime blk: {
        var copy = index;
        copy.columns = &.{"absent"};
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{missing_column}, "by_value"));
    const functional = comptime blk: {
        var copy = unique;
        copy.where = "value>0";
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{functional}, "by_value"));
    const leading = comptime blk: {
        var copy = index;
        copy.where = "value IS NOT NULL";
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{leading}, "by_value"));
    const empty = comptime blk: {
        var copy = index;
        copy.columns = &.{};
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{empty}, "by_value"));
    try std.testing.expect(!comptime mysqlCanForceIndex("action_operation_executable"));
    try std.testing.expect(!comptime mysqlCanForceIndex("turn_one_active_per_session"));
    try std.testing.expect(!comptime mysqlCanForceIndex("absent"));
    inline for (.{ "session_revision_instructions", "session_revision_output_schema" }) |name| {
        try std.testing.expect(comptime hasIndex(name));
        try std.testing.expect(comptime mysqlCanForceIndex(name));
    }
}

test "model call timing format 68 migration preserves format 67 resolutions with null final attempt timings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations[0 .. 67 - migration_baseline]) |step| {
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE old_model_resolutions AS SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation");
    try std.testing.expect((try sqlite.pragmaInt(database, "SELECT count(*) FROM old_model_resolutions")) > 0);
    for (migrations[67 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_operation WHERE latency_ms IS NOT NULL OR first_event_ms IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_model_resolutions EXCEPT SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation EXCEPT SELECT * FROM old_model_resolutions)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE model_operation SET latency_ms=-1"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE model_operation SET first_event_ms=-1"));
}

test "schema 80 creator migration retains all prior session facts and backfills only known parents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/creator.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 79) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "UPDATE session SET parent_ref='d8mv7p' WHERE session_ref='brhkcj'");
    try sqlite.exec(database, "UPDATE session SET parent_ref='brhkcj' WHERE session_ref='rhvzwc'");
    const old_columns = comptime blk: {
        var names: []const u8 = "";
        for (tables) |table| {
            if (!std.mem.eql(u8, table.name, "session")) continue;
            for (table.columns) |column| {
                // creator_ref (80), archive_seq (85), app_tool_set_id and app_lane (94) are added after format 79.
                if (std.mem.eql(u8, column.name, "creator_ref") or std.mem.eql(u8, column.name, "archive_seq") or
                    std.mem.eql(u8, column.name, "app_tool_set_id") or std.mem.eql(u8, column.name, "app_lane")) continue;
                if (names.len != 0) names = names ++ ",";
                names = names ++ column.name;
            }
        }
        break :blk names;
    };
    try sqlite.exec(database, "CREATE TEMP TABLE original_sessions AS SELECT " ++ old_columns ++ " FROM session");
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=79");
    try sqlite.exec(database, identity_sql);
    const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector',?1),('format','79')");
    defer _ = c.sqlite3_finalize(meta);
    try sqlite.bindText(meta, 1, root);
    try sqlite.expectDone(meta);
    for (0..2) |_| {
        try openExisting(std.testing.io, database, root, null, null);
        try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM session"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_sessions EXCEPT SELECT " ++ old_columns ++ " FROM session)"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT " ++ old_columns ++ " FROM session EXCEPT SELECT * FROM original_sessions)"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='d8mv7p' AND creator_ref IS NULL"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='brhkcj' AND creator_ref='d8mv7p'"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='rhvzwc' AND creator_ref='brhkcj'"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    }
}

test "schema 80 creator migration matches canonical SQLite and MySQL column constraints" {
    const step = migrations[79 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 79), step.from);
    try std.testing.expectEqual(@as(usize, 2), step.sqlite.len);
    try std.testing.expectEqual(@as(usize, 2), step.mysql.len);
    const session = comptime blk: {
        for (tables) |table| if (std.mem.eql(u8, table.name, "session")) break :blk table;
        unreachable;
    };
    const creator = comptime blk: {
        for (session.columns) |column| if (std.mem.eql(u8, column.name, "creator_ref")) break :blk column;
        unreachable;
    };
    try std.testing.expect(creator.nullable and creator.sqlite_added);
    try std.testing.expectEqualStrings("ALTER TABLE session ADD COLUMN" ++ comptime columnDefinition(session, creator, .strict), step.sqlite[0]);
    try std.testing.expectEqualStrings("UPDATE session SET creator_ref=parent_ref", step.sqlite[1]);
    try std.testing.expectEqualStrings(step.sqlite[1], step.mysql[1]);
    const canonical_session_mysql = comptime blk: {
        for (objects(.mysql)) |object| if (std.mem.eql(u8, object.name, "session")) break :blk object.sql;
        unreachable;
    };
    const obligation_position = std.mem.indexOf(u8, canonical_session_mysql, "obligation_since BIGINT").?;
    const creator_position = std.mem.indexOf(u8, canonical_session_mysql, "creator_ref VARCHAR(6)").?;
    const generated_position = std.mem.indexOf(u8, canonical_session_mysql, "session_obligation_parent_lead").?;
    try std.testing.expect(obligation_position < creator_position and creator_position < generated_position);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "ADD COLUMN creator_ref VARCHAR(6) AFTER obligation_since") != null);
    try std.testing.expect(std.mem.indexOf(u8, canonical_session_mysql, "CHECK(" ++ comptime rules.render(creator.check.?) ++ ")") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "CHECK(" ++ comptime rules.render(creator.check.?) ++ ")") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "FOREIGN KEY(creator_ref) REFERENCES session(session_ref)") != null);
}

test "schema 81 preserves model stop sources and adds exclusive command sources" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/stop.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 80) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "INSERT INTO action_stop(source_action_id,target_action_id) SELECT min(action_id),max(action_id) FROM action_operation");
    try sqlite.exec(database, "CREATE TEMP TABLE old_stops AS SELECT * FROM action_stop");
    for (migrations[80 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM action_stop"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_stops EXCEPT SELECT source_action_id,target_action_id FROM action_stop)"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_stop SET source_action_id=NULL"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_stop SET source_command_key=(SELECT command_key FROM core_command LIMIT 1)"));
    inline for (.{ .sqlite, .mysql }) |dialect| {
        inline for (comptime objects(dialect)) |object| {
            if (comptime !std.mem.eql(u8, object.name, "action_stop") and !std.mem.eql(u8, object.name, "action_stop_command")) continue;
            var found = false;
            for (if (dialect == .sqlite) migrations[80 - migration_baseline].sqlite else migrations[80 - migration_baseline].mysql) |statement| found = found or std.mem.eql(u8, object.sql, statement);
            try std.testing.expect(found);
        }
    }
}

test "schema 82 backfills input sources and preserves admissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/sources.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 81) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "UPDATE message_admission SET sender_session_ref='brhkcj',sender_position=1 WHERE admission_id=1");
    try sqlite.exec(database, "UPDATE message_admission SET source_action_id=(SELECT min(action_id) FROM action_operation) WHERE admission_id=2");
    try sqlite.exec(database, "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admitted_at) VALUES(3,'rhvzwc','fixture-stop',1,1)");
    try sqlite.exec(database, "CREATE TEMP TABLE old_admissions AS SELECT * FROM message_admission");
    for (migrations[81 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_admissions EXCEPT SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id FROM message_admission)"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM message_admission WHERE (admission_id=1 AND source_kind=2) OR (admission_id=2 AND source_kind=3) OR (admission_id=3 AND source_kind=1)"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE message_admission SET source_kind=1 WHERE admission_id=1"));
    for (comptime objects(.sqlite)) |object| {
        if (std.mem.eql(u8, object.name, "message_admission_session_id")) continue;
        if (std.mem.eql(u8, object.name, "message_admission") or std.mem.eql(u8, object.name, "message_admission_activity")) continue;
        if (!std.mem.startsWith(u8, object.name, "message_admission_")) continue;
        var found = false;
        for (migrations[81 - migration_baseline].sqlite) |statement| found = found or std.mem.eql(u8, object.sql, statement);
        try std.testing.expect(found);
    }
}

test "open admits a Store of either form and refuses a Store with another object" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [store_path.max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/form.sqlite3", .{root}, 0);
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
        const database = raw.?;
        try bootstrapIn(database, root, form);
        try openExisting(std.testing.io, database, root, null, null);
        try sqlite.exec(database, "CREATE TABLE stray(a INTEGER)");
        try std.testing.expectError(error.WrongStoreSchema, openExisting(std.testing.io, database, root, null, null));
    }
}

test "a step from format 106 on creates each catalog table exactly as a fresh Store does" {
    @setEvalBranchQuota(4 * objects_quota);
    const plain_mysql = comptime objectsIn(.mysql, .plain);
    const plain_sqlite = comptime objectsIn(.sqlite, .plain);
    const strict_sqlite = comptime objectsIn(.sqlite, .strict);
    for (migrations[106 - migration_baseline ..]) |step| {
        for (step.mysql) |statement| for (plain_mysql) |object| {
            if (object.kind == .table and std.mem.startsWith(u8, statement["CREATE TABLE ".len..], object.name) and statement["CREATE TABLE ".len + object.name.len] == '(')
                try std.testing.expectEqualStrings(object.sql, statement);
        };
        for (step.sqlite) |statement| for (plain_sqlite, strict_sqlite) |plain, strict| {
            if (plain.kind == .table and std.mem.startsWith(u8, statement, "CREATE TABLE ") and std.mem.startsWith(u8, statement["CREATE TABLE ".len..], plain.name) and statement["CREATE TABLE ".len + plain.name.len] == '(')
                try std.testing.expect(std.mem.eql(u8, plain.sql, statement) or std.mem.eql(u8, strict.sql, statement));
        };
    }
}

test "schema 107 migration preserves the SQLite Store's CHECK form" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [store_path.max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/format.sqlite3", .{root}, 0);
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
        const database = raw.?;
        try bootstrapIn(database, root, form);
        // Recreate format 106: its catalog and metadata differ only by the corpus, the tables later steps add and the format
        // number (the step from 108 rebuilds session_change whatever its field CHECK).
        try sqlite.exec(database, "DROP INDEX model_output_reasoning_history;DROP TABLE history_import_turn;DROP TABLE session_compaction_instructions;DROP TABLE history_import;DROP TABLE action_task;DROP TABLE corpus_fts;DROP TABLE corpus_checkpoint;DROP TABLE corpus_publication;" ++
            "PRAGMA user_version=106;UPDATE store_meta SET meta_value='106' WHERE meta_key='format'");
        try openExisting(std.testing.io, database, root, null, null);
        try validateObjects(database, form, true);
        try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    }
}

test "schema 112 migration keeps every tool record and lets a strict SQLite Store hold an imported one" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [store_path.max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/format.sqlite3", .{root}, 0);
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
        const database = raw.?;
        try bootstrapIn(database, root, form);
        try sqlite.exec(database, "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(1,zeroblob(32),0,0,x'');" ++
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(7,'deploy','','app','','safe',2,60000,1,1);" ++
            "DROP TABLE history_import_turn;PRAGMA user_version=111;UPDATE store_meta SET meta_value='111' WHERE meta_key='format'");
        try openExisting(std.testing.io, database, root, null, null);
        try validateObjects(database, form, true);
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE tool_record_id=7 AND owner='app' AND replay='safe' AND restart_limit=2 AND wait_ms=60000"));
        try sqlite.exec(database, "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(8,'deploy','','imported','','',0,0,1,1)");
        const unknown_owner = sqlite.exec(database, "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(9,'deploy','','elsewhere','','',0,0,1,1)");
        if (form == .strict) try std.testing.expectError(error.SqliteExecFailed, unknown_owner) else try unknown_owner;
    }
}

test "schema migrations rebuild canonical admission and conversation tables" {
    const rebuilt = [_]struct { name: []const u8, step: u32, form: Form }{
        .{ .name = "message_admission", .step = 99, .form = .plain },
        .{ .name = "session_admission", .step = 105, .form = .plain },
        .{ .name = "conversation_entry", .step = 102, .form = .plain },
    };
    inline for (rebuilt) |table| {
        const object = for (comptime objectsIn(.sqlite, table.form)) |object| {
            if (std.mem.eql(u8, object.name, table.name)) break object;
        } else return error.MissingTable;
        var found = false;
        for (migrations[table.step - migration_baseline].sqlite) |statement| found = found or std.mem.eql(u8, object.sql, statement);
        if (!found) std.debug.print("the step from {d} does not create {s} as: {s}\n", .{ table.step, table.name, object.sql });
        try std.testing.expect(found);
    }
}

test "schema 83 migration creates the canonical SQLite action value table" {
    for (comptime objects(.sqlite)) |object| {
        if (!std.mem.eql(u8, object.name, "action_value")) continue;
        try std.testing.expectEqualStrings(object.sql, migrations[82 - migration_baseline].sqlite[0]);
        return;
    }
    return error.MissingActionValue;
}

test "schema 83 migration creates constrained action values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/values.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 82) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE old_entries AS SELECT * FROM conversation_entry");
    for (migrations[82 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_entries EXCEPT SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry e JOIN message_admission m ON e.source_admission_id=m.admission_id WHERE e.source_kind<>m.source_kind OR e.source_kind IS NULL"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE conversation_entry SET source_kind=4 WHERE source_admission_id IS NOT NULL"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE conversation_entry SET source_kind=NULL WHERE source_admission_id IS NOT NULL"));
    try sqlite.exec(database, "INSERT INTO action_value(action_id,ordinal,handle,publication_key,content_id,published_at) SELECT min(action_id),1,'0123456789abcdef0123456789abcdef','test',1,1 FROM action_operation");
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM action_value"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_value SET ordinal=0"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_value SET handle='invalid'"));
}

test "schema 84 adds a canonical creator index without changing Sessions" {
    const step = migrations[83 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 83), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (comptime objects(dialect)) |object| {
            if (!std.mem.eql(u8, object.name, "session_creator")) continue;
            try std.testing.expectEqualStrings(object.sql, statements[0]);
            break;
        } else return error.MissingCreatorIndex;
    }
    try std.testing.expect(comptime mysqlCanForceIndex("session_creator"));
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 83) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE old_sessions AS SELECT * FROM session");
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_sessions EXCEPT SELECT * FROM session)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM session EXCEPT SELECT * FROM old_sessions)"));
    const plan = try sqlite.prepare(database, "EXPLAIN QUERY PLAN SELECT session_ref FROM session INDEXED BY session_creator WHERE creator_ref=?1");
    defer _ = c.sqlite3_finalize(plan);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(plan));
    const detail = std.mem.span(c.sqlite3_column_text(plan, 3));
    try std.testing.expect(std.mem.indexOf(u8, detail, "SEARCH") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "session_creator") != null);
}

test "schema 87 adds the unaccepted action and unpositioned outcome partial indexes on SQLite and MySQL" {
    const step = migrations[86 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 86), step.from);
    try std.testing.expectEqual(@as(usize, 2), step.sqlite.len);
    try std.testing.expectEqualStrings("CREATE INDEX action_operation_unaccepted ON action_operation(session_ref) WHERE acceptance_position IS NULL", step.sqlite[0]);
    try std.testing.expectEqualStrings("CREATE INDEX turn_outcome_unpositioned ON turn(session_ref) WHERE outcome_position IS NULL", step.sqlite[1]);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 86) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='action_operation_unaccepted'"));
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='action_operation_unaccepted' AND tbl_name='action_operation'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='turn_outcome_unpositioned' AND tbl_name='turn'"));
    const plan = try sqlite.prepare(database, "EXPLAIN QUERY PLAN SELECT session_ref FROM action_operation INDEXED BY action_operation_unaccepted WHERE acceptance_position IS NULL");
    defer _ = c.sqlite3_finalize(plan);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(plan));
    const detail = std.mem.span(c.sqlite3_column_text(plan, 3));
    try std.testing.expect(std.mem.indexOf(u8, detail, "action_operation_unaccepted") != null);
}

// Export each schema value once per collect binary, under a stable symbol name.
comptime {
    if (rsql.collecting()) {
        @setEvalBranchQuota(objects_quota);
        for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
            for (.{ Form.strict, Form.plain }) |form| {
                const all = objectsIn(dialect, form);
                var items: [all.len][]const u8 = undefined;
                for (all, &items) |object, *item| item.* = @tagName(object.kind) ++ "\x1e" ++ object.name ++ "\x1e" ++ object.sql;
                const prefix = @tagName(dialect) ++ (if (form == .strict) "" else "_plain");
                rsql.collectSchema(prefix ++ "_objects", joined(&items, "\x1d"));
                rsql.collectSchema(prefix ++ "_ddl", ddlIn(dialect, form));
            }
        }
        const migration = mysqlMigrations();
        var starts: [migration.starts.len][]const u8 = undefined;
        for (migration.starts, &starts) |offset, *start| start.* = std.fmt.comptimePrint("{d}", .{offset});
        rsql.collectSchema("mysql_migration", migration.script);
        rsql.collectSchema("mysql_migration_starts", joined(&starts, ","));
        rsql.collectSchema("digest", std.fmt.comptimePrint("{d}", .{digest()}));
    }
}

test "SH-119 schema 92 migration gives every saved tool record the zero app policy and checks app policy on SQLite" {
    const step = migrations[91 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 91), step.from);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 91) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    const before = try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name='replay'"));
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name IN ('replay','restart_limit','wait_ms')"));
    try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE replay='' AND restart_limit=0 AND wait_ms=0"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    // The app owner and its policy CHECKs: an app record needs a replay policy, a restart limit of at most 16 and a wait of 1 s to 1 h.
    const app_row = "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(";
    try sqlite.exec(database, app_row ++ "999,'ask','','app','','safe',3,900000,1,1)");
    try sqlite.exec(database, app_row ++ "1000,'ask','','app','','safe',3,900001,1,1)");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1001,'ask','','app','','',3,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1002,'ask','','app','','safe',17,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1003,'ask','','app','','safe',3,999,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1004,'ask','','app','','safe',3,3600001,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1005,'ask','','app','','safe',3,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1006,'ask','','rui','','safe',0,0,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1007,'ask','','mcp','docs','',0,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1008,'ask','','app','','unsafe',3,900000,1,1)"));
    // Accepted: a non-app zero-policy row, the restart limit bounds 0 and 16, the wait bounds 1 s and 1 h, and an unsafe row at restart limit 0.
    try sqlite.exec(database, app_row ++ "1009,'read','','rui','','',0,0,1,1)");
    try sqlite.exec(database, app_row ++ "1010,'ask','','app','','safe',0,900000,1,1)");
    try sqlite.exec(database, app_row ++ "1011,'ask','','app','','safe',16,900000,1,1)");
    try sqlite.exec(database, app_row ++ "1012,'ask','','app','','safe',3,1000,1,1)");
    try sqlite.exec(database, app_row ++ "1013,'ask','','app','','safe',3,3600000,1,1)");
    try sqlite.exec(database, app_row ++ "1014,'ask','','app','','unsafe',0,900000,1,1)");
    try std.testing.expectEqual(@as(u32, 7), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE owner='app'"));
}

test "SH-142 schema 94 migration gives every Session no app declaration and its root lane, on SQLite" {
    const step = migrations[93 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 93), step.from);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 92) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    // A root with a child and a grandchild, so the lane walk crosses two parent links.
    try sqlite.exec(database, "INSERT INTO session(session_ref,workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,created_seq,workspace_digest,workspace_key,parent_ref) " ++
        "SELECT 'ch0001',workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,10,workspace_digest,workspace_key,'d8mv7p' FROM session WHERE session_ref='d8mv7p'");
    try sqlite.exec(database, "INSERT INTO session(session_ref,workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,created_seq,workspace_digest,workspace_key,parent_ref) " ++
        "SELECT 'gc0002',workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,11,workspace_digest,workspace_key,'ch0001' FROM session WHERE session_ref='d8mv7p'");
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    // No Session declares app records, and every Session takes its root's lane.
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE app_tool_set_id IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE app_lane IS NULL"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE app_lane='d8mv7p'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    // The rebuilt session_change takes the app_tools tag in its field CHECK and keeps its refused-operation index.
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='session_change' AND sql LIKE '%field=''app_tools''%'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_master WHERE type='index' AND name='session_change_refused_operation'"));
    try sqlite.exec(database, "UPDATE session SET app_tool_set_id=4 WHERE session_ref='d8mv7p'");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE session SET app_tool_set_id=0 WHERE session_ref='d8mv7p'"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE session SET app_lane='nope' WHERE session_ref='ch0001'"));
}

test "SH-142 schema 94 MySQL step adds each lane column where the bootstrap has it, with its CHECK and key" {
    const step = migrations[93 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 93), step.from);
    const canonical_session_mysql = comptime blk: {
        for (objects(.mysql)) |object| if (std.mem.eql(u8, object.name, "session")) break :blk object.sql;
        unreachable;
    };
    // The step reproduces the bootstrap's column order, CHECK text and foreign keys, so a fresh and a migrated Store match.
    const archive_position = std.mem.indexOf(u8, canonical_session_mysql, "archive_seq BIGINT").?;
    const tool_set_position = std.mem.indexOf(u8, canonical_session_mysql, "app_tool_set_id BIGINT").?;
    const lane_position = std.mem.indexOf(u8, canonical_session_mysql, "app_lane VARCHAR(6)").?;
    try std.testing.expect(archive_position < tool_set_position and tool_set_position < lane_position);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "ADD COLUMN app_tool_set_id BIGINT AFTER archive_seq") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[1], "ADD COLUMN app_lane VARCHAR(6) AFTER app_tool_set_id") != null);
    const tool_set_check = "CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0)";
    const lane_check = "CHECK(app_lane IS NULL OR OCTET_LENGTH(app_lane)=6)";
    try std.testing.expect(std.mem.indexOf(u8, canonical_session_mysql, tool_set_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, canonical_session_mysql, lane_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], tool_set_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[1], lane_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "FOREIGN KEY(app_tool_set_id) REFERENCES tool_set(tool_set_id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[1], "FOREIGN KEY(app_lane) REFERENCES session(session_ref)") != null);
    // The revision column comes after the Session columns, and the lanes are read after every column is added.
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[2], "ALTER TABLE session_revision ADD COLUMN app_tool_set_id BIGINT, ADD CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[3], "WITH RECURSIVE lanes") != null);
    // The field tag: the CHECK on session_change is swapped for one that names app_tools, found by its text.
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[4], "ALTER TABLE session_change DROP CHECK") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[4], "field=''app_tools''") != null);
}

test "every MySQL migration statement closes its parentheses and quotes" {
    for (migrations) |step| {
        for (step.mysql) |statement| {
            const balanced = mysqlStatementBalanced(statement);
            if (!balanced) std.debug.print("unbalanced MySQL statement in format {d} migration: {s}\n", .{ step.from, statement });
            try std.testing.expect(balanced);
        }
    }
}

fn mysqlStatementBalanced(statement: []const u8) bool {
    var depth: i64 = 0;
    var index: usize = 0;
    while (index < statement.len) {
        const byte = statement[index];
        if (byte == '\'' or byte == '`') {
            // A doubled quote inside a quoted string or identifier is an escape; a single one closes it.
            index += 1;
            while (true) {
                if (index >= statement.len) return false;
                if (statement[index] == byte) {
                    if (index + 1 < statement.len and statement[index + 1] == byte) {
                        index += 2;
                        continue;
                    }
                    index += 1;
                    break;
                }
                index += 1;
            }
            continue;
        }
        if (byte == '(') depth += 1;
        if (byte == ')') {
            depth -= 1;
            if (depth < 0) return false;
        }
        index += 1;
    }
    return depth == 0;
}

test "schema 89 migration leaves each saved tool record's remote name empty, its offered name, on SQLite" {
    const step = migrations[89 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 89), step.from);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 89) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    const before = try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name='remote_name'"));
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name='remote_name'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE remote_name<>''"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,description_content_id,input_schema_content_id) SELECT 999999,'a__b','c d',owner,server,description_content_id,input_schema_content_id FROM tool_record LIMIT 1"));
}

test "SH-182 the plain form drops every CHECK and FOREIGN KEY and keeps each table, column, key and index on both engines" {
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const strict = comptime objectsIn(dialect, .strict);
        const plain = comptime objectsIn(dialect, .plain);
        for (plain) |object| {
            try std.testing.expect(object.kind != .foreign_key);
            for ([_][]const u8{ "CHECK", "FOREIGN KEY", "REFERENCES" }) |word| {
                if (std.mem.indexOf(u8, object.sql, word) != null) std.debug.print("{s} holds {s}\n", .{ object.name, word });
                try std.testing.expect(std.mem.indexOf(u8, object.sql, word) == null);
            }
        }
        var kept: usize = 0;
        for (strict) |object| {
            if (object.kind == .foreign_key) continue;
            if (object.kind == .table) for ([_][]const u8{ "PRIMARY KEY", "UNIQUE" }) |word| {
                try std.testing.expectEqual(std.mem.count(u8, object.sql, word), std.mem.count(u8, plain[kept].sql, word));
            };
            try std.testing.expectEqualStrings(object.name, plain[kept].name);
            try std.testing.expectEqual(object.kind, plain[kept].kind);
            if (object.kind == .index) try std.testing.expectEqualStrings(object.sql, plain[kept].sql);
            kept += 1;
        }
        try std.testing.expectEqual(plain.len, kept);
        inline for (comptime onEngine(&tables, dialect)) |table| {
            const sql = comptime plainTable(plain, table.name);
            inline for (table.columns) |column| {
                if (std.mem.indexOf(u8, sql, " " ++ column.name ++ " ") == null) std.debug.print("{s} lacks {s}\n", .{ table.name, column.name });
                try std.testing.expect(std.mem.indexOf(u8, sql, " " ++ column.name ++ " ") != null);
            }
        }
    }
}

fn plainTable(comptime objects_of: []const Object, comptime name: []const u8) []const u8 {
    @setEvalBranchQuota(1_000_000);
    for (objects_of) |object| if (object.kind == .table and std.mem.eql(u8, object.name, name)) return object.sql;
    @compileError("schema: no plain table " ++ name);
}

test "SH-182 a plain SQLite Store takes the rows its strict form refuses, and the strict form equals the stored DDL" {
    try std.testing.expectEqualStrings(ddl(.sqlite), ddlIn(.sqlite, .strict));
    const row = "INSERT INTO tool_set(tool_set_id,digest,member_count) VALUES(0,zeroblob(32),1000000)";
    inline for (.{ Form.strict, Form.plain }) |form| {
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
        try sqlite.exec(raw.?, ddlIn(.sqlite, form));
        if (form == .strict) {
            try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(raw.?, row));
        } else {
            try sqlite.exec(raw.?, row);
            try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw.?, "SELECT count(*) FROM tool_set WHERE tool_set_id=0"));
        }
    }
}

test "the format 101 MySQL step drops the constraints of every table the strict MySQL form constrains" {
    const constrained = comptime blk: {
        @setEvalBranchQuota(10_000_000);
        var result: []const []const u8 = &.{};
        for (objects(.mysql)) |object| {
            const name = switch (object.kind) {
                .index => continue,
                .foreign_key => object.name[0..std.mem.indexOfScalar(u8, object.name, '(').?],
                .table => if (std.mem.indexOf(u8, object.sql, "CHECK(") != null or std.mem.indexOf(u8, object.sql, "FOREIGN KEY") != null) object.name else continue,
            };
            // A table created after 101 is created plain by its own step.
            var later = false;
            for (migrations[101 - migration_baseline + 1 ..]) |step| for (step.mysql) |statement| {
                later = later or std.mem.startsWith(u8, statement, "CREATE TABLE " ++ name ++ "(");
            };
            if (later) continue;
            var seen = false;
            for (result) |known| seen = seen or std.mem.eql(u8, known, name);
            if (!seen) result = result ++ .{name};
        }
        break :blk result;
    };
    const named = comptime blk: {
        var result: []const []const u8 = &.{};
        for (migrations[101 - migration_baseline].mysql) |statement| {
            const marker = "TABLE_NAME='";
            const start = std.mem.indexOf(u8, statement, marker) orelse continue;
            const rest = statement[start + marker.len ..];
            result = result ++ .{rest[0..std.mem.indexOfScalar(u8, rest, '\'').?]};
        }
        break :blk result;
    };
    try std.testing.expectEqual(constrained.len, named.len);
    for (constrained) |name| {
        var found: usize = 0;
        for (named) |other| if (std.mem.eql(u8, name, other)) {
            found += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), found);
    }
}
