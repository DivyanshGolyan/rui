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

pub const MetaKey = enum { store_selector, format, store_id };
const meta_keys = blk: {
    var names: [1 + std.enums.values(MetaKey).len][]const u8 = undefined;
    names[0] = "wire_version";
    for (std.enums.values(MetaKey), 1..) |key, index| names[index] = @tagName(key);
    break :blk names;
};
pub const content_chunk_bytes = 128 * 1024;

/// Each identity the Host issues, with the table whose key it is. identity_mark holds, under the same column name, the
/// highest one ever issued, so a row a database team deleted never lends its identity to a new row (#2371).
pub const IssuedIdentity = struct { column: []const u8, table: []const u8 };
pub const issued_identities = [_]IssuedIdentity{
    .{ .column = "turn_id", .table = "turn" },
    .{ .column = "operation_id", .table = "model_operation" },
    .{ .column = "action_id", .table = "action_operation" },
    .{ .column = "content_id", .table = "content" },
    .{ .column = "created_seq", .table = "session" },
    .{ .column = "command_seq", .table = "core_command" },
    .{ .column = "admission_id", .table = "session_admission" },
    .{ .column = "tool_record_id", .table = "tool_record" },
    .{ .column = "tool_set_id", .table = "tool_set" },
    .{ .column = "forward_id", .table = "session_forward" },
};
const identity_mark_columns = blk: {
    var columns: []const Column = &.{.{ .name = "slot", .type = .int, .range = .{ .min = 1, .max = 1 } }};
    for (issued_identities) |issued| columns = columns ++ .{Column{ .name = issued.column, .type = .int, .range = .{ .min = 0 } }};
    break :blk columns;
};

pub const tables = blk: {
    @setEvalBranchQuota(200_000);
    break :blk [_]Table{
        .{
            .name = "store_meta",
            .columns = &.{
                .{ .name = "meta_key", .type = .{ .tag = &meta_keys } },
                .{ .name = "meta_value", .type = .{ .text = null } },
            },
            .primary_key = &.{"meta_key"},
        },
        .{
            .name = "store_owner",
            .columns = &.{
                .{ .name = "owner_key", .type = .int, .range = .{ .min = 1, .max = 1 } },
                .{ .name = "epoch", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "commit_seq", .type = .int, .range = .{ .min = 0 } },
            },
            .primary_key = &.{"owner_key"},
            .engines = .mysql,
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
            .name = "host_tool_set",
            .columns = &.{
                .{ .name = "slot", .type = .int, .range = .{ .min = 1, .max = 1 } },
                .{ .name = "tool_set_id", .type = .int },
            },
            .primary_key = &.{"slot"},
            .foreign_keys = &.{
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
            },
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
            .name = "identity_mark",
            .columns = identity_mark_columns,
            .primary_key = &.{"slot"},
        },
        .{
            .name = "model_catalog_source",
            .columns = &.{
                .{ .name = "slot", .type = .int, .range = .{ .min = 1, .max = 1 } },
                .{ .name = "etag", .type = .{ .text = .{ .min = 0, .max = 512 } }, .nullable = true },
                .{ .name = "generation", .type = .int },
                .{ .name = "fetched_at", .type = .int },
            },
            .primary_key = &.{"slot"},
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
            },
            .primary_key = &.{"session_ref"},
            .uniques = &.{&.{"created_seq"}},
            .checks = &.{
                r.of("workspace_key>0 AND workspace_key<=created_seq", .{}),
                r.of("parent_ref IS NULL OR parent_ref<>session_ref", .{}),
            },
            .foreign_keys = &.{
                references("instructions_content_id", "content", content_reference),
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("loaded_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("output_schema_content_id", "content", content_reference),
                references("parent_ref", "session", session_reference),
                references("creator_ref", "session", session_reference),
                references("archive_seq", "core_command", &.{"command_seq"}),
                references("app_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("app_lane", "session", session_reference),
            },
        },
        .{
            .name = "core_command",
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
            },
            .primary_key = &.{"command_seq"},
            .uniques = &.{&.{"command_key"}},
            .foreign_keys = &.{
                references("primary_content_id", "content", content_reference),
                references("secondary_content_id", "content", content_reference),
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
            },
            .primary_key = &.{ "session_ref", "revision" },
            .uniques = &.{&.{"command_key"}},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("command_key", "core_command", command_reference),
                references("instructions_content_id", "content", content_reference),
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("loaded_tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("app_tool_set_id", "tool_set", &.{"tool_set_id"}),
                .{ .columns = &.{ "session_ref", "effort_source_revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
                references("output_schema_content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_change",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "revision", .type = .int, .check = r.of("revision>1", .{}) },
                .{ .name = "field", .type = .{ .tag = session_settings.revision_fields } },
                .{ .name = "changed_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "provider_text", .type = .{ .text = .{ .min = 0, .max = @import("../outcome_code.zig").max_report_bytes } }, .nullable = true },
                .{ .name = "refused_operation_id", .type = .int, .nullable = true },
            },
            .primary_key = &.{ "session_ref", "position", "ordinal" },
            .uniques = &.{&.{ "session_ref", "revision", "field" }},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                .{ .columns = &.{ "session_ref", "revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
                .{ .columns = &.{ "refused_operation_id", "session_ref", "revision" }, .references = "model_operation", .referenced = &.{ "operation_id", "session_ref", "effort_source_revision" } },
            },
            .checks = &.{
                r.of("(field='reasoning_effort_refused')=(provider_text IS NOT NULL)", .{}),
                r.of("(field='reasoning_effort_refused')=(refused_operation_id IS NOT NULL)", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_change_report",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "position", .type = .int },
                .{ .name = "ordinal", .type = .int },
                .{ .name = "report_code", .type = .{ .text = null }, .nullable = true },
                .{ .name = "report_message", .type = .{ .text = null }, .nullable = true },
                .{ .name = "report_code_cut", .type = .int, .default = "0" },
                .{ .name = "report_message_cut", .type = .int, .default = "0" },
            },
            .primary_key = &.{ "session_ref", "position", "ordinal" },
            .without_rowid = true,
        },
        .{
            .name = "session_admission",
            .columns = &.{
                .{ .name = "admission_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "admitted_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "retry_turn_id", .type = .int, .nullable = true },
            },
            .primary_key = &.{"admission_id"},
            .uniques = &.{ &.{"command_key"}, &.{"retry_turn_id"}, &.{ "session_ref", "admission_id" } },
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("command_key", "core_command", command_reference),
                references("turn_id", "turn", &.{"turn_id"}),
                references("retry_turn_id", "turn", &.{"turn_id"}),
            },
            .relation_checks = &.{
                .{ .name = "cause", .rule = r.of("(retry_turn_id IS NULL)=EXISTS(SELECT 1 FROM message_admission m WHERE m.admission_id=session_admission.admission_id)", .{}) },
                .{ .name = "failed_turn", .rule = r.of("retry_turn_id IS NULL OR EXISTS(SELECT 1 FROM turn t WHERE t.turn_id=session_admission.retry_turn_id AND t.session_ref=session_admission.session_ref AND t.outcome_code IS NOT NULL AND t.outcome_code<>'completed' AND t.outcome_code<>'cancelled')", .{}) },
            },
        },
        .{
            .name = "message_admission",
            .columns = &.{
                .{ .name = "admission_id", .type = .int, .range = .{ .min = 1 }, .read_by = .both },
                .{ .name = "session_ref", .type = .{ .text = null }, .read_by = .both },
                .{ .name = "command_key", .type = .{ .text = null }, .read_by = .both },
                .{ .name = "content_id", .type = .int, .read_by = .both, .holds = .value },
                .{ .name = "admission_position", .type = .int, .nullable = true, .check = r.of("admission_position>0", .{}) },
                .{ .name = "turn_id", .type = .int, .nullable = true },
                .{ .name = "admitted_at", .type = .int, .range = .{ .min = 1 }, .read_by = .both },
                .{ .name = "sender_session_ref", .type = .{ .text = null }, .nullable = true, .read_by = .both },
                .{ .name = "source_action_id", .type = .int, .nullable = true },
                .{ .name = "source_kind", .type = .int, .range = .{ .min = 1, .max = 5 } },
            },
            .primary_key = &.{"admission_id"},
            .uniques = &.{ &.{"command_key"}, &.{"source_action_id"}, &.{ "admission_id", "source_kind" } },
            .foreign_keys = &.{
                .{ .columns = &.{ "session_ref", "admission_id" }, .references = "session_admission", .referenced = &.{ "session_ref", "admission_id" } },
                references("session_ref", "session", session_reference),
                references("command_key", "core_command", command_reference),
                references("content_id", "content", content_reference),
                references("turn_id", "turn", &.{"turn_id"}),
                references("sender_session_ref", "session", session_reference),
                references("source_action_id", "action_operation", &.{"action_id"}),
            },
            .checks = &.{
                r.of("source_action_id IS NULL OR sender_session_ref IS NULL", .{}),
                r.of("(source_kind=1 AND sender_session_ref IS NULL AND source_action_id IS NULL) OR (source_kind=2 AND sender_session_ref IS NOT NULL) OR (source_kind=3 AND source_action_id IS NOT NULL) OR (source_kind IN (4,5) AND sender_session_ref IS NULL)", .{}),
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
            .foreign_keys = &.{ references("action_id", "action_operation", &.{"action_id"}), references("content_id", "content", content_reference), references("admission_id", "message_admission", &.{"admission_id"}) },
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
            },
            .primary_key = &.{"turn_id"},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("first_admission_id", "session_admission", &.{"admission_id"}),
                references("outcome_content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(outcome_code IS NULL)=(outcome_at IS NULL)", .{}),
            },
        },
        .{
            .name = "session_stop",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "selected_turn_id", .type = .int, .nullable = true },
                .{ .name = "position", .type = .int, .nullable = true, .check = r.of("position>0", .{}) },
                .{ .name = "admission_cutoff", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "stopped_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "parent_caused", .type = .flag, .default = "0" },
                .{ .name = "action_cutoff", .type = .int, .default = "0", .range = .{ .min = 0 }, .sqlite_added = true },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{
                references("command_key", "core_command", command_reference),
                references("session_ref", "session", session_reference),
                references("selected_turn_id", "turn", &.{"turn_id"}),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_archive_command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "archived", .type = .flag },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{references("command_key", "core_command", command_reference)},
            .without_rowid = true,
        },
        .{
            .name = "action_task",
            .columns = &.{
                .{ .name = "action_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "server", .type = .{ .text = .{ .min = 1, .max = tool_defs.max_server_bytes } } },
                .{ .name = "task_id", .type = .{ .text = .{ .min = 1, .max = @import("../mcp_task_limits.zig").max_task_id_bytes } } },
                .{ .name = "ttl_ms", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "poll_interval_ms", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "handed_at", .type = .int, .range = .{ .min = 1 } },
            },
            .primary_key = &.{"action_id"},
            .foreign_keys = &.{references("action_id", "action_operation", &.{"action_id"})},
            .without_rowid = true,
        },
        .{
            .name = "history_import",
            .columns = &.{
                .{ .name = "import_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "source_system", .type = .{ .text = .{ .min = 1, .max = history_import.max_system_bytes } } },
                .{ .name = "source_version", .type = .{ .text = .{ .min = 1, .max = history_import.max_version_bytes } } },
                .{ .name = "source_id", .type = .{ .text = .{ .min = 1, .max = history_import.max_source_id_bytes } } },
                .{ .name = "transcript_version", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "next_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "lost_calls", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "dropped_reasoning", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "begun_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "sealed_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
            },
            .primary_key = &.{"import_id"},
            .uniques = &.{ &.{"session_ref"}, &.{ "source_system", "source_id" } },
            .foreign_keys = &.{references("session_ref", "session", session_reference)},
        },
        // Each Turn an import wrote names its import; every other Turn has no row.
        .{
            .name = "history_import_turn",
            .columns = &.{
                .{ .name = "turn_id", .type = .int },
                .{ .name = "import_id", .type = .int },
            },
            .primary_key = &.{"turn_id"},
            .foreign_keys = &.{
                references("turn_id", "turn", &.{"turn_id"}),
                references("import_id", "history_import", &.{"import_id"}),
            },
            .without_rowid = true,
        },
        .{
            // Host-written compaction instructions (#1650): one row per revision that set or cleared them (NULL).
            .name = "session_compaction_instructions",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "content_id", .type = .int, .nullable = true },
            },
            .primary_key = &.{ "session_ref", "revision" },
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "app_call",
            .columns = &.{
                .{ .name = "action_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "wait_ms", .type = .int, .range = .{ .min = tool_defs.min_app_wait_ms, .max = tool_defs.max_app_wait_ms } },
                .{ .name = "wait_until", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "restarts_left", .type = .int, .nullable = true, .range = .{ .min = 0, .max = tool_defs.max_app_restart_limit } },
            },
            .primary_key = &.{"action_id"},
            .foreign_keys = &.{references("action_id", "action_operation", &.{"action_id"})},
            .without_rowid = true,
        },
        .{
            // The app's Session metadata (#1654): one row per revision that set or cleared it (NULL).
            .name = "session_metadata",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "revision", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "content_id", .type = .int, .nullable = true },
            },
            .primary_key = &.{ "session_ref", "revision" },
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_compaction_choice",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "default_derived", .type = .flag },
            },
            .primary_key = &.{"session_ref"},
            .foreign_keys = &.{references("session_ref", "session", session_reference)},
            .without_rowid = true,
        },
        .{
            .name = "session_pin",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "command_key", .type = .{ .text = null }, .nullable = true },
            },
            .primary_key = &.{"session_ref"},
            .uniques = &.{&.{"command_key"}},
            .foreign_keys = &.{
                references("session_ref", "session", session_reference),
                references("command_key", "core_command", command_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_pin_command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "pinned", .type = .flag },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{references("command_key", "core_command", command_reference)},
            .without_rowid = true,
        },
        .{
            .name = "session_stop_owed",
            .columns = &.{
                .{ .name = "child_ref", .type = .{ .text = null } },
                .{ .name = "cause_ref", .type = .{ .text = null } },
                .{ .name = "cause_position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "settled", .type = .int, .range = .{ .min = 0, .max = 1 } },
            },
            .primary_key = &.{ "child_ref", "cause_ref", "cause_position" },
            .foreign_keys = &.{
                references("child_ref", "session", session_reference),
                references("cause_ref", "session", session_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_forward",
            .columns = &.{
                .{ .name = "forward_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "target_ref", .type = .{ .text = null } },
                .{ .name = "child_ref", .type = .{ .text = null } },
                .{ .name = "kind", .type = .int, .range = .{ .min = 1, .max = 2 } },
                .{ .name = "source_id", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "ordinal", .type = .int, .range = .{ .min = 0, .max = 0 } },
                .{ .name = "delivered_at", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "message_delivered", .type = .flag, .nullable = true },
                .{ .name = "suppress_message", .type = .flag, .default = "0" },
            },
            .primary_key = &.{"forward_id"},
            .uniques = &.{&.{ "target_ref", "kind", "source_id" }},
            .checks = &.{
                r.of("(position IS NULL)=(delivered_at IS NULL)", .{}),
                r.of("target_ref<>child_ref", .{}),
            },
            .foreign_keys = &.{
                references("target_ref", "session", session_reference),
                references("child_ref", "session", session_reference),
            },
        },
        .{
            .name = "model_interruption_command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "session_ref", .type = .{ .text = .{ .max = 128 } } },
                .{ .name = "turn_id", .type = .{ .text = .{ .min = 1, .max = 20 } }, .charset = "0-9" },
                .{ .name = "operation_id", .type = .{ .text = .{ .min = 1, .max = 20 } }, .charset = "0-9" },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{references("command_key", "core_command", command_reference)},
            .without_rowid = true,
        },
        .{
            .name = "model_operation",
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
            },
            .primary_key = &.{"operation_id"},
            .uniques = &.{&.{ "operation_id", "session_ref" }},
            .foreign_keys = &.{
                references("tool_set_id", "tool_set", &.{"tool_set_id"}),
                references("turn_id", "turn", &.{"turn_id"}),
                references("resolution_content_id", "content", content_reference),
                references("interrupted_by_command_key", "core_command", command_reference),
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
            .name = "message_skill",
            .columns = &.{
                .{ .name = "admission_id", .type = .int },
                .{ .name = "position", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "name", .type = .{ .text = .{ .min = 1, .max = 64 } }, .charset = "a-z0-9-" },
                .{ .name = "content_id", .type = .int },
            },
            .primary_key = &.{ "admission_id", "position" },
            .foreign_keys = &.{
                references("admission_id", "message_admission", &.{"admission_id"}),
                references("content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "agents_md_capture",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "sequence", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "directory", .type = .{ .text = .{ .min = 1, .max = 4096 } } },
                .{ .name = "directory_digest", .type = .{ .bytes = .{ .min = 32, .max = 32 } } },
                .{ .name = "content_id", .type = .int },
                .{ .name = "recorded_at", .type = .int, .range = .{ .min = 1 } },
            },
            .primary_key = &.{ "session_ref", "sequence" },
            .foreign_keys = &.{
                references("session_ref", "session", &.{"session_ref"}),
                references("content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "session_skill_catalog",
            .columns = &.{
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "position", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "catalog_content_id", .type = .int },
            },
            .primary_key = &.{ "session_ref", "position" },
            .foreign_keys = &.{
                references("session_ref", "session", &.{"session_ref"}),
                references("catalog_content_id", "content", content_reference),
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
                .{ .name = "source_catalog_position", .type = .int, .nullable = true },
                .{ .name = "source_skill_admission_id", .type = .int, .nullable = true },
                .{ .name = "source_skill_position", .type = .int, .nullable = true },
                .{ .name = "source_operation_id", .type = .int, .nullable = true },
                .{ .name = "source_item_ordinal", .type = .int, .nullable = true, .range = .{ .min = 0 } },
                .{ .name = "content_id", .type = .int, .holds = .value },
                .{ .name = "recorded_at", .type = .int, .range = .{ .min = 1 } },
                .{ .name = "source_capture_sequence", .type = .int, .nullable = true },
            },
            .primary_key = &.{ "session_ref", "entry_ordinal" },
            .uniques = &.{ &.{"source_admission_id"}, &.{ "session_ref", "session_position" }, &.{ "session_ref", "source_revision" }, &.{ "session_ref", "source_catalog_position" }, &.{ "source_skill_admission_id", "source_skill_position" }, &.{ "session_ref", "source_capture_sequence" } },
            .foreign_keys = &.{
                references("turn_id", "turn", &.{"turn_id"}),
                references("source_admission_id", "message_admission", &.{"admission_id"}),
                .{ .columns = &.{ "source_admission_id", "source_kind" }, .references = "message_admission", .referenced = &.{ "admission_id", "source_kind" } },
                references("source_operation_id", "model_operation", &.{"operation_id"}),
                references("content_id", "content", content_reference),
                .{ .columns = &.{ "session_ref", "source_revision" }, .references = "session_revision", .referenced = &.{ "session_ref", "revision" } },
                .{ .columns = &.{ "session_ref", "source_catalog_position" }, .references = "session_skill_catalog", .referenced = &.{ "session_ref", "position" } },
                .{ .columns = &.{ "source_skill_admission_id", "source_skill_position" }, .references = "message_skill", .referenced = &.{ "admission_id", "position" } },
                .{ .columns = &.{ "session_ref", "source_capture_sequence" }, .references = "agents_md_capture", .referenced = &.{ "session_ref", "sequence" } },
                .{ .columns = &.{ "source_operation_id", "source_item_ordinal" }, .references = "model_output_item", .referenced = &.{ "operation_id", "item_ordinal" } },
            },
            .checks = &.{
                r.of("(entry_kind=1)=(source_kind IS NOT NULL)", .{}),
                r.of("(entry_kind=3)=(source_item_ordinal IS NOT NULL)", .{}),
                r.of("(turn_id IS NULL)=(source_catalog_position IS NOT NULL)", .{}),
                r.of("source_catalog_position IS NULL OR source_catalog_position=session_position", .{}),
                r.of("(source_skill_admission_id IS NULL)=(source_skill_position IS NULL)", .{}),
                r.of("(entry_kind=4)=(source_skill_position IS NOT NULL)", .{}),
                r.of("(entry_kind=5)=(source_capture_sequence IS NOT NULL)", .{}),
                r.of("(entry_kind=1 AND source_admission_id IS NOT NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=2 AND source_admission_id IS NULL AND ((source_revision IS NOT NULL AND source_catalog_position IS NULL) OR (source_revision IS NULL AND source_catalog_position IS NOT NULL)) AND source_operation_id IS NULL) OR (entry_kind=3 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NOT NULL) OR (entry_kind=4 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL) OR (entry_kind=5 AND source_admission_id IS NULL AND source_revision IS NULL AND source_catalog_position IS NULL AND source_operation_id IS NULL)", .{}),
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
            },
            .primary_key = &.{ "operation_id", "item_ordinal" },
            .uniques = &.{ &.{ "session_ref", "session_position" }, &.{ "operation_id", "item_id_digest" } },
            .foreign_keys = &.{
                references("operation_id", "model_operation", &.{"operation_id"}),
                references("message_content_id", "content", content_reference),
                references("extras_content_id", "content", content_reference),
                references("hosted_pattern_content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "hosted_target",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "item_ordinal", .type = .int },
                .{ .name = "target_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "content_id", .type = .int },
            },
            .primary_key = &.{ "operation_id", "item_ordinal", "target_ordinal" },
            .foreign_keys = &.{
                .{ .columns = &.{ "operation_id", "item_ordinal" }, .references = "model_output_item", .referenced = &.{ "operation_id", "item_ordinal" } },
                references("content_id", "content", content_reference),
            },
            .without_rowid = true,
        },
        .{
            .name = "model_output_part",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "item_ordinal", .type = .int },
                .{ .name = "part_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "part_array", .type = .int, .check = r.of("part_array IN (1,2)", .{}) },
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
            .name = "model_tool_call",
            .columns = &.{
                .{ .name = "operation_id", .type = .int },
                .{ .name = "session_ref", .type = .{ .text = null } },
                .{ .name = "call_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "item_ordinal", .type = .int, .range = .{ .min = 0 } },
                .{ .name = "name_content_id", .type = .int },
                .{ .name = "call_id_content_id", .type = .int },
                .{ .name = "arguments_content_id", .type = .int },
                .{ .name = "label", .type = .{ .text = .{ .min = 1, .max = 200 } }, .nullable = true },
                .{ .name = "subject", .type = .{ .text = .{ .min = 1, .max = 6 } }, .nullable = true },
                .{ .name = "field_metadata", .type = .{ .bytes = .{ .min = 120, .max = 120 } } },
                .{ .name = "rejection_code", .type = .{ .tag = &.{ "unknown_tool", "invalid_arguments" } }, .nullable = true },
                .{ .name = "rejection_content_id", .type = .int, .nullable = true },
                .{ .name = "acceptance_position", .type = .int, .nullable = true, .range = .{ .min = 1 } },
                .{ .name = "action_kind", .type = .int, .nullable = true, .range = .{ .min = 1, .max = 1 } },
            },
            .primary_key = &.{ "operation_id", "call_ordinal" },
            .uniques = &.{ &.{ "operation_id", "item_ordinal" }, &.{ "operation_id", "call_id_content_id" }, &.{ "operation_id", "call_ordinal", "action_kind" } },
            .foreign_keys = &.{
                references("operation_id", "model_operation", &.{"operation_id"}),
                .{ .columns = &.{ "operation_id", "session_ref" }, .references = "model_operation", .referenced = &.{ "operation_id", "session_ref" } },
                references("name_content_id", "content", content_reference),
                references("call_id_content_id", "content", content_reference),
                references("arguments_content_id", "content", content_reference),
                references("rejection_content_id", "content", content_reference),
            },
            .checks = &.{
                r.of("(rejection_code IS NULL AND rejection_content_id IS NULL AND acceptance_position IS NULL AND @same(action_kind,1)) OR (rejection_code IS NOT NULL AND rejection_content_id IS NOT NULL AND acceptance_position IS NOT NULL AND action_kind IS NULL)", .{}),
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
            },
            .primary_key = &.{"action_id"},
            .uniques = &.{&.{ "parent_operation_id", "call_ordinal" }},
            .foreign_keys = &.{
                references("parent_operation_id", "model_operation", &.{"operation_id"}),
                references("session_ref", "session", session_reference),
                references("resolution_content_id", "content", content_reference),
                references("background_content_id", "content", content_reference),
                .{ .columns = &.{ "parent_operation_id", "session_ref" }, .references = "model_operation", .referenced = &.{ "operation_id", "session_ref" } },
                .{ .columns = &.{ "parent_operation_id", "call_ordinal", "tool_kind" }, .references = "model_tool_call", .referenced = &.{ "operation_id", "call_ordinal", "action_kind" } },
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
            .name = "permission_decision_command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "action_id", .type = .{ .text = .{ .min = 1, .max = 20 } }, .charset = "0-9" },
                .{ .name = "decision", .type = .{ .tag = &.{ "allow_once", "deny" } } },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{references("command_key", "core_command", command_reference)},
            .without_rowid = true,
        },
        .{
            .name = "action_stop",
            .columns = &.{
                .{ .name = "stop_key", .type = .{ .text = .{ .max = 130 } } },
                .{ .name = "source_action_id", .type = .int, .nullable = true },
                .{ .name = "source_command_key", .type = .{ .text = null }, .nullable = true },
                .{ .name = "target_action_id", .type = .int },
            },
            .primary_key = &.{"stop_key"},
            .uniques = &.{ &.{"source_action_id"}, &.{"source_command_key"} },
            .foreign_keys = &.{
                references("source_action_id", "action_operation", &.{"action_id"}),
                references("source_command_key", "core_command", command_reference),
                references("target_action_id", "action_operation", &.{"action_id"}),
            },
            .checks = &.{
                r.of("source_action_id<>target_action_id", .{}),
                r.of("(source_action_id IS NULL)<>(source_command_key IS NULL)", .{}),
            },
            .without_rowid = true,
        },
        .{
            .name = "action_stop_command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "action_id", .type = .{ .text = .{ .min = 1, .max = 20 } }, .charset = "0-9" },
                .{ .name = "resolution_position", .type = .int, .nullable = true, .check = r.of("resolution_position>0", .{}) },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{references("command_key", "core_command", command_reference)},
            .without_rowid = true,
        },
        .{
            .name = "action_control_command",
            .columns = &.{
                .{ .name = "command_key", .type = .{ .text = null } },
                .{ .name = "action_id", .type = .{ .text = .{ .min = 1, .max = 20 } }, .charset = "0-9" },
                .{ .name = "selected_action_id", .type = .int, .nullable = true },
                .{ .name = "selection", .type = .{ .tag = &.{ "background", "final" } }, .nullable = true },
                .{ .name = "selection_position", .type = .int, .nullable = true, .check = r.of("selection_position>0", .{}) },
            },
            .primary_key = &.{"command_key"},
            .foreign_keys = &.{
                references("command_key", "core_command", command_reference),
                references("selected_action_id", "action_operation", &.{"action_id"}),
            },
            .checks = &.{
                r.of("(selected_action_id IS NULL AND selection IS NULL AND selection_position IS NULL) OR (selected_action_id IS NOT NULL AND selection IS NOT NULL AND selection_position IS NOT NULL)", .{}),
            },
            .without_rowid = true,
        },
    };
};

pub const indexes = [_]Index{
    .{ .name = "message_admission_activity", .table = "message_admission", .columns = &.{ "session_ref", "source_kind", "admission_position" } },
    .{ .name = "conversation_entry_activity_user", .table = "conversation_entry", .columns = &.{ "session_ref", "entry_kind", "source_kind", "session_position" } },
    .{ .name = "conversation_entry_activity_assistant", .table = "conversation_entry", .columns = &.{ "session_ref", "entry_kind", "session_position" } },
    .{ .name = "action_stop_target", .table = "action_stop", .columns = &.{"target_action_id"} },
    .{ .name = "app_call_due", .table = "app_call", .columns = &.{ "wait_until", "action_id" } },
    .{ .name = "content_part_by_part", .table = "content_part", .columns = &.{"part_content_id"} },
    .{ .name = "session_obligation_parent", .table = "session", .columns = &.{ "parent_ref", "obligation_since", "session_ref" }, .where = "obligation_since IS NOT NULL" },
    .{ .name = "session_forward_owed_message", .table = "session_forward", .columns = &.{ "target_ref", "message_delivered" } },
    .{ .name = "session_workspace_list", .table = "session", .columns = &.{ "workspace_digest", "created_seq" } },
    .{ .name = "session_creator", .table = "session", .columns = &.{ "creator_ref", "session_ref" } },
    .{ .name = "session_tab", .table = "session", .columns = &.{ "archive_seq", "created_seq" } },
    .{ .name = "turn_one_active_per_session", .table = "turn", .columns = &.{"session_ref"}, .unique = true, .where = "outcome_code IS NULL" },
    .{ .name = "turn_tool_continuation", .table = "turn", .columns = &.{"operation_id"}, .where = "outcome_code IS NULL AND continuation_operation_id=operation_id" },
    .{ .name = "message_admission_session_order", .table = "message_admission", .columns = &.{ "session_ref", "turn_id", "admission_id" } },
    .{ .name = "message_admission_pending", .table = "message_admission", .columns = &.{ "admission_id", "session_ref" }, .where = "turn_id IS NULL" },
    .{ .name = "message_admission_session_pending", .table = "message_admission", .columns = &.{ "session_ref", "admission_id" }, .where = "turn_id IS NULL" },
    .{ .name = "message_admission_session_id", .table = "message_admission", .columns = &.{ "session_ref", "admission_id" } },
    .{ .name = "session_admission_session_order", .table = "session_admission", .columns = &.{ "session_ref", "turn_id", "admission_id" } },
    .{ .name = "session_admission_pending", .table = "session_admission", .columns = &.{ "admission_id", "session_ref" }, .where = "turn_id IS NULL" },
    .{ .name = "session_admission_session_pending", .table = "session_admission", .columns = &.{ "session_ref", "admission_id" }, .where = "turn_id IS NULL" },
    .{ .name = "message_admission_person", .table = "message_admission", .columns = &.{ "session_ref", "admission_position" }, .where = "source_kind=1" },
    .{ .name = "message_admission_unpositioned", .table = "message_admission", .columns = &.{"session_ref"}, .where = "admission_position IS NULL" },
    .{ .name = "message_admission_position", .table = "message_admission", .columns = &.{ "session_ref", "admission_position" } },
    .{ .name = "core_command_target_order", .table = "core_command", .columns = &.{ "target", "kind", "command_seq" } },
    .{ .name = "session_revision_instructions", .table = "session_revision", .columns = &.{ "session_ref", "instructions_content_id" } },
    .{ .name = "session_revision_output_schema", .table = "session_revision", .columns = &.{ "session_ref", "output_schema_content_id" } },
    .{ .name = "session_stop_exclusion", .table = "session_stop", .columns = &.{ "session_ref", "admission_cutoff", "position" } },
    .{ .name = "session_stop_unpositioned", .table = "session_stop", .columns = &.{"session_ref"}, .where = "position IS NULL" },
    .{ .name = "session_stop_position", .table = "session_stop", .columns = &.{ "session_ref", "position" } },
    .{ .name = "session_stop_turn", .table = "session_stop", .columns = &.{"selected_turn_id"} },
    .{ .name = "session_parent", .table = "session", .columns = &.{"parent_ref"}, .where = "parent_ref IS NOT NULL" },
    .{ .name = "session_stop_open", .table = "session_stop_owed", .columns = &.{ "settled", "child_ref" } },
    .{ .name = "session_forward_message", .table = "session_forward", .columns = &.{ "message_delivered", "source_id" } },
    .{ .name = "session_forward_open", .table = "session_forward", .columns = &.{"forward_id"}, .where = "position IS NULL" },
    .{ .name = "session_forward_feed", .table = "session_forward", .columns = &.{ "target_ref", "position" } },
    .{ .name = "action_operation_session_order", .table = "action_operation", .columns = &.{ "session_ref", "action_id" } },
    .{ .name = "action_operation_sender_handle", .table = "action_operation", .columns = &.{"sender_handle"}, .unique = true, .where = "sender_handle IS NOT NULL" },
    .{ .name = "action_operation_acceptance", .table = "action_operation", .columns = &.{ "session_ref", "acceptance_position" } },
    .{ .name = "action_operation_session_results", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "acceptance_position" }, .where = "acceptance_position IS NOT NULL AND background_position IS NULL" },
    .{ .name = "action_operation_approval", .table = "action_operation", .columns = &.{ "session_ref", "approval_position" }, .where = "approval_position IS NOT NULL" },
    .{ .name = "action_operation_unaccepted", .table = "action_operation", .columns = &.{"session_ref"}, .where = "acceptance_position IS NULL" },
    .{ .name = "action_operation_executable", .table = "action_operation", .columns = &.{"action_id"}, .where = "authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0" },
    .{ .name = "action_operation_unresolved_attempt", .table = "action_operation", .columns = &.{"action_id"}, .where = "resolution_code IS NULL AND attempt_ordinal=1" },
    .{ .name = "action_operation_indeterminate", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "call_ordinal" }, .where = "resolution_code='indeterminate'" },
    .{ .name = "model_tool_call_session_order", .table = "model_tool_call", .columns = &.{ "session_ref", "operation_id", "call_ordinal" } },
    .{ .name = "model_tool_call_session_results", .table = "model_tool_call", .columns = &.{ "session_ref", "operation_id", "acceptance_position" }, .where = "acceptance_position IS NOT NULL" },
    .{ .name = "model_tool_call_acceptance", .table = "model_tool_call", .columns = &.{ "session_ref", "acceptance_position" }, .where = "acceptance_position IS NOT NULL" },
    .{ .name = "model_operation_retry_due", .table = "model_operation", .columns = &.{ "retry_due_at_ms", "operation_id" }, .where = "resolution_code IS NULL AND " ++ r.render(retryAllowanceOpen("")) },
    .{ .name = "model_operation_retry_exhausted", .table = "model_operation", .columns = &.{"operation_id"}, .where = r.render(retryExhausted("")) },
    .{ .name = "model_operation_session_history", .table = "model_operation", .columns = &.{ "session_ref", "operation_id" } },
    .{ .name = "action_operation_background", .table = "action_operation", .columns = &.{ "session_ref", "background_position" } },
    .{ .name = "action_operation_background_results", .table = "action_operation", .columns = &.{ "session_ref", "parent_operation_id", "background_position" }, .where = "background_position IS NOT NULL" },
    .{ .name = "action_operation_background_ready", .table = "action_operation", .columns = &.{ "parent_operation_id", "action_id" }, .where = "background_position IS NOT NULL AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0" },
    .{ .name = "action_operation_awaiting", .table = "action_operation", .columns = &.{ "session_ref", "action_id" }, .where = "authorized=0 AND resolution_code IS NULL" },
    .{ .name = "model_operation_turn_history", .table = "model_operation", .columns = &.{ "turn_id", "operation_id" } },
    .{ .name = "session_change_refused_operation", .table = "session_change", .columns = &.{ "refused_operation_id", "session_ref", "revision" } },
    .{ .name = "model_operation_effort_source", .table = "model_operation", .columns = &.{ "operation_id", "session_ref", "effort_source_revision" }, .unique = true },
    .{ .name = "model_operation_admission", .table = "model_operation", .columns = &.{ "session_ref", "admission_position" } },
    .{ .name = "model_operation_context_history", .table = "model_operation", .columns = &.{ "session_ref", "admission_position" }, .where = oneOf("resolution_code", &accepted_resolutions) },
    .{ .name = "model_operation_compaction_bases", .table = "model_operation", .columns = &.{ "session_ref", "admission_position" }, .where = "purpose=1 AND " ++ resolutionIs("resolution_code", .compacted) },
    .{ .name = "conversation_entry_history", .table = "conversation_entry", .columns = &.{ "session_ref", "session_position" } },
    .{ .name = "agents_md_capture_directory", .table = "agents_md_capture", .columns = &.{ "session_ref", "directory_digest" } },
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
