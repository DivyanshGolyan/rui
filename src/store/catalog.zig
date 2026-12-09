const std = @import("std");
const session_settings = @import("../session_settings.zig");
const session_id = @import("../session_id.zig");
const store_path = @import("../store_path.zig");
const validStoreId = @import("../store_id.zig").valid;
const tool_name = @import("../tool_name.zig");
const Bounded = @import("../bounded.zig").Bounded;
const tool_defs = @import("../tool_record.zig");
const prefix_seal = @import("../prefix_seal.zig");
const retry_policy = @import("../retry_policy.zig");
const turn_policy = @import("../turn_policy.zig");
const history_import = @import("../history_import_limits.zig");
const session_head = @import("../session_head.zig");
const r = @import("rules/rule.zig");

pub const Dialect = enum { sqlite, mysql };

/// An operation may still retry: it has attempts left under the retry policy.
pub fn retryAllowanceOpen(comptime t: []const u8) r.Expr {
    return r.of("{t}.attempt_ordinal<{max}", .{ .t = t, .max = retry_policy.maximum_attempts });
}

/// An operation used every attempt and is not settled: no resolution, no retry due, at the last attempt.
pub fn retryExhausted(comptime t: []const u8) r.Expr {
    return r.of("{t}.resolution_code IS NULL AND {t}.retry_due_at_ms=0 AND {t}.attempt_ordinal={max}", .{ .t = t, .max = retry_policy.maximum_attempts });
}

pub inline fn oneOf(comptime column: []const u8, comptime set: anytype) []const u8 {
    return comptime blk: {
        var names: []const []const u8 = &.{};
        for (set) |value| names = names ++ .{if (@TypeOf(value) == []const u8) value else @tagName(value)};
        var sql: []const u8 = "";
        if (names.len <= 2) {
            for (names, 0..) |name, index| sql = sql ++ (if (index == 0) "" else ",") ++ "'" ++ name ++ "'";
            break :blk column ++ " IN (" ++ sql ++ ")";
        }
        for (names, 0..) |name, index| sql = sql ++ (if (index == 0) "" else " OR ") ++ column ++ "='" ++ name ++ "'";
        break :blk "(" ++ sql ++ ")";
    };
}

pub const accepted_resolutions = [_]turn_policy.Resolution{ .answer, .compacted, .tool_proposals };
comptime {
    if (!std.mem.eql(turn_policy.Resolution, &accepted_resolutions, &turn_policy.accepted))
        @compileError("turn_policy.accepted changed: change accepted_resolutions and append a step to migrations.zig");
}

pub inline fn resolutionIs(comptime column: []const u8, comptime resolution: turn_policy.Resolution) []const u8 {
    return column ++ "='" ++ @tagName(resolution) ++ "'";
}

pub const Octets = struct { min: u32 = 0, max: u32 };

pub const Range = struct { min: i64, max: ?i64 = null };

pub const ColumnType = union(enum) {
    int,
    flag,
    text: ?Octets,
    bytes: ?Octets,
    tag: []const []const u8,
};

pub const Column = struct {
    name: []const u8,
    type: ColumnType,
    nullable: bool = false,
    default: ?[]const u8 = null,
    range: ?Range = null,
    initial: ?[]const u8 = null,
    charset: ?[]const u8 = null,
    check: ?r.Expr = null,
    read_by: ReadBy = .recipient,
    engines: Engines = .all,
    sqlite_added: bool = false,
    /// One of the stamp columns ADD COLUMN gave every table at the stamp step (stamp_columns).
    stamp: bool = false,
    /// A step gave this column by ADD COLUMN after the stamp step: it follows the stamp columns in a Store's own
    /// text, and no step's CREATE TABLE holds it (schema.zig's `objectsAsCreated`).
    after_stamps: bool = false,
    holds: enum { bytes, value } = .bytes,
};

pub const Engines = enum {
    all,
    sqlite,
    mysql,

    pub fn on(engines: Engines, dialect: Dialect) bool {
        return switch (engines) {
            .all => true,
            .sqlite => dialect == .sqlite,
            .mysql => dialect == .mysql,
        };
    }
};

pub const ReadBy = enum { recipient, both };

pub const ForeignKey = struct {
    columns: []const []const u8,
    references: []const u8,
    referenced: []const []const u8,
};

pub const Table = struct {
    name: []const u8,
    columns: []const Column,
    primary_key: []const []const u8,
    uniques: []const []const []const u8 = &.{},
    foreign_keys: []const ForeignKey = &.{},
    checks: []const r.Expr = &.{},
    relation_checks: []const struct { name: []const u8, rule: r.Expr } = &.{},
    without_rowid: bool = false,
    engines: Engines = .all,
};

pub const Index = struct {
    name: []const u8,
    table: []const u8,
    columns: []const []const u8,
    unique: bool = false,
    where: ?[]const u8 = null,
};

const content_reference: []const []const u8 = &.{"content_id"};
const session_reference: []const []const u8 = &.{"session_ref"};
const command_reference: []const []const u8 = &.{"command_key"};

pub fn references(comptime column: []const u8, comptime table: []const u8, comptime referenced: []const []const u8) ForeignKey {
    return .{ .columns = &.{column}, .references = table, .referenced = referenced };
}

const provider_column: Column = .{ .name = "provider", .type = .{ .text = .{ .min = 1, .max = 16 } }, .check = r.of("@initial(provider,'a-z') AND @charset(provider,'a-z0-9_-')", .{}) };
const codec_column: Column = .{ .name = "codec", .type = .{ .text = .{ .min = 3, .max = 40 } } };
const codec_options_column: Column = .{ .name = "codec_options", .type = .{ .bytes = .{ .min = 1, .max = 512 } }, .nullable = true };
const tool_set_column: Column = .{ .name = "tool_set_id", .type = .int, .range = .{ .min = 1 } };
const permission_mode_column: Column = .{ .name = "permission_mode", .type = .int, .range = .{ .min = 0, .max = 1 } };
const compaction_trigger_column: Column = .{ .name = "compaction_trigger", .type = .int, .nullable = true, .range = .{ .min = 1 } };
const reasoning_effort_column: Column = .{ .name = "reasoning_effort", .type = .{ .tag = &.{ "none", "low", "medium", "high", "xhigh", "max" } }, .nullable = true };
const label_column: Column = .{ .name = "label", .type = .{ .text = .{ .min = 1, .max = 100 } }, .nullable = true };

pub const content_chunk_bytes = 128 * 1024;

/// Each identity the Host issues, with the table whose key it is. The store row holds, in the column `mark` names, the
/// highest one ever issued, so a row a database team deleted never lends its identity to a new row (#2371).
pub const IssuedIdentity = struct {
    column: []const u8,
    table: []const u8,

    pub fn mark(comptime issued: IssuedIdentity) []const u8 {
        return issued.column ++ "_mark";
    }
};
pub const issued_identities = [_]IssuedIdentity{
    .{ .column = "turn_id", .table = "turn" },
    .{ .column = "operation_id", .table = "model_call" },
    .{ .column = "action_id", .table = "action_operation" },
    .{ .column = "content_id", .table = "content" },
    .{ .column = "created_seq", .table = "session" },
    .{ .column = "command_seq", .table = "command" },
    .{ .column = "admission_id", .table = "admission" },
    .{ .column = "tool_record_id", .table = "tool_record" },
    .{ .column = "tool_set_id", .table = "tool_set" },
    .{ .column = "link_id", .table = "session_link" },
};
/// The store table's one row: the Store's format and identity, the MySQL owner fence, the highest identity issued per
/// identity column, the model catalog source, the Host's tool set and SQLite's search checkpoint.
const store_columns = blk: {
    var columns: []const Column = &.{
        .{ .name = "slot", .type = .int, .range = .{ .min = 1, .max = 1 } },
        .{ .name = "format", .type = .int, .range = .{ .min = 1 } },
        .{ .name = "store_id", .type = .{ .text = .{ .min = 32, .max = 32 } }, .charset = "0123456789abcdef" },
        .{ .name = "store_selector", .type = .{ .text = .{ .min = 1, .max = store_path.max_bytes } } },
        .{ .name = "epoch", .type = .int, .range = .{ .min = 0 } },
        .{ .name = "commit_seq", .type = .int, .range = .{ .min = 0 } },
    };
    for (issued_identities) |issued| columns = columns ++ .{Column{ .name = issued.mark(), .type = .int, .range = .{ .min = 0 } }};
    break :blk columns ++ &[_]Column{
        .{ .name = "host_tool_set_id", .type = .int, .nullable = true },
        .{ .name = "catalog_etag", .type = .{ .text = .{ .min = 0, .max = 512 } }, .nullable = true },
        .{ .name = "catalog_generation", .type = .int, .nullable = true },
        .{ .name = "catalog_fetched_at", .type = .int, .nullable = true },
        .{ .name = "corpus_generation", .type = .{ .text = .{ .min = 32, .max = 32 } }, .nullable = true },
        .{ .name = "corpus_indexed", .type = .int, .nullable = true },
        .{ .name = "corpus_initial", .type = .int, .nullable = true },
        .{ .name = "corpus_field", .type = .int, .nullable = true },
        .{ .name = "corpus_byte_offset", .type = .int, .nullable = true },
        .{ .name = "corpus_chunk", .type = .int, .nullable = true },
        .{ .name = "corpus_skipping", .type = .flag, .nullable = true },
    };
};

/// The two columns every table carries (Drift's database rules: an indexed created_at and updated_at on every table):
/// the Host's second when rsql inserted the row and when it last wrote it. NULL marks a row written before Rui stamped them.
pub const stamp_columns = [_][]const u8{ "created_at", "updated_at" };

pub const tables = blk: {
    @setEvalBranchQuota(20_000);
    var stamped = written_tables;
    for (&stamped) |*table| {
        const engines: Engines = if (streamsPayload(table.*)) .mysql else .all;
        for (stamp_columns) |name| {
            if (hasColumn(table.*, name)) continue;
            // The stamp step ran before every step that adds a column, so the stamps come before what those added.
            var before: []const Column = &.{};
            var after: []const Column = &.{};
            for (table.columns) |column| {
                if (after.len != 0 or column.after_stamps) after = after ++ .{column} else before = before ++ .{column};
            }
            table.columns = before ++ .{Column{ .name = name, .type = .int, .nullable = true, .stamp = true, .engines = engines }} ++ after;
        }
    }
    break :blk stamped;
};

fn hasColumn(comptime table: Table, comptime name: []const u8) bool {
    for (table.columns) |column| if (std.mem.eql(u8, column.name, name)) return true;
    return false;
}

/// SQLite writes an unbounded payload as a zeroblob its writer then fills in place. That holds only while no column after
/// it stores bytes in the row: a stamp would make SQLite build the whole blob in memory. Such a table keeps its stamps on
/// MySQL, where the payload lives in content_chunk.
fn streamsPayload(comptime table: Table) bool {
    for (table.columns) |column| {
        if (column.engines == .sqlite and column.type == .bytes and column.type.bytes == null) return true;
    }
    return false;
}

const written_tables = blk: {
    @setEvalBranchQuota(200_000);
    break :blk [_]Table{
        .{
            .name = "store",
            .columns = store_columns,
            .primary_key = &.{"slot"},
            .foreign_keys = &.{
                references("host_tool_set_id", "tool_set", &.{"tool_set_id"}),
            },
        },
        .{
            .name = "content",
            .columns = &.{
                .{ .name = "content_id", .type = .int },
                .{ .name = "digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "byte_length", .type = .int, .check = r.of("byte_length>=0 AND byte_length<=1073737728", .{}) },
                .{ .name = "private", .type = .flag },
                .{ .name = "payload", .type = .{ .bytes = null }, .check = r.of("length(payload)=byte_length", .{}), .engines = .sqlite },
                .{ .name = "form", .type = .int, .default = "0", .check = r.of("form IN (0,1) AND (form=0 OR private=0)", .{}), .sqlite_added = true },
            },
            .primary_key = &.{"content_id"},
            .uniques = &.{&.{ "digest", "byte_length", "private" }},
        },
        .{
            .name = "content_chunk",
            .columns = &.{
                .{ .name = "content_id", .type = .int },
                .{ .name = "chunk_index", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "bytes", .type = .{ .bytes = .{ .min = 1, .max = content_chunk_bytes } } },
            },
            .primary_key = &.{ "content_id", "chunk_index" },
            .foreign_keys = &.{references("content_id", "content", content_reference)},
            .engines = .mysql,
        },
        .{
            .name = "content_part",
            .columns = &.{
                .{ .name = "content_id", .type = .int },
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "part_content_id", .type = .int },
            },
            .primary_key = &.{ "content_id", "ordinal" },
            .foreign_keys = &.{ references("content_id", "content", content_reference), references("part_content_id", "content", content_reference) },
            .checks = &.{
                r.of("part_content_id<>content_id", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "tool_record",
            .columns = &.{
                .{ .name = "tool_record_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "name", .type = .{ .text = .{ .min = 1, .max = tool_defs.max_name_bytes } }, .charset = "A-Za-z0-9_-" },
                .{ .name = "remote_name", .type = .{ .text = .{ .min = 0, .max = tool_defs.max_name_bytes } }, .charset = "A-Za-z0-9_-" },
                .{ .name = "owner", .type = .{ .tag = &.{ "rui", "provider", "mcp", "app", "imported" } } },
                .{
                    .name = "server",
                    .type = .{ .text = .{ .min = 0, .max = tool_defs.max_server_bytes } },
                    .check = r.of("@charset(server,'A-Za-z0-9_-') AND (owner='mcp' AND @octets(server)>0 OR owner<>'mcp' AND @octets(server)=0)", .{}),
                },
                .{
                    .name = "replay",
                    .type = .{ .text = .{ .min = 0, .max = 6 } },
                    .check = r.of("replay IN ('','unsafe','safe') AND (owner='app' AND replay<>'' OR owner<>'app' AND replay='')", .{}),
                },
                .{
                    .name = "restart_limit",
                    .type = .int,
                    .check = r.of("(owner='app' AND restart_limit BETWEEN 0 AND {max_app_restart_limit} OR owner<>'app' AND restart_limit=0)", .{ .max_app_restart_limit = tool_defs.max_app_restart_limit }),
                },
                .{
                    .name = "wait_ms",
                    .type = .int,
                    .check = r.of("(owner='app' AND wait_ms BETWEEN {min_app_wait_ms} AND {max_app_wait_ms} OR owner<>'app' AND wait_ms=0)", .{ .min_app_wait_ms = tool_defs.min_app_wait_ms, .max_app_wait_ms = tool_defs.max_app_wait_ms }),
                },
                .{ .name = "description_content_id", .type = .int },
                .{ .name = "input_schema_content_id", .type = .int },
            },
            .checks = &.{
                r.of("replay<>'unsafe' OR restart_limit=0", .{}),
            },
            .primary_key = &.{"tool_record_id"},
            .uniques = &.{&.{ "name", "remote_name", "owner", "server", "replay", "restart_limit", "wait_ms", "description_content_id", "input_schema_content_id" }},
            .foreign_keys = &.{
                references("description_content_id", "content", content_reference),
                references("input_schema_content_id", "content", content_reference),
            },
        },
        .{
            .name = "tool_set",
            .columns = &.{
                .{ .name = "tool_set_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "member_count", .type = .int, .check = r.of("member_count BETWEEN 0 AND {max_host_tool_records}", .{ .max_host_tool_records = tool_defs.max_host_tool_records }) },
            },
            .primary_key = &.{"tool_set_id"},
            .uniques = &.{&.{"digest"}},
        },
        .{
            .name = "tool_set_member",
            .columns = &.{
                .{ .name = "tool_set_id", .type = .int },
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "tool_record_id", .type = .int },
            },
            .primary_key = &.{ "tool_set_id", "ordinal" },
            .foreign_keys = &.{
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("tool_record_id", "tool_record", &.{"tool_record_id"}),
            },
            .without_rowid = true,
        },
        .{
            .name = "model_fact",
            .columns = &.{
                .{ .name = "model_id", .type = .{ .text = .{ .min = 1, .max = 256 } } },
                .{ .name = "context_window", .type = .int, .nullable = true },
                .{ .name = "efforts", .type = .int, .range = .{ .min = 0, .max = 63 } },
                .{ .name = "openai_listed", .type = .flag },
                .{ .name = "generation", .type = .int },
                .{ .name = "output_limit", .type = .int, .nullable = true, .range = .{ .min = 0, .max = 4294967295 } },
            },
            .primary_key = &.{"model_id"},
        },
        .{
            .name = "session",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .charset = "0123456789abcdefghjkmnpqrstvwxyz" },
                .{ .name = "workspace", .type = .{ .text = .{ .min = 1, .max = 4096 } } },
                provider_column,
                .{ .name = "prefix_seal", .type = .{ .bytes = .{ .min = prefix_seal.encoded_bytes, .max = prefix_seal.encoded_bytes } }, .nullable = true },
                .{ .name = "model", .type = .{ .text = .{ .min = 1, .max = 256 } } },
                .{ .name = "instructions_content_id", .type = .int },
                tool_set_column,
                .{ .name = "loaded_tool_set_id", .type = .int, .nullable = true },
                permission_mode_column,
                .{ .name = "output_schema_content_id", .type = .int, .nullable = true },
                .{ .name = "revision", .type = .int, .range = .{ .min = 1 } },
                compaction_trigger_column,
                .{ .name = "output_reservation", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                reasoning_effort_column,
                label_column,
                .{ .name = "created_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "next_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "created_seq", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "workspace_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "workspace_key", .type = .int },
                .{ .name = "parent_ref", .type = .{ .text = null }, .nullable = true },
                .{ .name = "obligation_since", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                .{ .name = "creator_ref", .type = .{ .text = null }, .nullable = true, .sqlite_added = true, .check = r.of("creator_ref IS NULL OR creator_ref<>session_ref", .{}) },
                .{ .name = "archive_seq", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                .{ .name = "app_tool_set_id", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                .{ .name = "app_lane", .type = .{ .text = null }, .nullable = true, .sqlite_added = true, .check = r.of("app_lane IS NULL OR @octets(app_lane)=6", .{}) },
                // The pin command that set the Session's Overview rank, or NULL once unpinned or never pinned.
                .{ .name = "pin_command_key", .type = .{ .text = null }, .nullable = true },
                // Whether the compaction trigger was derived from the default rather than chosen; NULL for a Session
                // configured before formats recorded it.
                .{ .name = "compaction_default_derived", .type = .flag, .nullable = true },
                // The foreign conversation this Session imports (#2081): all NULL for a Session no import bound.
                .{ .name = "import_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "import_source_system", .type = .{ .text = .{ .min = 1, .max = history_import.max_system_bytes } }, .nullable = true },
                .{ .name = "import_source_version", .type = .{ .text = .{ .min = 1, .max = history_import.max_version_bytes } }, .nullable = true },
                .{ .name = "import_source_id", .type = .{ .text = .{ .min = 1, .max = history_import.max_source_id_bytes } }, .nullable = true },
                .{ .name = "import_transcript_version", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "import_next_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "import_lost_calls", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "import_dropped_reasoning", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "import_begun_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "import_sealed_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                // The facts the loop rules read about the Session's open Turn (session_head.zig), as the Access that
                // last wrote the Session folded them; NULL until the Store derives them at open.
                .{ .name = "head", .type = .{ .bytes = .{ .min = 2, .max = session_head.encoding.max_bytes } }, .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{"session_ref"},
            .uniques = &.{ &.{"created_seq"}, &.{"import_id"}, &.{ "import_source_system", "import_source_id" } },
            .checks = &.{
                r.of("workspace_key>0 AND workspace_key<=created_seq", .{}),
                r.of("parent_ref IS NULL OR parent_ref<>session_ref", .{}),
                r.of("(import_id IS NULL AND import_source_system IS NULL AND import_source_version IS NULL AND import_source_id IS NULL AND import_transcript_version IS NULL AND import_next_ordinal IS NULL AND import_lost_calls IS NULL AND import_dropped_reasoning IS NULL AND import_begun_at IS NULL AND import_sealed_at IS NULL) OR " ++
                    "(import_id IS NOT NULL AND import_source_system IS NOT NULL AND import_source_version IS NOT NULL AND import_source_id IS NOT NULL AND import_transcript_version IS NOT NULL AND import_next_ordinal IS NOT NULL AND import_lost_calls IS NOT NULL AND import_dropped_reasoning IS NOT NULL AND import_begun_at IS NOT NULL)", .{}),
            },
            .foreign_keys = &.{
                references("instructions_content_id", "content", content_reference),
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("loaded_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("output_schema_content_id", "content", content_reference),
                references("parent_ref", "session", session_reference),
                references("creator_ref", "session", session_reference),
                references("archive_seq", "command", &.{"command_seq"}),
                references("app_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("app_lane", "session", session_reference),
                references("pin_command_key", "command", command_reference),
            },
        },
        .{
            .name = "command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = .{ .max = 128 } } },
                .{ .name = "kind", .type = .int, .range = .{ .min = 1, .max = 10 } },
                .{ .name = "target", .type = .{ .text = .{ .max = 128 } } },
                .{ .name = "input_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "primary_content_id", .type = .int, .nullable = true, .holds = .value },
                .{ .name = "secondary_content_id", .type = .int, .nullable = true },
                .{ .name = "accepted", .type = .flag },
                .{ .name = "code", .type = .{ .text = .{ .max = 96 } } },
                .{ .name = "revision", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "created", .type = .flag },
                .{ .name = "command_seq", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "missing_settings", .type = .int, .nullable = true, .check = r.of("missing_settings IS NULL AND code<>'missing_settings' OR missing_settings IS NOT NULL AND code='missing_settings' AND missing_settings BETWEEN 1 AND 7", .{}) },
                // The ids a model interruption, a permission decision or an Action control names, as sent: a u64 past
                // the integer range is kept as its two's complement, so a refused request still replays its target.
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "operation_id", .type = .int, .nullable = true },
                .{ .name = "action_id", .type = .int, .nullable = true },
                .{ .name = "decision", .type = .{ .tag = &.{ "allow_once", "deny" } }, .nullable = true },
                .{ .name = "archived", .type = .flag, .nullable = true },
                .{ .name = "pinned", .type = .flag, .nullable = true },
                .{ .name = "selection", .type = .{ .tag = &.{ "background", "final" } }, .nullable = true },
                .{ .name = "selection_position", .type = .int, .nullable = true, .check = r.of("selection_position>0", .{}) },
                .{ .name = "resolution_position", .type = .int, .nullable = true, .check = r.of("resolution_position>0", .{}) },
                // A Session stop's selection: present exactly when the command stopped its Session.
                .{ .name = "session_ref", .type = .{ .text = null }, .nullable = true },
                .{ .name = "selected_turn_id", .type = .int, .nullable = true },
                .{ .name = "stop_position", .type = .int, .nullable = true, .check = r.of("stop_position>0", .{}) },
                .{ .name = "admission_cutoff", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "action_cutoff", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "stopped_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "parent_caused", .type = .flag, .nullable = true },
            },
            .primary_key = &.{"command_seq"},
            .uniques = &.{&.{"command_key"}},
            .foreign_keys = &.{
                references("primary_content_id", "content", content_reference),
                references("secondary_content_id", "content", content_reference),
                references("session_ref", "session", session_reference),
                references("selected_turn_id", "turn", &.{"turn_id"}),
            },
            .checks = &.{
                r.of("(selection IS NULL)=(selection_position IS NULL)", .{}),
                r.of("(session_ref IS NULL AND selected_turn_id IS NULL AND stop_position IS NULL AND admission_cutoff IS NULL AND action_cutoff IS NULL AND stopped_at IS NULL AND parent_caused IS NULL) OR (session_ref IS NOT NULL AND admission_cutoff IS NOT NULL AND action_cutoff IS NOT NULL AND stopped_at IS NOT NULL AND parent_caused IS NOT NULL)", .{}),
            },
        },
        .{
            .name = "session_revision",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "workspace", .type = .{ .text = null } },
                provider_column,
                codec_column,
                codec_options_column,
                .{ .name = "model", .type = .{ .text = null } },
                .{ .name = "instructions_content_id", .type = .int },
                .{ .name = "instructions_updated", .type = .flag },
                tool_set_column,
                .{ .name = "loaded_tool_set_id", .type = .int, .nullable = true },
                permission_mode_column,
                .{ .name = "output_schema_content_id", .type = .int, .nullable = true },
                compaction_trigger_column,
                .{ .name = "output_reservation", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                reasoning_effort_column,
                label_column,
                .{ .name = "effort_source_revision", .type = .int, .default = "1", .check = r.of("effort_source_revision>0 AND effort_source_revision<=revision", .{}) },
                .{ .name = "app_tool_set_id", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                // Host-written compaction instructions (#1650) and the app's metadata (#1654) as of this revision.
                .{ .name = "compaction_instructions_content_id", .type = .int, .nullable = true },
                .{ .name = "metadata_content_id", .type = .int, .nullable = true },
                // The settings this revision changed, one bit per revision tag's ordinal, with the Activity position
                // and time of the change; NULL for a revision that changed nothing a reader sees (#2369).
                .{ .name = "changed_fields", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "change_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "changed_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                // The Operation whose provider refused this revision's effort, with that refusal's position and time.
                .{ .name = "refused_operation_id", .type = .int, .nullable = true },
                .{ .name = "refused_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "refused_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
            },
            .primary_key = &.{ "session_ref", "revision" },
            .uniques = &.{&.{"command_key"}},
            .checks = &.{
                r.of("(changed_fields IS NULL)=(change_position IS NULL) AND (changed_fields IS NULL)=(changed_at IS NULL) AND (changed_fields IS NULL OR revision>1)", .{}),
                r.of("(refused_operation_id IS NULL)=(refused_position IS NULL) AND (refused_operation_id IS NULL)=(refused_at IS NULL)", .{}),
            },
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("command_key", "command", command_reference),
                references("instructions_content_id", "content", content_reference),
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("loaded_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("app_tool_set_id", "tool_set", &.{"tool_set_id"}),
                .{ .columns = &.{ "session_ref", "effort_source_revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
                references("output_schema_content_id", "content", content_reference),
                references("compaction_instructions_content_id", "content", content_reference),
                references("metadata_content_id", "content", content_reference),
                .{ .columns = &.{ "refused_operation_id", "session_ref", "revision" }, .references = "model_call", .referenced = &.{ "operation_id", "session_ref", "effort_source_revision" } },
            },
            .without_rowid = true,
        },
        .{
            .name = "admission",
            .columns = &.{
                .{ .name = "admission_id", .type = .int, .range = .{ .min = 1 }, .read_by = .both },
                .{ .name = "session_ref", .type = .{ .text = null }, .read_by = .both },
                .{ .name = "command_key", .type = .{ .text = null }, .read_by = .both },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "admitted_at", .type = .int, .range = .{ .min = 1 }, .read_by = .both },
                .{ .name = "retry_turn_id", .type = .int, .nullable = true },
                .{ .name = "source_kind", .type = .int, .nullable = true, .range = .{ .min = 1, .max = 5 } },
                .{ .name = "content_id", .type = .int, .nullable = true, .read_by = .both, .holds = .value },
                .{ .name = "admission_position", .type = .int, .nullable = true, .check = r.of("admission_position>0", .{}) },
                .{ .name = "sender_session_ref", .type = .{ .text = null }, .nullable = true, .read_by = .both },
                .{ .name = "source_action_id", .type = .int, .nullable = true },
            },
            .primary_key = &.{"admission_id"},
            .uniques = &.{ &.{"command_key"}, &.{"retry_turn_id"}, &.{"source_action_id"}, &.{ "admission_id", "source_kind" } },
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("command_key", "command", command_reference),
                references("turn_id", "turn", &.{"turn_id"}),
                references("retry_turn_id", "turn", &.{"turn_id"}),
                references("content_id", "content", content_reference),
                references("sender_session_ref", "session", session_reference),
                references("source_action_id", "action_operation", &.{"action_id"}),
            },
            .checks = &.{
                r.of("(retry_turn_id IS NULL)=(source_kind IS NOT NULL)", .{}),
                r.of("(source_kind IS NULL)=(content_id IS NULL)", .{}),
                r.of("source_action_id IS NULL OR sender_session_ref IS NULL", .{}),
                r.of("(source_kind IS NULL AND admission_position IS NULL AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=1 AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=2 AND sender_session_ref IS NOT NULL) OR (source_kind=3 AND source_action_id IS NOT NULL) OR (source_kind IN (4,5) AND sender_session_ref IS NULL)", .{}),
            },
            .relation_checks = &.{
                .{ .name = "failed_turn", .rule = r.of("retry_turn_id IS NULL OR EXISTS(SELECT 1 FROM turn t WHERE t.turn_id=admission.retry_turn_id AND t.session_ref=admission.session_ref AND t.outcome_code IS NOT NULL AND t.outcome_code<>'completed' AND t.outcome_code<>'cancelled')", .{}) },
            },
        },
        .{
            .name = "action_value",
            .columns = &.{
                .{ .name = "action_id", .type = .int },
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "handle", .type = .{ .text = .{ .min = 32, .max = 32 } }, .charset = "0-9a-f" },
                .{ .name = "publication_key", .type = .{ .text = .{ .min = 1, .max = 128 } } },
                .{ .name = "content_id", .type = .int },
                .{ .name = "admission_id", .type = .int, .nullable = true },
                .{ .name = "published_at", .type = .int, .range = .{ .min = 1 } },
            },
            .primary_key = &.{ "action_id", "ordinal" },
            .uniques = &.{ &.{ "handle", "publication_key" }, &.{"admission_id"} },
            .foreign_keys = &.{ references("action_id", "action_operation", &.{"action_id"}), references("content_id", "content", content_reference), references("admission_id", "admission", &.{"admission_id"}) },
            .without_rowid = true,
        },
        .{
            .name = "turn",
            .columns = &.{
                .{ .name = "turn_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "first_admission_id", .type = .int },
                .{ .name = "input_cutoff", .type = .int, .check = r.of("input_cutoff>=first_admission_id", .{}) },
                .{ .name = "operation_id", .type = .int },
                .{ .name = "outcome_code", .type = .{ .text = .{ .min = 1, .max = 96 } }, .nullable = true },
                .{ .name = "outcome_content_id", .type = .int, .nullable = true },
                .{ .name = "outcome_position", .type = .int, .nullable = true, .check = r.of("outcome_position>0", .{}) },
                .{ .name = "outcome_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "continuation_operation_id", .type = .int, .nullable = true, .check = r.of("continuation_operation_id IS NULL OR continuation_operation_id<=operation_id", .{}) },
                .{ .name = "outcome_report_code", .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_part_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "outcome_report_message", .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "outcome_report_code_cut", .type = .flag, .default = "0", .sqlite_added = true },
                .{ .name = "outcome_report_message_cut", .type = .flag, .default = "0", .sqlite_added = true },
                // Set on a Turn a history import's item opened (#2081); NULL on every other Turn.
                .{ .name = "imported", .type = .flag, .nullable = true },
            },
            .primary_key = &.{"turn_id"},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("first_admission_id", "admission", &.{"admission_id"}),
                references("outcome_content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(outcome_code IS NULL)=(outcome_at IS NULL)", .{}),
            },
        },
        // A link from a child Session to its parent (#2369 P6, was session_link and session_link). Kinds 1 and 2
        // forward an approval or an ending to the parent, delivered at `position`; kind 3 is a stop the child owes because
        // its parent stopped at `cause_position`, open until `settled`.
        .{
            .name = "session_link",
            .columns = &.{
                .{ .name = "link_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "target_ref", .type = .{ .text = null } },
                .{ .name = "child_ref", .type = .{ .text = null } },
                .{ .name = "kind", .type = .int, .range = .{ .min = 1, .max = 3 } },
                .{ .name = "source_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 0, .max = 0 } },
                .{ .name = "delivered_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "message_delivered", .type = .flag, .nullable = true },
                .{ .name = "suppress_message", .type = .flag, .default = "0" },
                .{ .name = "cause_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "settled", .type = .flag, .nullable = true },
            },
            .primary_key = &.{"link_id"},
            .uniques = &.{&.{ "target_ref", "kind", "source_id" }},
            .checks = &.{
                r.of("(position IS NULL)=(delivered_at IS NULL)", .{}),
                r.of("target_ref<>child_ref", .{}),
                r.of("(kind=3)=(source_id IS NULL)", .{}),
                r.of("(kind=3)=(cause_position IS NOT NULL)", .{}),
                r.of("(kind=3)=(settled IS NOT NULL)", .{}),
                r.of("kind<3 OR (position IS NULL AND message_delivered IS NULL AND suppress_message=0)", .{}),
            },
            .foreign_keys = &.{
                references("target_ref", "session", session_reference),
                references("child_ref", "session", session_reference),
            },
        },
        .{
            .name = "model_call",
            .columns = &.{
                .{ .name = "operation_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "turn_id", .type = .int },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "settings_revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "input_cutoff", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "admission_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "purpose", .type = .flag, .default = "0" },
                compaction_trigger_column,
                .{ .name = "output_reservation", .type = .int, .range = .{ .min = 0 } },
                reasoning_effort_column,
                .{ .name = "output_item_count", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "attempt_ordinal", .type = .int, .check = r.of("attempt_ordinal BETWEEN 1 AND {maximum_attempts}", .{ .maximum_attempts = retry_policy.maximum_attempts }) },
                .{ .name = "auth_refresh_claimed", .type = .flag, .default = "0" },
                .{ .name = "retry_due_at_ms", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "last_failure_code", .type = .{ .text = .{ .min = 1, .max = 96 } }, .nullable = true },
                .{ .name = "resolution_code", .type = .{ .text = .{ .min = 1, .max = 96 } }, .nullable = true },
                .{ .name = "resolution_content_id", .type = .int, .nullable = true },
                .{ .name = "response_id", .type = .{ .text = .{ .max = 256 } }, .nullable = true },
                .{ .name = "model_evidence", .type = .{ .bytes = .{ .min = 7, .max = 775 } }, .nullable = true },
                .{ .name = "request_id", .type = .{ .text = .{ .max = 256 } }, .nullable = true },
                .{ .name = "usage_uncached_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "usage_cache_read_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "usage_cache_write_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "usage_output_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "interrupted_by_command_key", .type = .{ .text = null }, .nullable = true },
                .{ .name = "attempt_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "retry_scheduled_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "resolved_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "history_floor", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "history_level", .type = .int, .nullable = true, .range = .{ .min = 1, .max = 3 } },
                .{ .name = "history_dropped", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                tool_set_column,
                .{ .name = "effort_source_revision", .type = .int, .default = "1", .check = r.of("effort_source_revision>0 AND effort_source_revision<=settings_revision", .{}) },
                .{ .name = "previous_reasoning_effort", .type = reasoning_effort_column.type, .nullable = true },
                .{ .name = "effort_update", .type = .flag, .default = "0", .check = r.of("(effort_update=0 OR reasoning_effort IS NOT NULL)", .{}) },
                .{ .name = "previous_effort_override", .type = reasoning_effort_column.type, .nullable = true },
                .{ .name = "latency_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "first_event_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "context_window", .type = .int, .range = .{ .min = 0, .max = 4294967295 } },
                .{ .name = "output_limit", .type = .int, .default = "32000", .sqlite_added = true, .range = .{ .min = 0, .max = 4294967295 } },
                // What the provider said when it refused this call's effort, kept beside the refusal that
                // `session_revision.refused_operation_id` names; all empty for every other call (#2369).
                .{ .name = "refusal_report_code", .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_part_bytes } }, .nullable = true },
                .{ .name = "refusal_report_message", .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_bytes } }, .nullable = true },
                .{ .name = "refusal_report_code_cut", .type = .flag, .default = "0" },
                .{ .name = "refusal_report_message_cut", .type = .flag, .default = "0" },
                // The import item that wrote this Operation (#2081): which one, so an imported head's `first_kept`
                // resolves to a position, and that an import wrote it, so `compaction_writer` reads its compaction
                // as the Host's own plain text. NULL on every Operation a live admission opened.
                .{ .name = "import_ordinal", .type = .int, .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{"operation_id"},
            .uniques = &.{&.{ "operation_id", "session_ref" }},
            .foreign_keys = &.{
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("turn_id", "turn", &.{"turn_id"}),
                references("resolution_content_id", "content", content_reference),
                references("interrupted_by_command_key", "command", command_reference),
                .{ .columns = &.{ "session_ref", "settings_revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
            },
            .checks = &.{
                r.of("(usage_uncached_tokens IS NULL AND usage_cache_read_tokens IS NULL AND usage_cache_write_tokens IS NULL AND usage_output_tokens IS NULL) OR (usage_uncached_tokens IS NOT NULL AND usage_cache_read_tokens IS NOT NULL AND usage_cache_write_tokens IS NOT NULL AND usage_output_tokens IS NOT NULL)", .{}),
                r.of("(resolution_code IS NULL AND retry_due_at_ms IS NOT NULL) OR (resolution_code IS NOT NULL AND retry_due_at_ms IS NULL)", .{}),
                r.of("(resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_at IS NOT NULL AND retry_scheduled_at IS NULL AND resolved_at IS NULL) OR (resolution_code IS NULL AND retry_due_at_ms>0 AND attempt_at IS NULL AND retry_scheduled_at IS NOT NULL AND resolved_at IS NULL) OR (resolution_code IS NOT NULL AND attempt_at IS NULL AND retry_scheduled_at IS NULL AND resolved_at IS NOT NULL)", .{}),
                r.of("(@same(resolution_code,'interrupted') AND interrupted_by_command_key IS NOT NULL) OR (coalesce(resolution_code,'')!='interrupted' AND interrupted_by_command_key IS NULL)", .{}),
                r.of("(history_floor IS NULL AND history_level IS NULL AND history_dropped IS NULL) OR (history_floor IS NOT NULL AND purpose=1 AND ((history_level IS NULL AND history_dropped IS NULL) OR (history_level IS NOT NULL AND history_dropped IS NOT NULL)))", .{}),
            },
        },
        .{
            .name = "context_capture",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "sequence", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "kind", .type = .{ .tag = &.{ "skill", "agents_md" } } },
                .{ .name = "admission_id", .type = .int, .nullable = true },
                .{ .name = "position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "name", .type = .{ .text = .{ .min = 1, .max = 64 } }, .nullable = true, .charset = "a-z0-9-" },
                .{ .name = "directory", .type = .{ .text = .{ .min = 1, .max = 4096 } }, .nullable = true },
                .{ .name = "directory_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } }, .nullable = true },
                .{ .name = "content_id", .type = .int },
                .{ .name = "recorded_at", .type = .int, .range = .{ .min = 1 } },
            },
            .primary_key = &.{ "session_ref", "sequence" },
            .uniques = &.{&.{ "admission_id", "position" }},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("admission_id", "admission", &.{"admission_id"}),
                references("content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(kind='skill' AND admission_id IS NOT NULL AND position IS NOT NULL AND name IS NOT NULL AND directory IS NULL AND directory_digest IS NULL) OR (kind='agents_md' AND admission_id IS NULL AND position IS NULL AND name IS NULL AND directory IS NOT NULL AND directory_digest IS NOT NULL)", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "conversation_entry",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "entry_ordinal", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "session_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "entry_kind", .type = .int, .range = .{ .min = 1, .max = 5 } },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "source_admission_id", .type = .int, .nullable = true },
                .{ .name = "source_kind", .type = .int, .nullable = true },
                .{ .name = "source_revision", .type = .int, .nullable = true },
                // The skills catalog snapshot this entry announced; the newest such entry names the catalog the
                // Session offers now. Set on a skills entry and NULL on every other (#2369).
                .{ .name = "catalog_content_id", .type = .int, .nullable = true },
                .{ .name = "source_skill_admission_id", .type = .int, .nullable = true },
                .{ .name = "source_skill_position", .type = .int, .nullable = true },
                .{ .name = "source_operation_id", .type = .int, .nullable = true },
                .{ .name = "source_item_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "content_id", .type = .int, .holds = .value },
                .{ .name = "recorded_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "source_capture_sequence", .type = .int, .nullable = true },
            },
            .primary_key = &.{ "session_ref", "entry_ordinal" },
            .uniques = &.{ &.{"source_admission_id"}, &.{ "session_ref", "session_position" }, &.{ "session_ref", "source_revision" }, &.{ "source_skill_admission_id", "source_skill_position" }, &.{ "session_ref", "source_capture_sequence" } },
            .foreign_keys = &.{
                references("turn_id", "turn", &.{"turn_id"}),
                references("source_admission_id", "admission", &.{"admission_id"}),
                .{ .columns = &.{ "source_admission_id", "source_kind" }, .references = "admission", .referenced = &.{ "admission_id", "source_kind" } },
                references("source_operation_id", "model_call", &.{"operation_id"}),
                references("content_id", "content", content_reference),
                .{ .columns = &.{ "session_ref", "source_revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
                references("catalog_content_id", "content", content_reference),
                .{ .columns = &.{ "source_skill_admission_id", "source_skill_position" }, .references = "context_capture", .referenced = &.{ "admission_id", "position" } },
                .{ .columns = &.{ "session_ref", "source_capture_sequence" }, .references = "context_capture", .referenced = &.{ "session_ref", "sequence" } },
                .{ .columns = &.{ "source_operation_id", "source_item_ordinal" }, .references = "model_output_item", .referenced = &.{ "operation_id", "item_ordinal" } },
            },
            .checks = &.{
                r.of("(entry_kind=1)=(source_kind IS NOT NULL)", .{}),
                r.of("(entry_kind=3)=(source_item_ordinal IS NOT NULL)", .{}),
                r.of("(turn_id IS NULL)=(catalog_content_id IS NOT NULL)", .{}),
                r.of("(source_skill_admission_id IS NULL)=(source_skill_position IS NULL)", .{}),
                r.of("(entry_kind=4)=(source_skill_position IS NOT NULL)", .{}),
                r.of("(entry_kind=5)=(source_capture_sequence IS NOT NULL)", .{}),
                r.of("(entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND catalog_content_id IS NULL) OR (source_revision IS NULL AND catalog_content_id IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NOT NULL) OR (entry_kind=4 AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NULL) OR (entry_kind=5 AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NULL)", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "model_output_item",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "item_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "session_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "item_kind", .type = .int, .range = .{ .min = 1, .max = 5 } },
                .{ .name = "message_content_id", .type = .int, .nullable = true, .check = r.of("(message_content_id IS NOT NULL)=(item_kind=2)", .{}) },
                .{ .name = "attempt_ordinal", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "item_id_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "replay_omits_reasoning_text", .type = .flag, .check = r.of("(replay_omits_reasoning_text=0 OR item_kind=1)", .{}) },
                .{ .name = "phase", .type = .int, .default = "0", .check = r.of("phase IN (0,1,2) AND (phase=0 OR item_kind=2)", .{}) },
                .{ .name = "extras_content_id", .type = .int },
                .{ .name = "part_count", .type = .int, .check = r.of("part_count>=0 AND (part_count=0 OR item_kind IN (1,2))", .{}) },
                .{ .name = "hosted_action", .type = .int, .nullable = true, .check = r.of("hosted_action IN (0,1,2,3) AND (hosted_action IS NOT NULL)=(item_kind=5)", .{}) },
                .{ .name = "hosted_pattern_content_id", .type = .int, .nullable = true, .check = r.of("hosted_pattern_content_id IS NULL OR item_kind=5", .{}) },
                .{ .name = "call_failed", .type = .flag, .default = "0", .check = r.of("(call_failed=0 OR item_kind=5)", .{}) },
                // The tool call a kind-3 item proposes, with its rejection or its accepted Action's kind; all NULL on
                // every other item (#2369).
                .{ .name = "call_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "name_content_id", .type = .int, .nullable = true },
                .{ .name = "call_id_content_id", .type = .int, .nullable = true },
                .{ .name = "arguments_content_id", .type = .int, .nullable = true },
                .{ .name = "call_label", .type = .{ .text = .{ .min = 1, .max = 200 } }, .nullable = true },
                .{ .name = "call_subject", .type = .{ .text = .{ .min = 1, .max = 6 } }, .nullable = true },
                .{ .name = "field_metadata", .type = .{ .bytes = .{ .min = 120, .max = 120 } }, .nullable = true },
                .{ .name = "rejection_code", .type = .{ .tag = &.{ "unknown_tool", "invalid_arguments" } }, .nullable = true },
                .{ .name = "rejection_content_id", .type = .int, .nullable = true },
                .{ .name = "acceptance_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "action_kind", .type = .int, .nullable = true, .range = .{ .min = 1, .max = 1 } },
            },
            .primary_key = &.{ "operation_id", "item_ordinal" },
            .uniques = &.{ &.{ "session_ref", "session_position" }, &.{ "operation_id", "item_id_digest" }, &.{ "operation_id", "call_ordinal" }, &.{ "operation_id", "call_id_content_id" }, &.{ "operation_id", "call_ordinal", "action_kind" } },
            .foreign_keys = &.{
                references("operation_id", "model_call", &.{"operation_id"}),
                references("message_content_id", "content", content_reference),
                references("extras_content_id", "content", content_reference),
                references("hosted_pattern_content_id", "content", content_reference),
                .{ .columns = &.{ "operation_id", "session_ref" }, .references = "model_call", .referenced = &.{ "operation_id", "session_ref" } },
                references("name_content_id", "content", content_reference),
                references("call_id_content_id", "content", content_reference),
                references("arguments_content_id", "content", content_reference),
                references("rejection_content_id", "content", content_reference),
            },
            .checks = &.{
                // Only a kind-3 item is a proposed call, but a Settlement writes the item row in an earlier batch
                // than the call's content rows, so a kind-3 item carries no ordinal until that batch lands. A
                // reader that needs the whole proposal set waits for `reads.callsWrittenSql` (#2369).
                r.of("call_ordinal IS NULL OR item_kind=3", .{}),
                // A call's fields are set together: its four parts with its ordinal, the rest only beside them, and
                // exactly one of an Action or a refusal. Kept as small rules so each one's whole row domain is checked.
                r.of("(call_ordinal IS NULL)=(name_content_id IS NULL)", .{}),
                r.of("(call_ordinal IS NULL)=(call_id_content_id IS NULL)", .{}),
                r.of("(call_ordinal IS NULL)=(arguments_content_id IS NULL)", .{}),
                r.of("(call_ordinal IS NULL)=(field_metadata IS NULL)", .{}),
                r.of("call_ordinal IS NOT NULL OR (call_label IS NULL AND call_subject IS NULL AND rejection_code IS NULL AND rejection_content_id IS NULL AND acceptance_position IS NULL AND action_kind IS NULL)", .{}),
                r.of("call_ordinal IS NULL OR (rejection_code IS NULL AND rejection_content_id IS NULL AND acceptance_position IS NULL AND @same(action_kind,1)) OR " ++
                    "(rejection_code IS NOT NULL AND rejection_content_id IS NOT NULL AND acceptance_position IS NOT NULL AND action_kind IS NULL)", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "model_output_part",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "item_ordinal", .type = .int },
                .{ .name = "part_ordinal", .type = .int, .range = .{ .min = 0 } },
                // 1 and 2 are the item's content and summary arrays; 3 is a hosted call's target, which takes no part
                // kind and no text, and whose target text is the content row `extras_content_id` names (#2369).
                .{ .name = "part_array", .type = .int, .check = r.of("part_array IN (1,2,3)", .{}) },
                .{ .name = "part_kind", .type = .int, .check = r.of("part_kind=0 OR (part_kind IN (1,2,4) AND part_array=1) OR (part_kind=3 AND part_array=2)", .{}) },
                .{ .name = "text_length", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "text_content_id", .type = .int, .nullable = true },
                .{ .name = "extras_content_id", .type = .int },
            },
            .primary_key = &.{ "operation_id", "item_ordinal", "part_ordinal" },
            .foreign_keys = &.{
                references("text_content_id", "content", content_reference),
                references("extras_content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(text_length IS NOT NULL)=(part_kind IN (1,2)) AND (text_content_id IS NOT NULL)=(part_kind IN (3,4))", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "action_operation",
            .columns = &.{
                .{ .name = "action_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "parent_operation_id", .type = .int },
                .{ .name = "call_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "tool_kind", .type = .int, .range = .{ .min = 1, .max = 1 } },
                .{ .name = "permission_revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "authorized", .type = .flag },
                .{ .name = "attempt_ordinal", .type = .int, .default = "0", .check = r.of("attempt_ordinal IN (0,1)", .{}) },
                .{ .name = "bash_timeout_override_ms", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "attempt_timeout_ms", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "sender_handle", .type = .{ .text = .{ .min = 32, .max = 32 } }, .nullable = true, .charset = "0-9a-f" },
                .{
                    .name = "resolution_code",
                    .type = .{ .tag = &.{ "denied", "cancelled", "succeeded", "failed", "timed_out", "indeterminate", "storage_failed", "spawn_failed", "infrastructure_shutdown" } },
                    .nullable = true,
                },
                .{ .name = "resolution_content_id", .type = .int, .nullable = true, .holds = .value },
                .{ .name = "acceptance_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "attempt_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "decided_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "resolved_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "approval_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "background_content_id", .type = .int, .nullable = true, .sqlite_added = true, .holds = .value },
                .{ .name = "background_position", .type = .int, .nullable = true, .check = r.of("(background_content_id IS NULL AND background_position IS NULL) OR (background_content_id IS NOT NULL AND background_position IS NOT NULL AND background_position>0 AND (acceptance_position IS NULL OR background_position<acceptance_position))", .{}), .sqlite_added = true },
                .{ .name = "background_at", .type = .int, .nullable = true, .check = r.of("(background_position IS NULL AND background_at IS NULL) OR (background_position IS NOT NULL AND background_at IS NOT NULL AND background_at>0)", .{}), .sqlite_added = true },
                .{ .name = "outcome_text", .type = .{ .text = .{ .min = 0, .max = 200 } }, .nullable = true, .sqlite_added = true },
                .{ .name = "outcome_link_at", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "outcome_link_session", .type = .{ .text = .{ .min = 1, .max = 128 } }, .nullable = true, .sqlite_added = true },
                .{
                    .name = "outcome_completion",
                    .type = .int,
                    .nullable = true,
                    .sqlite_added = true,
                    .check = r.of("(outcome_text IS NULL AND outcome_link_at IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL) OR (resolution_code IS NOT NULL AND outcome_text IS NOT NULL AND outcome_completion IS NOT NULL AND outcome_completion IN (0,1) AND (outcome_link_at IS NULL)=(outcome_link_session IS NULL))", .{}),
                },
                // An app call's wait (#2369, was app_call): set together when the Action's runner is the app, NULL on
                // every other Action. `app_wait_until` is NULL while the call waits for approval or after its wait ended.
                .{ .name = "app_wait_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = tool_defs.min_app_wait_ms, .max = tool_defs.max_app_wait_ms } },
                .{ .name = "app_wait_until", .type = .int, .nullable = true, .sqlite_added = true, .check = r.of("app_wait_until IS NULL OR (app_wait_ms IS NOT NULL AND app_wait_until>=0)", .{}) },
                .{ .name = "app_restarts_left", .type = .int, .nullable = true, .sqlite_added = true, .check = r.of("app_restarts_left IS NULL OR (app_wait_ms IS NOT NULL AND app_restarts_left BETWEEN 0 AND " ++ std.fmt.comptimePrint("{d}", .{tool_defs.max_app_restart_limit}) ++ ")", .{}) },
                // The task a server holds for this Action (#2369, was action_task): all set once the Action is handed to
                // its server, all NULL before and on every other Action.
                .{ .name = "task_server", .type = .{ .text = .{ .min = 1, .max = tool_defs.max_server_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "task_id", .type = .{ .text = .{ .min = 1, .max = @import("../mcp_task_limits.zig").max_task_id_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "task_ttl_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "task_poll_interval_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "task_handed_at", .type = .int, .nullable = true, .sqlite_added = true, .check = r.of("(task_handed_at IS NULL AND task_server IS NULL AND task_id IS NULL AND task_ttl_ms IS NULL AND task_poll_interval_ms IS NULL) OR (task_handed_at IS NOT NULL AND task_handed_at>0 AND task_server IS NOT NULL AND task_id IS NOT NULL)", .{}) },
            },
            .primary_key = &.{"action_id"},
            .uniques = &.{&.{ "parent_operation_id", "call_ordinal" }},
            .foreign_keys = &.{
                references("parent_operation_id", "model_call", &.{"operation_id"}),
                references("session_ref", "session", session_reference),
                references("resolution_content_id", "content", content_reference),
                references("background_content_id", "content", content_reference),
                .{ .columns = &.{ "parent_operation_id", "session_ref" }, .references = "model_call", .referenced = &.{ "operation_id", "session_ref" } },
                .{ .columns = &.{ "parent_operation_id", "call_ordinal", "tool_kind" }, .references = "model_output_item", .referenced = &.{ "operation_id", "call_ordinal", "action_kind" } },
                .{ .columns = &.{ "session_ref", "permission_revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
            },
            .checks = &.{
                r.of("@distinct(resolution_code,'denied') OR (authorized=0 AND attempt_ordinal=0)", .{}),
                r.of("(attempt_ordinal=0 AND attempt_timeout_ms IS NULL) OR (attempt_ordinal=1 AND attempt_timeout_ms IS NOT NULL)", .{}),
                r.of("(resolution_code IS NULL AND resolution_content_id IS NULL AND acceptance_position IS NULL) OR (resolution_code IS NOT NULL AND resolution_content_id IS NOT NULL AND acceptance_position IS NOT NULL)", .{}),
                r.of("(attempt_ordinal=1)=(attempt_at IS NOT NULL)", .{}),
                r.of("(authorized=1)=(decided_at IS NOT NULL)", .{}),
                r.of("(resolution_code IS NULL)=(resolved_at IS NULL)", .{}),
            },
        },
        .{
            .name = "action_stop",
            .columns = &.{
                .{ .name = "stop_key", .type = .{ .text = .{ .max = 130 } } },
                .{ .name = "source_action_id", .type = .int },
                .{ .name = "target_action_id", .type = .int },
            },
            .primary_key = &.{"stop_key"},
            .uniques = &.{&.{"source_action_id"}},
            .foreign_keys = &.{
                references("source_action_id", "action_operation", &.{"action_id"}),
                references("target_action_id", "action_operation", &.{"action_id"}),
            },
            .checks = &.{
                r.of("source_action_id<>target_action_id", .{}),
            },
            .without_rowid = true,
        },
    };
};

pub const indexes = written_indexes ++ blk: {
    @setEvalBranchQuota(20_000);
    var stamps: [tables.len * stamp_columns.len]Index = undefined;
    for (tables, 0..) |table, at| {
        for (stamp_columns, 0..) |name, offset| stamps[at * stamp_columns.len + offset] = .{ .name = table.name ++ "_" ++ name, .table = table.name, .columns = &.{name} };
    }
    break :blk stamps;
};

const written_indexes = [_]Index{
    .{ .name = "conversation_entry_activity_user", .table = "conversation_entry", .columns = &.{ "session_ref", "entry_kind", "source_kind", "session_position" } },
    .{ .name = "conversation_entry_activity_assistant", .table = "conversation_entry", .columns = &.{ "session_ref", "entry_kind", "session_position" } },
    .{ .name = "action_stop_target", .table = "action_stop", .columns = &.{"target_action_id"} },
    .{ .name = "action_operation_app_due", .table = "action_operation", .columns = &.{ "app_wait_until", "action_id" } },
    .{ .name = "content_part_by_part", .table = "content_part", .columns = &.{"part_content_id"} },
    .{ .name = "session_obligation_parent", .table = "session", .columns = &.{ "parent_ref", "obligation_since", "session_ref" }, .where = "obligation_since IS NOT NULL" },
    .{ .name = "session_link_owed_message", .table = "session_link", .columns = &.{ "target_ref", "message_delivered" } },
    .{ .name = "session_workspace_list", .table = "session", .columns = &.{ "workspace_digest", "created_seq" } },
    .{ .name = "session_creator", .table = "session", .columns = &.{ "creator_ref", "session_ref" } },
    .{ .name = "session_tab", .table = "session", .columns = &.{ "archive_seq", "created_seq" } },
    .{ .name = "turn_one_active_per_session", .table = "turn", .columns = &.{"session_ref"}, .unique = true, .where = "outcome_code IS NULL" },
    .{ .name = "turn_tool_continuation", .table = "turn", .columns = &.{"operation_id"}, .where = "outcome_code IS NULL AND continuation_operation_id=operation_id" },
    .{ .name = "admission_activity", .table = "admission", .columns = &.{ "session_ref", "source_kind", "admission_position" } },
    .{ .name = "admission_session_order", .table = "admission", .columns = &.{ "session_ref", "turn_id", "admission_id" } },
    .{ .name = "admission_pending", .table = "admission", .columns = &.{ "admission_id", "session_ref" }, .where = "turn_id IS NULL" },
    .{ .name = "admission_session_pending", .table = "admission", .columns = &.{ "session_ref", "admission_id" }, .where = "turn_id IS NULL" },
    .{ .name = "admission_session_id", .table = "admission", .columns = &.{ "session_ref", "admission_id", "source_kind" } },
    .{ .name = "admission_person", .table = "admission", .columns = &.{ "session_ref", "admission_position" }, .where = "source_kind=1" },
    .{ .name = "admission_unpositioned", .table = "admission", .columns = &.{"session_ref"}, .where = "source_kind IS NOT NULL AND admission_position IS NULL" },
    .{ .name = "admission_position", .table = "admission", .columns = &.{ "session_ref", "admission_position" } },
    .{ .name = "context_capture_directory", .table = "context_capture", .columns = &.{ "session_ref", "directory_digest" } },
    .{ .name = "command_target_order", .table = "command", .columns = &.{ "target", "kind", "command_seq" } },
    .{ .name = "command_action", .table = "command", .columns = &.{"action_id"} },
    .{ .name = "session_revision_instructions", .table = "session_revision", .columns = &.{ "session_ref", "instructions_content_id" } },
    .{ .name = "session_revision_output_schema", .table = "session_revision", .columns = &.{ "session_ref", "output_schema_content_id" } },
    .{ .name = "command_stop_exclusion", .table = "command", .columns = &.{ "session_ref", "admission_cutoff", "stop_position" } },
    .{ .name = "command_stop_unpositioned", .table = "command", .columns = &.{"session_ref"}, .where = "session_ref IS NOT NULL AND stop_position IS NULL" },
    .{ .name = "command_stop_position", .table = "command", .columns = &.{ "session_ref", "stop_position" } },
    .{ .name = "command_stop_turn", .table = "command", .columns = &.{"selected_turn_id"} },
    .{ .name = "session_parent", .table = "session", .columns = &.{"parent_ref"}, .where = "parent_ref IS NOT NULL" },
    .{ .name = "session_link_owed", .table = "session_link", .columns = &.{ "settled", "child_ref" } },
    .{ .name = "session_link_message", .table = "session_link", .columns = &.{ "message_delivered", "source_id" } },
    .{ .name = "session_link_open", .table = "session_link", .columns = &.{"link_id"}, .where = "position IS NULL AND kind<3" },
    .{ .name = "session_link_feed", .table = "session_link", .columns = &.{ "target_ref", "position" } },
    .{ .name = "action_operation_session_order", .table = "action_operation", .columns = &.{ "session_ref", "action_id" } },
    .{ .name = "action_operation_sender_handle", .table = "action_operation", .columns = &.{"sender_handle"}, .unique = true, .where = "sender_handle IS NOT NULL" },
    .{ .name = "action_operation_acceptance", .table = "action_operation", .columns = &.{ "session_ref", "acceptance_position" } },
    .{ .name = "action_operation_session_results", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "acceptance_position" }, .where = "acceptance_position IS NOT NULL AND background_position IS NULL" },
    .{ .name = "action_operation_approval", .table = "action_operation", .columns = &.{ "session_ref", "approval_position" }, .where = "approval_position IS NOT NULL" },
    .{ .name = "action_operation_unaccepted", .table = "action_operation", .columns = &.{"session_ref"}, .where = "acceptance_position IS NULL" },
    .{ .name = "action_operation_executable", .table = "action_operation", .columns = &.{"action_id"}, .where = "authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0" },
    .{ .name = "action_operation_unresolved_attempt", .table = "action_operation", .columns = &.{"action_id"}, .where = "resolution_code IS NULL AND attempt_ordinal=1" },
    .{ .name = "action_operation_indeterminate", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "call_ordinal" }, .where = "resolution_code='indeterminate'" },
    // A call's ordinal is set on a kind-3 item and on no other, so this predicate holds exactly the Session's calls,
    // in the order a page over an Operation's calls walks them (#2369).
    .{ .name = "model_output_call_order", .table = "model_output_item", .columns = &.{ "session_ref", "operation_id", "call_ordinal" }, .where = "call_ordinal IS NOT NULL" },
    .{ .name = "model_output_call_results", .table = "model_output_item", .columns = &.{ "session_ref", "operation_id", "acceptance_position" }, .where = "acceptance_position IS NOT NULL" },
    .{ .name = "model_output_call_acceptance", .table = "model_output_item", .columns = &.{ "session_ref", "acceptance_position" }, .where = "acceptance_position IS NOT NULL" },
    .{ .name = "model_call_retry_due", .table = "model_call", .columns = &.{ "retry_due_at_ms", "operation_id" }, .where = "resolution_code IS NULL AND " ++ r.render(retryAllowanceOpen("")) },
    .{ .name = "model_call_retry_exhausted", .table = "model_call", .columns = &.{"operation_id"}, .where = r.render(retryExhausted("")) },
    .{ .name = "model_call_session_history", .table = "model_call", .columns = &.{ "session_ref", "operation_id" } },
    .{ .name = "action_operation_background", .table = "action_operation", .columns = &.{ "session_ref", "background_position" } },
    .{ .name = "action_operation_background_results", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "background_position" }, .where = "background_position IS NOT NULL" },
    .{ .name = "action_operation_background_ready", .table = "action_operation", .columns = &.{ "parent_operation_id", "action_id" }, .where = "background_position IS NOT NULL AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0" },
    .{ .name = "action_operation_awaiting", .table = "action_operation", .columns = &.{ "session_ref", "action_id" }, .where = "authorized=0 AND resolution_code IS NULL" },
    .{ .name = "model_call_turn_history", .table = "model_call", .columns = &.{ "turn_id", "operation_id" } },
    .{ .name = "session_revision_refused_operation", .table = "session_revision", .columns = &.{ "refused_operation_id", "session_ref", "revision" } },
    .{ .name = "session_revision_change", .table = "session_revision", .columns = &.{ "session_ref", "change_position" } },
    .{ .name = "session_revision_refusal", .table = "session_revision", .columns = &.{ "session_ref", "refused_position" } },
    .{ .name = "model_call_effort_source", .table = "model_call", .columns = &.{ "operation_id", "session_ref", "effort_source_revision" }, .unique = true },
    .{ .name = "model_call_admission", .table = "model_call", .columns = &.{ "session_ref", "admission_position" } },
    .{ .name = "model_call_context_history", .table = "model_call", .columns = &.{ "session_ref", "admission_position" }, .where = oneOf("resolution_code", &accepted_resolutions) },
    .{ .name = "model_call_compaction_bases", .table = "model_call", .columns = &.{ "session_ref", "admission_position" }, .where = "purpose=1 AND " ++ resolutionIs("resolution_code", .compacted) },
    // An imported head's floor read takes one Operation by the import item that wrote it (#2081).
    .{ .name = "model_call_import_ordinal", .table = "model_call", .columns = &.{ "session_ref", "import_ordinal" } },
    .{ .name = "conversation_entry_history", .table = "conversation_entry", .columns = &.{ "session_ref", "session_position" } },
    .{ .name = "model_output_history", .table = "model_output_item", .columns = &.{ "session_ref", "session_position" } },
    .{ .name = "model_output_call_history", .table = "model_output_item", .columns = &.{ "session_ref", "session_position" }, .where = "item_kind=3" },
    .{ .name = "model_output_hosted_history", .table = "model_output_item", .columns = &.{ "session_ref", "session_position" }, .where = "item_kind=5" },
    .{ .name = "model_output_compaction_history", .table = "model_output_item", .columns = &.{ "session_ref", "session_position" }, .where = "item_kind=4" },
    .{ .name = "model_output_reasoning_history", .table = "model_output_item", .columns = &.{ "session_ref", "session_position" }, .where = "item_kind=1" },
    .{ .name = "model_output_compaction_anchor", .table = "model_output_item", .columns = &.{ "operation_id", "item_ordinal" }, .where = "item_kind=4" },
    .{ .name = "turn_session_latest", .table = "turn", .columns = &.{ "session_ref", "turn_id DESC" } },
    .{ .name = "turn_unpositioned", .table = "turn", .columns = &.{"session_ref"}, .where = "(outcome_code IS NULL)!=(outcome_position IS NULL)" },
    .{ .name = "turn_outcome_unpositioned", .table = "turn", .columns = &.{"session_ref"}, .where = "outcome_position IS NULL" },
    .{ .name = "turn_outcome_position", .table = "turn", .columns = &.{ "session_ref", "outcome_position" } },
};

test "retry rules render the SQL the store runs, bare or under an alias" {
    const max = retry_policy.maximum_attempts;
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("attempt_ordinal<{d}", .{max}),
        comptime r.render(retryAllowanceOpen("")),
    );
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("o.attempt_ordinal<{d}", .{max}),
        comptime r.render(retryAllowanceOpen("o")),
    );
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal={d}", .{max}),
        comptime r.render(retryExhausted("")),
    );
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("o.resolution_code IS NULL AND o.retry_due_at_ms=0 AND o.attempt_ordinal={d}", .{max}),
        comptime r.render(retryExhausted("o")),
    );
}
