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
const session_state = @import("../session_state.zig");
const r = @import("rules/rule.zig");

pub const Dialect = enum { sqlite, mysql };

pub fn retryAllowanceOpen(comptime t: []const u8) r.Expr {
    return r.of("{t}.attempt_ordinal<{max}", .{ .t = t, .max = retry_policy.maximum_attempts });
}

pub fn retryExhausted(comptime t: []const u8) r.Expr {
    return r.of("{t}.resolved_at=0 AND {t}.retry_due_at_ms=0 AND {t}.attempt_ordinal={max}", .{ .t = t, .max = retry_policy.maximum_attempts });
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
    text_role: ?enum { exact, content } = null,
    nullable: bool = false,
    default: ?[]const u8 = null,
    range: ?Range = null,
    initial: ?[]const u8 = null,
    charset: ?[]const u8 = null,
    check: ?r.Expr = null,
    engines: Engines = .all,
    sqlite_added: bool = false,
    stamp: bool = false,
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

pub const ForeignKey = struct {
    columns: []const []const u8,
    references: []const u8,
    referenced: []const []const u8,
};

pub const Class = enum { sessions, interned, config, store };

pub const Table = struct {
    name: []const u8,
    class: Class = .sessions,
    columns: []const Column,
    primary_key: []const []const u8,
    uniques: []const []const []const u8 = &.{},
    foreign_keys: []const ForeignKey = &.{},
    owned_through: []const ForeignKey = &.{},
    owner: ?[]const u8 = null,
    checks: []const r.Expr = &.{},
    relation_checks: []const struct { name: []const u8, rule: r.Expr } = &.{},
    without_rowid: bool = false,
    engines: Engines = .all,
};

pub fn exactText(_: Table, column: Column) bool {
    return switch (column.type) {
        .tag => true,
        .text => column.text_role == .exact,
        .int, .flag, .bytes => false,
    };
}

pub const Index = struct {
    pub const Fixed = struct { column: []const u8, value: ?i64 };
    mysql_fixed: []const Fixed = &.{},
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

const provider_column: Column = .{ .name = "provider", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 16 } }, .check = r.of("@initial(provider,'a-z') AND @charset(provider,'a-z0-9_-')", .{}) };
const codec_column: Column = .{ .name = "codec", .text_role = .exact, .type = .{ .text = .{ .min = 3, .max = 40 } } };
const codec_options_column: Column = .{ .name = "codec_options", .type = .{ .bytes = .{ .min = 1, .max = 512 } }, .nullable = true };
const tool_set_column: Column = .{ .name = "tool_set_id", .type = .int, .range = .{ .min = 1 } };
const permission_mode_column: Column = .{ .name = "permission_mode", .type = .int, .range = .{ .min = 0, .max = 1 } };
const compaction_trigger_column: Column = .{ .name = "compaction_trigger", .type = .int, .nullable = true, .range = .{ .min = 1 } };
const reasoning_effort_column: Column = .{ .name = "reasoning_effort", .type = .{ .tag = &.{ "none", "low", "medium", "high", "xhigh", "max", "persistent" } }, .nullable = true };
const label_column: Column = .{ .name = "label", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = 100 } }, .nullable = true };

pub const content_chunk_bytes = 128 * 1024;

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
    .{ .column = "birth_id", .table = "session" },
    .{ .column = "command_seq", .table = "command" },
    .{ .column = "admission_id", .table = "admission" },
    .{ .column = "tool_record_id", .table = "tool_record" },
    .{ .column = "tool_set_id", .table = "tool_set" },
    .{ .column = "inbox_id", .table = "session_inbox" },
    .{ .column = "outbox_id", .table = "session_mail" },
};
const store_columns = blk: {
    const columns: []const Column = &.{
        .{ .name = "slot", .type = .int, .range = .{ .min = 1, .max = 1 } },
        .{ .name = "format", .type = .int, .range = .{ .min = 1 } },
        .{ .name = "store_id", .text_role = .exact, .type = .{ .text = .{ .min = 32, .max = 32 } }, .charset = "0123456789abcdef" },
        .{ .name = "store_selector", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = store_path.max_bytes } } },
        .{ .name = "epoch", .type = .int, .range = .{ .min = 0 } },
    };
    break :blk columns ++ &[_]Column{
        .{ .name = "host_tool_set_id", .type = .int, .nullable = true },
        .{ .name = "catalog_etag", .text_role = .exact, .type = .{ .text = .{ .min = 0, .max = 512 } }, .nullable = true },
        .{ .name = "catalog_generation", .type = .int, .nullable = true },
        .{ .name = "catalog_fetched_at", .type = .int, .nullable = true },
        .{ .name = "corpus_generation", .text_role = .exact, .type = .{ .text = .{ .min = 32, .max = 32 } }, .nullable = true },
        .{ .name = "corpus_indexed", .type = .int, .nullable = true },
        .{ .name = "corpus_initial", .type = .int, .nullable = true },
        .{ .name = "corpus_field", .type = .int, .nullable = true },
        .{ .name = "corpus_byte_offset", .type = .int, .nullable = true },
        .{ .name = "corpus_chunk", .type = .int, .nullable = true },
        .{ .name = "corpus_skipping", .type = .flag, .nullable = true },
    };
};

pub const max_lanes = 16;

const store_lane_columns = blk: {
    var columns: []const Column = &.{
        .{ .name = "lane", .type = .int, .range = .{ .min = 0, .max = max_lanes - 1 } },
        .{ .name = "commit_seq", .type = .int, .range = .{ .min = 0 } },
    };
    for (issued_identities) |issued| columns = columns ++ .{Column{ .name = issued.mark(), .type = .int, .range = .{ .min = 0 } }};
    break :blk columns;
};

pub const session_context_max_bytes = 2048;

pub const stamp_columns = [_][]const u8{ "created_at", "updated_at" };

pub const tables = blk: {
    @setEvalBranchQuota(20_000);
    var stamped = written_tables;
    for (&stamped) |*table| {
        for (table.columns) |column| {
            if ((column.type == .text) != (column.text_role != null))
                @compileError(table.name ++ "." ++ column.name ++ ": specify text_role exactly for text columns");
        }
        const engines: Engines = if (streamsPayload(table.*)) .mysql else .all;
        for (stamp_columns) |name| {
            if (hasColumn(table.*, name)) continue;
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

/// SQLite: a zeroblob is filled in place only while no later column in the row stores bytes;
/// otherwise SQLite builds the whole blob in memory.
fn streamsPayload(comptime table: Table) bool {
    for (table.columns) |column| {
        if (column.engines == .sqlite and column.type == .bytes and column.type.bytes == null) return true;
    }
    return false;
}

const create_key = [_][]const u8{ "sender_ref", "sender_seq", "target_ref", "target_seq", "outbox_id" };
const create_columns = [_]Column{
    .{ .name = "sender_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
    .{ .name = "sender_seq", .type = .int, .range = .{ .min = 1 } },
    .{ .name = "target_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
    .{ .name = "target_seq", .type = .int, .range = .{ .min = 1 } },
    .{ .name = "outbox_id", .type = .int, .range = .{ .min = 1 } },
};

const written_tables = blk: {
    @setEvalBranchQuota(200_000);
    break :blk [_]Table{
        .{
            .name = "store",
            .class = .store,
            .columns = store_columns,
            .primary_key = &.{"slot"},
            .foreign_keys = &.{
                references("host_tool_set_id", "tool_set", &.{"tool_set_id"}),
            },
        },
        .{
            .name = "store_lane",
            .class = .store,
            .columns = store_lane_columns,
            .primary_key = &.{"lane"},
        },
        .{
            .name = "session_publication",
            .class = .store,
            .columns = &.{
                .{ .name = "slot", .type = .int, .range = .{ .min = 1, .max = 1 } },
                .{ .name = "last_seq", .type = .int, .range = .{ .min = 0 } },
            },
            .primary_key = &.{"slot"},
        },
        .{
            .name = "content",
            .class = .interned,
            .columns = &.{
                .{ .name = "content_id", .type = .int },
                .{ .name = "digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "byte_length", .type = .int, .check = r.of("byte_length>=0 AND byte_length<=1073737728", .{}) },
                .{ .name = "private", .type = .flag },
                .{ .name = "payload", .type = .{ .bytes = null }, .check = r.of("length(payload)=byte_length", .{}), .engines = .sqlite },
                .{ .name = "form", .type = .int, .default = "0", .check = r.of("form IN (0,1) AND (form=0 OR private=0)", .{}), .sqlite_added = true },
                .{ .name = "head", .type = .{ .bytes = .{ .min = 1, .max = content_chunk_bytes } }, .nullable = true, .engines = .mysql, .after_stamps = true },
            },
            .primary_key = &.{"content_id"},
            .uniques = &.{&.{ "digest", "byte_length", "private" }},
        },
        .{
            .name = "content_chunk",
            .class = .interned,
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
            .class = .interned,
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
            .class = .interned,
            .columns = &.{
                .{ .name = "tool_record_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "name", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = tool_defs.max_name_bytes } }, .charset = "A-Za-z0-9_-" },
                .{ .name = "remote_name", .text_role = .exact, .type = .{ .text = .{ .min = 0, .max = tool_defs.max_name_bytes } }, .charset = "A-Za-z0-9_-" },
                .{ .name = "owner", .type = .{ .tag = &.{ "rui", "provider", "mcp", "app", "imported" } } },
                .{
                    .name = "server",
                    .text_role = .exact,
                    .type = .{ .text = .{ .min = 0, .max = tool_defs.max_server_bytes } },
                    .check = r.of("@charset(server,'A-Za-z0-9_-') AND (owner='mcp' AND @octets(server)>0 OR owner<>'mcp' AND @octets(server)=0)", .{}),
                },
                .{
                    .name = "replay",
                    .text_role = .exact,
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
            .class = .interned,
            .columns = &.{
                .{ .name = "tool_set_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "member_count", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "detail", .text_role = .content, .type = .{ .text = null }, .check = r.of("detail IS NULL OR @octets(detail)>=2", .{}), .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{"tool_set_id"},
            .uniques = &.{&.{"digest"}},
        },
        .{
            .name = "tool_set_member",
            .class = .interned,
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
            .class = .config,
            .columns = &.{
                .{ .name = "model_id", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 256 } } },
                .{ .name = "context_window", .type = .int, .nullable = true },
                .{ .name = "efforts", .type = .int, .range = .{ .min = 0, .max = 127 } },
                .{ .name = "openai_listed", .type = .flag },
                .{ .name = "generation", .type = .int },
                .{ .name = "output_limit", .type = .int, .nullable = true, .range = .{ .min = 0, .max = 4294967295 } },
            },
            .primary_key = &.{"model_id"},
        },
        .{
            .name = "session",
            .columns = &.{
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = .{ .min = 6, .max = 6 } }, .charset = "0123456789abcdefghjkmnpqrstvwxyz" },
                .{ .name = "workspace", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 4096 } } },
                provider_column,
                .{ .name = "model", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 256 } } },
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
                .{ .name = "created_seq", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "birth_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "workspace_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "workspace_key", .type = .int },
                .{ .name = "parent_ref", .text_role = .exact, .type = .{ .text = null }, .nullable = true },
                .{ .name = "obligation_since", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                .{ .name = "creator_ref", .text_role = .exact, .type = .{ .text = null }, .nullable = true, .sqlite_added = true, .check = r.of("creator_ref IS NULL OR creator_ref<>session_ref", .{}) },
                .{ .name = "archive_seq", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                .{ .name = "app_tool_set_id", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 1 } },
                .{ .name = "app_lane", .text_role = .exact, .type = .{ .text = null }, .nullable = true, .sqlite_added = true, .check = r.of("app_lane IS NULL OR @octets(app_lane)=6", .{}) },
                .{ .name = "pin_command_key", .text_role = .exact, .type = .{ .text = null }, .nullable = true },
                .{ .name = "compaction_default_derived", .type = .flag, .nullable = true },
                .{ .name = "import_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "import_source_system", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = history_import.max_system_bytes } }, .nullable = true },
                .{ .name = "import_source_version", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = history_import.max_version_bytes } }, .nullable = true },
                .{ .name = "import_source_id", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = history_import.max_source_id_bytes } }, .nullable = true },
                .{ .name = "import_transcript_version", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "import_next_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "import_lost_calls", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "import_dropped_reasoning", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "import_begun_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "import_sealed_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "discover_mcp", .type = .flag, .nullable = true, .after_stamps = true },
                .{ .name = "parent_seq", .type = .int, .nullable = true, .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "follow_defaults", .type = .flag, .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{"session_ref"},
            .uniques = &.{ &.{"created_seq"}, &.{"birth_id"}, &.{"import_id"}, &.{ "import_source_system", "import_source_id" } },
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
            .name = "session_model_choice",
            .columns = &.{
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "model", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 256 } } },
                provider_column,
            },
            .primary_key = &.{ "session_ref", "model" },
            .foreign_keys = &.{references("session_ref", "session", session_reference)},
            .without_rowid = true,
        },
        .{
            .name = "session_state",
            .columns = &.{
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = .{ .min = 6, .max = 6 } } },
                .{ .name = "state_version", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "next_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "open_turn_id", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "open_call_id", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "open_action_count", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "detail", .text_role = .exact, .type = .{ .text = .{ .min = 7, .max = session_state.detail.max_bytes } }, .nullable = true, .after_stamps = true },
                .{ .name = "turn_continues", .type = .flag, .default = "0", .after_stamps = true },
                .{ .name = "effort_binding", .type = .int, .nullable = true, .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "effort_revision", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "effort_first", .type = reasoning_effort_column.type, .nullable = true, .after_stamps = true },
                .{ .name = "effort_last", .type = reasoning_effort_column.type, .nullable = true, .after_stamps = true },
                .{ .name = "effort_override", .type = reasoning_effort_column.type, .nullable = true, .after_stamps = true },
                .{ .name = "context", .text_role = .content, .type = .{ .text = .{ .min = 2, .max = session_context_max_bytes } }, .nullable = true, .after_stamps = true },
                .{ .name = "context_base_position", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "prefix_seal", .type = .{ .bytes = .{ .min = prefix_seal.encoded_bytes, .max = prefix_seal.encoded_bytes } }, .nullable = true, .after_stamps = true },
                .{ .name = "history_entry_bytes", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "history_entry_parts", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "history_item_bytes", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "history_result_bytes", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "history_result_parts", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "queue_first", .type = .int, .nullable = true, .range = .{ .min = 1 }, .after_stamps = true },
                .{ .name = "first_parts_position", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "context_base_operation", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "offer_key", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
                .{ .name = "offer_set", .type = .int, .default = "0", .range = .{ .min = 0 }, .after_stamps = true },
            },
            .primary_key = &.{"session_ref"},
            .owned_through = &.{references("session_ref", "session", session_reference)},
        },
        .{
            .name = "command",
            .columns = &.{
                .{ .name = "command_key", .text_role = .exact, .type = .{ .text = .{ .max = 128 } } },
                .{ .name = "kind", .type = .int, .range = .{ .min = 1, .max = 10 } },
                .{ .name = "target", .text_role = .exact, .type = .{ .text = .{ .max = 128 } } },
                .{ .name = "input_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "primary_content_id", .type = .int, .nullable = true, .holds = .value },
                .{ .name = "secondary_content_id", .type = .int, .nullable = true },
                .{ .name = "accepted", .type = .flag },
                .{ .name = "code", .text_role = .exact, .type = .{ .text = .{ .max = 96 } } },
                .{ .name = "revision", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "created", .type = .flag },
                .{ .name = "command_seq", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "missing_settings", .type = .int, .nullable = true, .check = r.of("missing_settings IS NULL AND code<>'missing_settings' OR missing_settings IS NOT NULL AND code='missing_settings' AND missing_settings BETWEEN 1 AND 7", .{}) },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "operation_id", .type = .int, .nullable = true },
                .{ .name = "action_id", .type = .int, .nullable = true },
                .{ .name = "decision", .type = .{ .tag = &.{ "allow_once", "deny" } }, .nullable = true },
                .{ .name = "archived", .type = .flag, .nullable = true },
                .{ .name = "pinned", .type = .flag, .nullable = true },
                .{ .name = "selection", .type = .{ .tag = &.{ "background", "final" } }, .nullable = true },
                .{ .name = "selection_position", .type = .int, .nullable = true, .check = r.of("selection_position>0", .{}) },
                .{ .name = "resolution_position", .type = .int, .nullable = true, .check = r.of("resolution_position>0", .{}) },
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null }, .nullable = true },
                .{ .name = "selected_turn_id", .type = .int, .nullable = true },
                .{ .name = "stop_position", .type = .int, .nullable = true, .check = r.of("stop_position>0", .{}) },
                .{ .name = "admission_cutoff", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "action_cutoff", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "stopped_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "parent_caused", .type = .flag, .nullable = true },
            },
            .primary_key = &.{"command_seq"},
            .uniques = &.{&.{"command_key"}},
            .owned_through = &.{references("target", "session", session_reference)},
            .owner = "target",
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
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "command_key", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "workspace", .text_role = .exact, .type = .{ .text = null } },
                provider_column,
                codec_column,
                codec_options_column,
                .{ .name = "model", .text_role = .exact, .type = .{ .text = null } },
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
                .{ .name = "compaction_instructions_content_id", .type = .int, .nullable = true },
                .{ .name = "metadata_content_id", .type = .int, .nullable = true },
                .{ .name = "changed_fields", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "change_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "changed_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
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
                .{ .name = "admission_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "command_key", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "admitted_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "retry_turn_id", .type = .int, .nullable = true },
                .{ .name = "source_kind", .type = .int, .nullable = true, .range = .{ .min = 1, .max = 5 } },
                .{ .name = "content_id", .type = .int, .nullable = true, .holds = .value },
                .{ .name = "admission_position", .type = .int, .nullable = true, .check = r.of("admission_position>0", .{}) },
                .{ .name = "sender_session_ref", .text_role = .exact, .type = .{ .text = null }, .nullable = true },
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
                .{ .name = "handle", .text_role = .exact, .type = .{ .text = .{ .min = 32, .max = 32 } }, .charset = "0-9a-f" },
                .{ .name = "publication_key", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 128 } } },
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
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "first_admission_id", .type = .int },
                .{ .name = "input_cutoff", .type = .int, .check = r.of("input_cutoff>=first_admission_id", .{}) },
                .{ .name = "operation_id", .type = .int },
                .{ .name = "outcome_code", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 96 } }, .nullable = true },
                .{ .name = "outcome_content_id", .type = .int, .nullable = true },
                .{ .name = "outcome_position", .type = .int, .nullable = true, .check = r.of("outcome_position>0", .{}) },
                .{ .name = "outcome_at", .type = .int, .default = "0", .range = .{ .min = 0 } },
                .{ .name = "outcome_report_code", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_part_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "outcome_report_message", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "outcome_report_code_cut", .type = .flag, .default = "0", .sqlite_added = true },
                .{ .name = "outcome_report_message_cut", .type = .flag, .default = "0", .sqlite_added = true },
                .{ .name = "imported", .type = .flag, .nullable = true },
            },
            .primary_key = &.{"turn_id"},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("first_admission_id", "admission", &.{"admission_id"}),
                references("outcome_content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(outcome_code IS NULL)=(outcome_at=0)", .{}),
            },
            .relation_checks = &.{
                .{ .name = "one_open_turn", .rule = r.of("outcome_at<>0 OR NOT EXISTS(SELECT 1 FROM turn o WHERE o.outcome_at=0 AND o.session_ref=turn.session_ref AND o.turn_id<>turn.turn_id)", .{}) },
            },
        },
        .{
            .name = "session_child",
            .columns = &.{
                .{ .name = "sender_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "sender_seq", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "child_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "child_seq", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "retired", .type = .flag, .default = "0" },
                .{ .name = "since", .type = .int, .nullable = true, .range = .{ .min = 1 }, .after_stamps = true },
                .{ .name = "last_mail_id", .type = .int, .nullable = true, .range = .{ .min = 1 }, .after_stamps = true },
            },
            .primary_key = &.{ "sender_ref", "sender_seq", "child_ref", "child_seq" },
            .owned_through = &.{references("sender_ref", "session", session_reference)},
            .owner = "sender_ref",
            .without_rowid = true,
        },
        .{
            .name = "session_outbox",
            .columns = &.{
                .{ .name = "sender_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "sender_seq", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "target_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "target_seq", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "outbox_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "origin_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "origin_seq", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "cause_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "kind", .type = .{ .text = .{ .min = 1, .max = 16 } }, .text_role = .exact },
                .{ .name = "answer", .type = .flag, .nullable = true },
                .{ .name = "since", .type = .int, .nullable = true, .range = .{ .min = 1 }, .after_stamps = true },
                .{ .name = "reply_code", .type = .{ .text = .{ .min = 1, .max = 32 } }, .text_role = .exact, .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{ "sender_ref", "sender_seq", "target_ref", "target_seq", "outbox_id" },
            .owned_through = &.{references("sender_ref", "session", session_reference)},
            .owner = "sender_ref",
            .without_rowid = true,
        },
        .{
            .name = "session_mail",
            .columns = &.{
                .{ .name = "sender_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "sender_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "target_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "target_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "outbox_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "kind", .type = .{ .tag = &.{ "create", "stop", "ending", "input", "event", "owed", "message", "approval", "reply" } } },
                .{ .name = "inline_value", .type = .{ .bytes = .{ .min = 3, .max = 256 } }, .nullable = true },
                .{ .name = "content_id", .type = .int, .nullable = true, .range = .{ .min = 1 }, .holds = .value },
                .{ .name = "delivered", .type = .flag, .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{ "sender_ref", "target_ref", "outbox_id" },
            .uniques = &.{&.{"outbox_id"}},
            .checks = &.{r.of("(inline_value IS NULL)=(content_id IS NOT NULL)", .{})},
            .foreign_keys = &.{references("content_id", "content", content_reference)},
            .owned_through = &.{references("sender_ref", "session", session_reference)},
            .owner = "sender_ref",
            .without_rowid = true,
        },
        .{
            .name = "session_received",
            .columns = &.{
                .{ .name = "target_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "target_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "sender_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "sender_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "through_id", .type = .int, .range = .{ .min = 1 } },
            },
            .primary_key = &.{ "target_ref", "target_birth", "sender_ref", "sender_birth" },
            .owned_through = &.{references("target_ref", "session", session_reference)},
            .owner = "target_ref",
            .without_rowid = true,
        },
        .{
            .name = "pending_child_result",
            .columns = &.{
                .{ .name = "target_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "target_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "source_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "source_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "turn_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "order_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "kind", .type = .{ .tag = &.{ "ending", "input" } } },
                .{ .name = "frame_content_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "since", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "delivered", .type = .flag, .nullable = true, .after_stamps = true },
            },
            .primary_key = &.{ "target_ref", "target_birth", "source_ref", "source_birth", "turn_id" },
            .foreign_keys = &.{references("frame_content_id", "content", content_reference)},
            .owned_through = &.{references("target_ref", "session", session_reference)},
            .owner = "target_ref",
            .without_rowid = true,
        },
        .{
            .name = "birth_reservation",
            .columns = &.{
                .{ .name = "target_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "birth_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "command_key", .type = .{ .text = .{ .min = 1, .max = 128 } }, .text_role = .exact },
                .{ .name = "input_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "source", .type = .{ .tag = &.{ "configure", "message", "attached_agent", "standalone_agent" } } },
                .{ .name = "sender_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "sender_birth", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "request_id", .type = .int, .range = .{ .min = 1 }, .nullable = true },
            },
            .primary_key = &.{"target_ref"},
            .uniques = &.{ &.{"birth_id"}, &.{"command_key"}, &.{"request_id"} },
            .owned_through = &.{references("sender_ref", "session", session_reference)},
            .owner = "sender_ref",
            .without_rowid = true,
        },
        .{
            .name = "session_create",
            .columns = &(create_columns ++ [_]Column{
                .{ .name = "source", .type = .{ .tag = &.{ "configure", "message", "attached_agent", "standalone_agent" } } },
                .{ .name = "command_key", .text_role = .exact, .type = .{ .text = .{ .max = 128 } } },
                .{ .name = "input_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "workspace", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 4096 } } },
                .{ .name = "workspace_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "workspace_key", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "creator_ref", .text_role = .exact, .type = .{ .text = .{ .min = 6, .max = 6 } }, .nullable = true },
                .{ .name = "app_lane", .text_role = .exact, .type = .{ .text = .{ .min = 6, .max = 6 } }, .nullable = true },
                provider_column,
                codec_column,
                .{ .name = "model", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 256 } } },
                .{ .name = "instructions_content_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "output_schema_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "compaction_instructions_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "metadata_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                tool_set_column,
                .{ .name = "loaded_tool_set_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "app_tool_set_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                permission_mode_column,
                compaction_trigger_column,
                .{ .name = "output_reservation", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                reasoning_effort_column,
                label_column,
                .{ .name = "discover_mcp", .type = .flag, .nullable = true },
                .{ .name = "follow_defaults", .type = .flag, .nullable = true },
                .{ .name = "offer_key", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "offer_set", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "compaction_default_derived", .type = .flag, .nullable = true },
                .{ .name = "supplied_instructions", .type = .flag },
                .{ .name = "catalog_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "instruction_entry_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "task_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 }, .holds = .value },
                .{ .name = "action_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "parent_operation_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "turn_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "choice_model", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 256 } }, .nullable = true },
                .{ .name = "choice_connection", .text_role = .exact, .type = provider_column.type, .nullable = true, .check = r.of("@initial(choice_connection,'a-z') AND @charset(choice_connection,'a-z0-9_-')", .{}) },
                .{ .name = "capture_count", .type = .int, .range = .{ .min = 0 } },
            }),
            .primary_key = &create_key,
            .uniques = &.{ &.{"target_ref"}, &.{"target_seq"} },
            .checks = &.{
                r.of("(source='configure')=(task_content_id IS NULL)", .{}),
                r.of("task_content_id IS NOT NULL OR capture_count=0", .{}),
                r.of("(catalog_content_id IS NULL)=(instruction_entry_content_id IS NULL)", .{}),
                r.of("(source IN ('attached_agent','standalone_agent'))=(action_id IS NOT NULL)", .{}),
                r.of("(action_id IS NULL)=(parent_operation_id IS NULL) AND (action_id IS NULL)=(turn_id IS NULL)", .{}),
                r.of("(choice_model IS NULL)=(choice_connection IS NULL) AND (choice_model IS NULL OR action_id IS NOT NULL)", .{}),
            },
            .foreign_keys = &.{
                references("instructions_content_id", "content", content_reference),
                references("output_schema_content_id", "content", content_reference),
                references("compaction_instructions_content_id", "content", content_reference),
                references("metadata_content_id", "content", content_reference),
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("loaded_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("app_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("catalog_content_id", "content", content_reference),
                references("instruction_entry_content_id", "content", content_reference),
                references("task_content_id", "content", content_reference),
            },
            .owned_through = &.{references("sender_ref", "session", session_reference)},
            .owner = "sender_ref",
            .without_rowid = true,
        },
        .{
            .name = "session_create_capture",
            .columns = &(create_columns ++ [_]Column{
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "kind", .type = .{ .tag = &.{ "skill", "agents_md" } } },
                .{ .name = "name", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 64 } }, .nullable = true, .charset = "a-z0-9-" },
                .{ .name = "directory", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = 4096 } }, .nullable = true },
                .{ .name = "content_id", .type = .int, .range = .{ .min = 1 } },
            }),
            .primary_key = &(create_key ++ .{"ordinal"}),
            .checks = &.{
                r.of("(kind='skill')=(name IS NOT NULL) AND (kind='agents_md')=(directory IS NOT NULL)", .{}),
            },
            .foreign_keys = &.{references("content_id", "content", content_reference)},
            .owned_through = &.{references("sender_ref", "session", session_reference)},
            .owner = "sender_ref",
            .without_rowid = true,
        },
        .{
            .name = "failure_fact",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = .{ .min = 6, .max = 6 } }, .text_role = .exact },
                .{ .name = "session_created_seq", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "owner_kind", .type = .int, .range = .{ .min = 1, .max = 2 } },
                .{ .name = "owner_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "occurrence", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "edge", .type = .int, .range = .{ .min = 1, .max = 3 } },
                .{ .name = "observed_at", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "retry_due_ms", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "facts_v1", .type = .{ .bytes = .{ .min = 64, .max = 64 } } },
            },
            .primary_key = &.{ "session_ref", "session_created_seq", "owner_kind", "owner_id", "occurrence", "edge" },
            .owned_through = &.{references("session_ref", "session", session_reference)},
            .owner = "session_ref",
            .without_rowid = true,
        },
        .{
            .name = "session_inbox",
            .columns = &.{
                .{ .name = "inbox_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "target_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "source_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "kind", .text_role = .exact, .type = .{ .text = .{ .min = 4, .max = 8 } }, .check = r.of("kind IN ('approval','ending','stop')", .{}) },
                .{ .name = "source_id", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "message_delivered", .type = .flag, .nullable = true },
                .{ .name = "cause_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "applied_at", .type = .int, .default = "0", .range = .{ .min = 0 } },
                .{ .name = "outcome", .text_role = .exact, .type = .{ .text = .{ .min = 4, .max = 7 } }, .nullable = true, .check = r.of("outcome IN ('applied','gone')", .{}) },
                .{ .name = "frame_content_id", .type = .int, .nullable = true, .range = .{ .min = 1 }, .after_stamps = true },
            },
            .primary_key = &.{"inbox_id"},
            .checks = &.{
                r.of("target_ref<>source_ref", .{}),
                r.of("(kind='stop')=(source_id IS NULL)", .{}),
                r.of("(kind='stop')=(cause_position IS NOT NULL)", .{}),
                r.of("kind<>'stop' OR (position IS NULL AND message_delivered IS NULL)", .{}),
                r.of("(applied_at=0)=(outcome IS NULL)", .{}),
            },
            .foreign_keys = &.{
                references("target_ref", "session", session_reference),
                references("frame_content_id", "content", content_reference),
            },
        },
        .{
            .name = "model_call",
            .columns = &.{
                .{ .name = "operation_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "turn_id", .type = .int },
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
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
                .{ .name = "last_failure_code", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 96 } }, .nullable = true },
                .{ .name = "resolution_code", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 96 } }, .nullable = true },
                .{ .name = "resolution_content_id", .type = .int, .nullable = true },
                .{ .name = "response_id", .text_role = .exact, .type = .{ .text = .{ .max = 256 } }, .nullable = true },
                .{ .name = "model_evidence", .type = .{ .bytes = .{ .min = 7, .max = 775 } }, .nullable = true },
                .{ .name = "request_id", .text_role = .exact, .type = .{ .text = .{ .max = 256 } }, .nullable = true },
                .{ .name = "usage_uncached_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "usage_cache_read_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "usage_cache_write_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "usage_output_tokens", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "interrupted_by_command_key", .text_role = .exact, .type = .{ .text = null }, .nullable = true },
                .{ .name = "attempt_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "retry_scheduled_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "resolved_at", .type = .int, .default = "0", .range = .{ .min = 0 } },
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
                .{ .name = "refusal_report_code", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_part_bytes } }, .nullable = true },
                .{ .name = "refusal_report_message", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = @import("../outcome_code.zig").max_report_bytes } }, .nullable = true },
                .{ .name = "refusal_report_code_cut", .type = .flag, .default = "0" },
                .{ .name = "refusal_report_message_cut", .type = .flag, .default = "0" },
                .{ .name = "import_ordinal", .type = .int, .nullable = true, .after_stamps = true },
                .{ .name = "starting_effort", .type = reasoning_effort_column.type, .nullable = true, .after_stamps = true },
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
                r.of("(resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_at IS NOT NULL AND retry_scheduled_at IS NULL AND resolved_at=0) OR (resolution_code IS NULL AND retry_due_at_ms>0 AND attempt_at IS NULL AND retry_scheduled_at IS NOT NULL AND resolved_at=0) OR (resolution_code IS NOT NULL AND attempt_at IS NULL AND retry_scheduled_at IS NULL AND resolved_at<>0)", .{}),
                r.of("(@same(resolution_code,'interrupted') AND interrupted_by_command_key IS NOT NULL) OR (coalesce(resolution_code,'')!='interrupted' AND interrupted_by_command_key IS NULL)", .{}),
                r.of("(history_floor IS NULL AND history_level IS NULL AND history_dropped IS NULL) OR (history_floor IS NOT NULL AND purpose=1 AND ((history_level IS NULL AND history_dropped IS NULL) OR (history_level IS NOT NULL AND history_dropped IS NOT NULL)))", .{}),
            },
        },
        .{
            .name = "context_capture",
            .columns = &.{
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "sequence", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "kind", .type = .{ .tag = &.{ "skill", "agents_md" } } },
                .{ .name = "admission_id", .type = .int, .nullable = true },
                .{ .name = "position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "name", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 64 } }, .nullable = true, .charset = "a-z0-9-" },
                .{ .name = "directory", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = 4096 } }, .nullable = true },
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
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "entry_ordinal", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "session_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "entry_kind", .type = .int, .range = .{ .min = 1, .max = 7 } },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "source_admission_id", .type = .int, .nullable = true },
                .{ .name = "source_kind", .type = .int, .nullable = true },
                .{ .name = "source_revision", .type = .int, .nullable = true },
                .{ .name = "catalog_content_id", .type = .int, .nullable = true },
                .{ .name = "source_skill_admission_id", .type = .int, .nullable = true },
                .{ .name = "source_skill_position", .type = .int, .nullable = true },
                .{ .name = "source_operation_id", .type = .int, .nullable = true },
                .{ .name = "source_item_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "content_id", .type = .int, .nullable = true, .holds = .value },
                .{ .name = "recorded_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "source_capture_sequence", .type = .int, .nullable = true },
                .{ .name = "item_kind", .type = .int, .nullable = true, .range = .{ .min = 1, .max = 9 } },
                .{ .name = "item_phase", .type = .int, .nullable = true, .check = r.of("item_phase IN (0,1,2) AND (item_phase=0 OR item_kind=2)", .{}) },
                .{ .name = "item_omits_reasoning_text", .type = .flag, .nullable = true, .check = r.of("(item_omits_reasoning_text=0 OR item_kind=1)", .{}) },
                .{ .name = "item_attempt_ordinal", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "item_extras_content_id", .type = .int, .nullable = true },
                .{ .name = "item_part_count", .type = .int, .nullable = true, .check = r.of("item_part_count>=0 AND (item_part_count=0 OR item_kind IN (1,2))", .{}) },
                .{ .name = "call_name_content_id", .type = .int, .nullable = true },
                .{ .name = "call_id_content_id", .type = .int, .nullable = true },
                .{ .name = "call_arguments_content_id", .type = .int, .nullable = true },
                .{ .name = "item_parts", .text_role = .content, .type = .{ .text = .{ .min = 2, .max = 4096 } }, .nullable = true, .after_stamps = true },
                .{ .name = "item_part_bytes", .type = .int, .nullable = true, .range = .{ .min = 0 }, .after_stamps = true },
            },
            .primary_key = &.{ "session_ref", "session_position" },
            .uniques = &.{ &.{"source_admission_id"}, &.{ "session_ref", "source_revision" }, &.{ "source_skill_admission_id", "source_skill_position" }, &.{ "session_ref", "source_capture_sequence" } },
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
                references("item_extras_content_id", "content", content_reference),
                references("call_name_content_id", "content", content_reference),
                references("call_id_content_id", "content", content_reference),
                references("call_arguments_content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(entry_kind=1)=(source_kind IS NOT NULL)", .{}),
                r.of("(entry_kind IN (3,6))=(source_item_ordinal IS NOT NULL)", .{}),
                r.of("(entry_ordinal IS NULL)=(entry_kind IN (6,7))", .{}),
                r.of("(content_id IS NULL)=((entry_kind=6 AND item_kind<>2) OR entry_kind=7)", .{}),
                r.of("(entry_kind IN (3,6))=(item_kind IS NOT NULL) AND (item_kind IS NULL)=(item_phase IS NULL) AND (item_kind IS NULL)=(item_omits_reasoning_text IS NULL)", .{}),
                r.of("(item_kind IS NULL)=(item_attempt_ordinal IS NULL) AND (item_kind IS NULL)=(item_extras_content_id IS NULL) AND (item_kind IS NULL)=(item_part_count IS NULL)", .{}),
                r.of("(call_name_content_id IS NULL OR item_kind=3) AND (call_name_content_id IS NULL)=(call_id_content_id IS NULL) AND (call_name_content_id IS NULL)=(call_arguments_content_id IS NULL)", .{}),
                r.of("(turn_id IS NULL)=(catalog_content_id IS NOT NULL)", .{}),
                r.of("(source_skill_admission_id IS NULL)=(source_skill_position IS NULL)", .{}),
                r.of("(entry_kind=4)=(source_skill_position IS NOT NULL)", .{}),
                r.of("(entry_kind=5)=(source_capture_sequence IS NOT NULL)", .{}),
                r.of("(entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND catalog_content_id IS NULL) OR (source_revision IS NULL AND catalog_content_id IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind IN (3,6) AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NOT NULL) OR (entry_kind=4 AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NULL) OR (entry_kind=5 AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NULL) OR (entry_kind=7 AND source_admission_id IS NULL AND source_revision IS NULL AND catalog_content_id IS NULL AND source_operation_id IS NOT NULL)", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "model_output_item",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "item_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "session_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "item_kind", .type = .int, .range = .{ .min = 1, .max = 9 } },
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
                .{ .name = "call_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "name_content_id", .type = .int, .nullable = true },
                .{ .name = "call_id_content_id", .type = .int, .nullable = true },
                .{ .name = "arguments_content_id", .type = .int, .nullable = true },
                .{ .name = "call_label", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = 200 } }, .nullable = true },
                .{ .name = "call_subject", .text_role = .content, .type = .{ .text = .{ .min = 1, .max = 6 } }, .nullable = true },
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
                r.of("call_ordinal IS NULL OR item_kind=3", .{}),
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
                .{ .name = "part_array", .type = .int, .check = r.of("part_array IN (1,2,3)", .{}) },
                .{ .name = "part_kind", .type = .int, .check = r.of("part_kind=0 OR (part_kind IN (1,2,4) AND part_array=1) OR (part_kind=3 AND part_array=2)", .{}) },
                .{ .name = "text_length", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "text_content_id", .type = .int, .nullable = true },
                .{ .name = "extras_content_id", .type = .int },
            },
            .primary_key = &.{ "operation_id", "item_ordinal", "part_ordinal" },
            .owned_through = &.{references("operation_id", "model_call", &.{"operation_id"})},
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
            .name = "model_output_page",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "item_ordinal", .type = .int },
                .{ .name = "first_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "item_parts", .text_role = .content, .type = .{ .text = .{ .min = 2, .max = 4096 } } },
            },
            .primary_key = &.{ "operation_id", "item_ordinal", "first_ordinal" },
            .owned_through = &.{references("operation_id", "model_call", &.{"operation_id"})},
            .without_rowid = true,
        },
        .{
            .name = "action_operation",
            .columns = &.{
                .{ .name = "action_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "parent_operation_id", .type = .int },
                .{ .name = "call_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "session_ref", .text_role = .exact, .type = .{ .text = null } },
                .{ .name = "tool_kind", .type = .int, .range = .{ .min = 1, .max = 1 } },
                .{ .name = "permission_revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "authorized", .type = .flag },
                .{ .name = "attempt_ordinal", .type = .int, .default = "0", .check = r.of("attempt_ordinal IN (0,1)", .{}) },
                .{ .name = "bash_timeout_override_ms", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "attempt_timeout_ms", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "sender_handle", .text_role = .exact, .type = .{ .text = .{ .min = 32, .max = 32 } }, .nullable = true, .charset = "0-9a-f" },
                .{
                    .name = "resolution_code",
                    .type = .{ .tag = &.{ "denied", "cancelled", "succeeded", "failed", "timed_out", "indeterminate", "storage_failed", "spawn_failed", "infrastructure_shutdown" } },
                    .nullable = true,
                },
                .{ .name = "resolution_content_id", .type = .int, .nullable = true, .holds = .value },
                .{ .name = "acceptance_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "attempt_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "decided_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "resolved_at", .type = .int, .default = "0", .range = .{ .min = 0 } },
                .{ .name = "approval_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "background_content_id", .type = .int, .nullable = true, .sqlite_added = true, .holds = .value },
                .{ .name = "background_position", .type = .int, .nullable = true, .check = r.of("(background_content_id IS NULL AND background_position IS NULL) OR (background_content_id IS NOT NULL AND background_position IS NOT NULL AND background_position>0 AND (acceptance_position IS NULL OR background_position<acceptance_position))", .{}), .sqlite_added = true },
                .{ .name = "background_at", .type = .int, .nullable = true, .check = r.of("(background_position IS NULL AND background_at IS NULL) OR (background_position IS NOT NULL AND background_at IS NOT NULL AND background_at>0)", .{}), .sqlite_added = true },
                .{ .name = "outcome_text", .text_role = .content, .type = .{ .text = .{ .min = 0, .max = 200 } }, .nullable = true, .sqlite_added = true },
                .{ .name = "outcome_link_at", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "outcome_link_session", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = 128 } }, .nullable = true, .sqlite_added = true },
                .{
                    .name = "outcome_completion",
                    .type = .int,
                    .nullable = true,
                    .sqlite_added = true,
                    .check = r.of("(outcome_text IS NULL AND outcome_link_at IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL) OR (resolution_code IS NOT NULL AND outcome_text IS NOT NULL AND outcome_completion IS NOT NULL AND outcome_completion IN (0,1) AND (outcome_link_at IS NULL)=(outcome_link_session IS NULL))", .{}),
                },
                .{ .name = "app_wait_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = tool_defs.min_app_wait_ms, .max = tool_defs.max_app_wait_ms } },
                .{ .name = "app_wait_until", .type = .int, .nullable = true, .sqlite_added = true, .check = r.of("app_wait_until IS NULL OR (app_wait_ms IS NOT NULL AND app_wait_until>=0)", .{}) },
                .{ .name = "app_restarts_left", .type = .int, .nullable = true, .sqlite_added = true, .check = r.of("app_restarts_left IS NULL OR (app_wait_ms IS NOT NULL AND app_restarts_left BETWEEN 0 AND " ++ std.fmt.comptimePrint("{d}", .{tool_defs.max_app_restart_limit}) ++ ")", .{}) },
                .{ .name = "task_server", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = tool_defs.max_server_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "task_id", .text_role = .exact, .type = .{ .text = .{ .min = 1, .max = @import("../mcp_task_limits.zig").max_task_id_bytes } }, .nullable = true, .sqlite_added = true },
                .{ .name = "task_ttl_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "task_poll_interval_ms", .type = .int, .nullable = true, .sqlite_added = true, .range = .{ .min = 0 } },
                .{ .name = "task_handed_at", .type = .int, .nullable = true, .sqlite_added = true, .check = r.of("(task_handed_at IS NULL AND task_server IS NULL AND task_id IS NULL AND task_ttl_ms IS NULL AND task_poll_interval_ms IS NULL) OR (task_handed_at IS NOT NULL AND task_handed_at>0 AND task_server IS NOT NULL AND task_id IS NOT NULL)", .{}) },
                .{ .name = "peer_outbox_id", .type = .int, .nullable = true, .range = .{ .min = 1 }, .after_stamps = true },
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
                r.of("attempt_ordinal=1 OR attempt_timeout_ms IS NULL", .{}),
                r.of("(resolution_code IS NULL AND resolution_content_id IS NULL AND acceptance_position IS NULL) OR (resolution_code IS NOT NULL AND resolution_content_id IS NOT NULL AND acceptance_position IS NOT NULL)", .{}),
                r.of("(attempt_ordinal=1)=(attempt_at IS NOT NULL)", .{}),
                r.of("(authorized=1)=(decided_at IS NOT NULL)", .{}),
                r.of("(resolution_code IS NULL)=(resolved_at=0)", .{}),
            },
        },
        .{
            .name = "action_stop",
            .columns = &.{
                .{ .name = "stop_key", .text_role = .exact, .type = .{ .text = .{ .max = 130 } } },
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
    .{ .name = "conversation_entry_ordinal", .table = "conversation_entry", .columns = &.{ "session_ref", "entry_ordinal" }, .unique = true },
    .{ .name = "conversation_entry_item", .table = "conversation_entry", .columns = &.{ "source_operation_id", "source_item_ordinal" }, .unique = true },
    .{ .name = "action_stop_target", .table = "action_stop", .columns = &.{"target_action_id"} },
    .{ .name = "action_operation_app_due", .table = "action_operation", .columns = &.{ "app_wait_until", "action_id" } },
    .{ .name = "content_part_by_part", .table = "content_part", .columns = &.{"part_content_id"} },
    .{ .name = "session_obligation_parent", .table = "session", .columns = &.{ "parent_ref", "obligation_since", "session_ref" } },
    .{ .name = "session_workspace_list", .table = "session", .columns = &.{ "workspace_digest", "created_seq" } },
    .{ .name = "session_creator", .table = "session", .columns = &.{ "creator_ref", "session_ref" } },
    .{ .name = "session_tab", .table = "session", .columns = &.{ "archive_seq", "created_seq" } },
    .{ .name = "turn_open", .table = "turn", .columns = &.{ "outcome_at", "session_ref", "turn_id" } },
    .{ .name = "turn_open_operation", .table = "turn", .columns = &.{ "outcome_at", "operation_id" } },
    .{ .name = "turn_outcome_unpositioned", .table = "turn", .columns = &.{ "outcome_position", "session_ref" } },
    .{ .name = "admission_activity", .table = "admission", .columns = &.{ "session_ref", "source_kind", "admission_position" } },
    .{ .name = "admission_session_order", .table = "admission", .columns = &.{ "session_ref", "turn_id", "admission_id" } },
    .{ .name = "admission_pending", .table = "admission", .columns = &.{ "turn_id", "admission_id" } },
    .{ .name = "admission_session_id", .table = "admission", .columns = &.{ "session_ref", "admission_id", "source_kind" } },
    .{ .name = "admission_position", .table = "admission", .columns = &.{ "session_ref", "admission_position" } },
    .{ .name = "context_capture_directory", .table = "context_capture", .columns = &.{ "session_ref", "directory_digest" } },
    .{ .name = "command_target_order", .table = "command", .columns = &.{ "target", "kind", "command_seq" } },
    .{ .name = "command_action", .table = "command", .columns = &.{"action_id"} },
    .{ .name = "session_revision_instructions", .table = "session_revision", .columns = &.{ "session_ref", "instructions_content_id" } },
    .{ .name = "session_revision_output_schema", .table = "session_revision", .columns = &.{ "session_ref", "output_schema_content_id" } },
    .{ .name = "command_stop_exclusion", .table = "command", .columns = &.{ "session_ref", "admission_cutoff", "stop_position" } },
    .{ .name = "command_stop_position", .table = "command", .columns = &.{ "session_ref", "stop_position" } },
    .{ .name = "command_stop_turn", .table = "command", .columns = &.{"selected_turn_id"} },
    .{ .name = "session_child_since", .table = "session_child", .columns = &.{ "sender_ref", "sender_seq", "retired", "since" } },
    .{ .name = "session_create_command", .table = "session_create", .columns = &.{ "command_key", "target_seq" } },
    .{ .name = "pending_child_result_order", .table = "pending_child_result", .columns = &.{ "delivered", "target_ref", "target_birth", "order_id" } },
    .{ .name = "session_mail_target", .table = "session_mail", .columns = &.{ "delivered", "target_ref", "sender_ref", "outbox_id" } },
    .{ .name = "session_outbox_pending", .table = "session_outbox", .columns = &.{ "answer", "outbox_id", "sender_ref", "sender_seq", "target_ref", "target_seq" } },
    .{ .name = "session_outbox_target", .table = "session_outbox", .columns = &.{ "answer", "target_ref", "sender_ref", "outbox_id" } },
    .{ .name = "session_inbox_open", .table = "session_inbox", .columns = &.{ "applied_at", "kind", "target_ref", "inbox_id" } },
    .{ .name = "session_inbox_source", .table = "session_inbox", .columns = &.{ "target_ref", "kind", "source_id" }, .unique = true },
    .{ .name = "session_inbox_feed", .table = "session_inbox", .columns = &.{ "target_ref", "position" } },
    .{ .name = "action_operation_session_order", .table = "action_operation", .columns = &.{ "session_ref", "action_id" } },
    .{ .name = "action_operation_sender_handle", .table = "action_operation", .columns = &.{"sender_handle"}, .unique = true, .where = "sender_handle IS NOT NULL" },
    .{ .name = "action_operation_acceptance", .table = "action_operation", .columns = &.{ "session_ref", "acceptance_position" } },
    .{ .name = "action_operation_session_results", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "acceptance_position" } },
    .{ .name = "action_operation_approval", .table = "action_operation", .columns = &.{ "session_ref", "approval_position" } },
    .{ .name = "action_operation_open", .table = "action_operation", .columns = &.{ "resolved_at", "session_ref", "authorized", "action_id" } },
    .{ .name = "action_operation_ready", .table = "action_operation", .columns = &.{ "resolved_at", "attempt_ordinal", "authorized", "action_id" } },
    .{ .name = "action_operation_indeterminate", .table = "action_operation", .columns = &.{ "session_ref", "resolution_code", "parent_operation_id", "call_ordinal" } },
    .{ .name = "model_output_call_order", .mysql_fixed = &.{.{ .column = "item_kind", .value = 3 }}, .table = "model_output_item", .columns = &.{ "session_ref", "operation_id", "call_ordinal" }, .where = "call_ordinal IS NOT NULL" },
    .{ .name = "model_output_call_results", .mysql_fixed = &.{ .{ .column = "item_kind", .value = 3 }, .{ .column = "action_kind", .value = null } }, .table = "model_output_item", .columns = &.{ "session_ref", "operation_id", "acceptance_position" }, .where = "acceptance_position IS NOT NULL" },
    .{ .name = "model_output_call_acceptance", .table = "model_output_item", .columns = &.{ "session_ref", "acceptance_position" }, .where = "acceptance_position IS NOT NULL" },
    .{ .name = "model_call_open", .table = "model_call", .columns = &.{ "resolved_at", "session_ref", "operation_id" } },
    .{ .name = "model_call_retry", .table = "model_call", .columns = &.{ "resolved_at", "retry_due_at_ms", "operation_id" } },
    .{ .name = "model_call_session_history", .table = "model_call", .columns = &.{ "session_ref", "operation_id" } },
    .{ .name = "action_operation_background", .table = "action_operation", .columns = &.{ "session_ref", "background_position" } },
    .{ .name = "action_operation_background_results", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "background_position" } },
    .{ .name = "model_call_turn_history", .table = "model_call", .columns = &.{ "turn_id", "operation_id" } },
    .{ .name = "session_revision_refused_operation", .table = "session_revision", .columns = &.{ "refused_operation_id", "session_ref", "revision" } },
    .{ .name = "session_revision_change", .table = "session_revision", .columns = &.{ "session_ref", "change_position" } },
    .{ .name = "session_revision_refusal", .table = "session_revision", .columns = &.{ "session_ref", "refused_position" } },
    .{ .name = "model_call_effort_source", .table = "model_call", .columns = &.{ "operation_id", "session_ref", "effort_source_revision" }, .unique = true },
    .{ .name = "model_call_admission", .table = "model_call", .columns = &.{ "session_ref", "admission_position" } },
    .{ .name = "model_call_context_history", .table = "model_call", .columns = &.{ "session_ref", "admission_position" }, .where = oneOf("resolution_code", &accepted_resolutions) },
    .{ .name = "model_call_compaction_bases", .table = "model_call", .columns = &.{ "session_ref", "admission_position" }, .where = "purpose=1 AND " ++ resolutionIs("resolution_code", .compacted) },
    .{ .name = "model_call_import_ordinal", .table = "model_call", .columns = &.{ "session_ref", "import_ordinal" } },
    .{ .name = "model_output_history", .table = "model_output_item", .columns = &.{ "session_ref", "session_position" } },
    .{ .name = "model_output_kind_history", .table = "model_output_item", .columns = &.{ "session_ref", "item_kind", "session_position" } },
    .{ .name = "model_output_compaction_anchor", .table = "model_output_item", .columns = &.{ "operation_id", "item_kind", "item_ordinal" } },
    .{ .name = "turn_session_latest", .table = "turn", .columns = &.{ "session_ref", "turn_id DESC" } },
    .{ .name = "turn_outcome_position", .table = "turn", .columns = &.{ "session_ref", "outcome_position" } },
};

test "catalog text keys use exact comparison" {
    for (tables) |table| {
        try expectExactKey(table, table.primary_key);
        for (table.uniques) |key| try expectExactKey(table, key);
        for (table.foreign_keys) |key| try expectExactKey(table, key.columns);
        for (indexes) |index| {
            if (std.mem.eql(u8, index.table, table.name)) try expectExactKey(table, index.columns);
        }
    }
}

fn expectExactKey(table: Table, key: []const []const u8) !void {
    for (key) |part| {
        const name = part[0 .. std.mem.indexOfScalar(u8, part, ' ') orelse part.len];
        for (table.columns) |column| {
            if (!std.mem.eql(u8, column.name, name)) continue;
            try std.testing.expectEqual(column.type == .text or column.type == .tag, exactText(table, column));
            break;
        } else return error.UnknownKeyColumn;
    }
}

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
        std.fmt.comptimePrint("resolved_at=0 AND retry_due_at_ms=0 AND attempt_ordinal={d}", .{max}),
        comptime r.render(retryExhausted("")),
    );
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("o.resolved_at=0 AND o.retry_due_at_ms=0 AND o.attempt_ordinal={d}", .{max}),
        comptime r.render(retryExhausted("o")),
    );
}
