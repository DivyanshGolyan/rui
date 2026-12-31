const std = @import("std");
const creation = @import("creation.zig");
const saved = @import("saved_configuration.zig");
const bounded = @import("../../bounded.zig");
const Name = @import("../../connection_name.zig").Name;
const session_id = @import("../../session_id.zig");
const skill = @import("../../skill_reference.zig");
const validId = @import("../mail_value.zig").validId;

pub const FrozenCreation = creation.Request;
pub const Reply = struct {
    request_id: u64,
    frozen_id: u64,
    outcome: enum { created, aborted },
    revision: ?u64,
    admission: ?u64,
};

fn tag(comptime T: type) u8 {
    return if (@hasDecl(T, "wire_tag")) T.wire_tag else 1;
}
const settings_fields = .{ "provider", "codec", "model", "instructions_id", "tool_set_id", "loaded_tool_set_id", "permission_mode", "output_schema_id", "compaction_trigger", "output_reservation", "reasoning_effort", "label", "app_tool_set_id", "app_lane", "compaction_instructions_id", "metadata_id", "discover_mcp", "follow_defaults" };
const not_inherited = .{ "revision", "next_position", "created_at", "parent_ref", "previous_reasoning_effort" };
comptime {
    @setEvalBranchQuota(10_000);
    for (std.meta.fieldNames(saved.CurrentConfiguration)) |field| {
        var listed = 0;
        for (settings_fields ++ not_inherited) |name| listed += @intFromBool(std.mem.eql(u8, name, field));
        if (listed != 1) @compileError(field ++ " goes once in settings_fields, or in not_inherited if a child doesn't get it");
    }
}

fn put(writer: *std.Io.Writer, value: anytype) !void {
    const T = @TypeOf(value);
    if (T == saved.CurrentConfiguration) {
        inline for (settings_fields) |name| try put(writer, @field(value, name));
    } else if (comptime bounded.isBounded(T) or T == Name) {
        try put(writer, value.slice());
    } else switch (@typeInfo(T)) {
        .int => try writer.writeInt(T, value, .little),
        .bool => try writer.writeByte(@intFromBool(value)),
        .@"enum" => try writer.writeByte(@backingInt(value)),
        .optional => {
            try put(writer, value != null);
            if (value) |child| try put(writer, child);
        },
        .array => |a| if (a.child == u8) try writer.writeAll(&value) else for (value) |item| try put(writer, item),
        .pointer => {
            try put(writer, std.math.cast(u32, value.len) orelse return error.ValueTooLong);
            if (T == []const u8) try writer.writeAll(value) else for (value) |item| try put(writer, item);
        },
        .@"struct" => inline for (comptime std.meta.fieldNames(T)) |name| try put(writer, @field(value, name)),
        else => @compileError(@typeName(T)),
    }
}

const Decoder = struct {
    bytes: []const u8,
    arena: std.mem.Allocator,

    fn take(d: *Decoder, n: usize) ![]const u8 {
        if (n > d.bytes.len) return error.CorruptStore;
        defer d.bytes = d.bytes[n..];
        return d.bytes[0..n];
    }

    fn get(d: *Decoder, comptime T: type) !T {
        if (T == saved.CurrentConfiguration) {
            var result: T = .{ .revision = 1 };
            inline for (settings_fields) |name| @field(result, name) = try d.get(@FieldType(T, name));
            return result;
        }
        if (T == Name) return Name.parse(try d.get([]const u8)) orelse error.CorruptStore;
        if (comptime bounded.isBounded(T)) return T.from(try d.get([]const u8)) catch error.CorruptStore;
        return switch (@typeInfo(T)) {
            .int => std.mem.readInt(T, (try d.take(@sizeOf(T)))[0..@sizeOf(T)], .little),
            .bool => switch (try d.get(u8)) {
                0 => false,
                1 => true,
                else => error.CorruptStore,
            },
            .@"enum" => std.enums.fromInt(T, try d.get(u8)) orelse error.CorruptStore,
            .optional => |opt| if (try d.get(bool)) try d.get(opt.child) else null,
            .array => |a| if (a.child == u8) (try d.take(a.len))[0..a.len].* else blk: {
                var result: T = undefined;
                for (&result) |*item| item.* = try d.get(a.child);
                break :blk result;
            },
            .pointer => blk: {
                const n = try d.get(u32);
                if (T == []const u8) break :blk try d.take(n);
                if (n > d.bytes.len / 21) return error.CorruptStore;
                const captures = try d.arena.alloc(creation.Capture, n);
                for (captures) |*capture| capture.* = try d.get(creation.Capture);
                break :blk captures;
            },
            .@"struct" => blk: {
                var result: T = undefined;
                inline for (comptime std.meta.fieldNames(T)) |name| @field(result, name) = try d.get(@FieldType(T, name));
                break :blk result;
            },
            else => @compileError(@typeName(T)),
        };
    }
};

pub fn encode(arena: std.mem.Allocator, value: anytype) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(arena);
    if (@TypeOf(value.*) == FrozenCreation) {
        try output.writer.writeByte(if (value.origin == null) 2 else 1);
        inline for (comptime std.meta.fieldNames(FrozenCreation)) |name| {
            if (comptime std.mem.eql(u8, name, "origin")) {
                if (value.origin) |*origin| try put(&output.writer, origin.*);
            } else try put(&output.writer, @field(value, name));
        }
    } else {
        try output.writer.writeByte(tag(@TypeOf(value.*)));
        try put(&output.writer, value.*);
    }
    return output.written();
}

pub fn decode(arena: std.mem.Allocator, bytes: []const u8, comptime T: type) !T {
    var d: Decoder = .{ .bytes = bytes, .arena = arena };
    const version = try d.get(u8);
    const value = if (T == FrozenCreation) request: {
        var result: T = undefined;
        inline for (comptime std.meta.fieldNames(T)) |name| {
            if (comptime std.mem.eql(u8, name, "origin")) {
                result.origin = switch (version) {
                    1 => try d.get(creation.Origin),
                    2 => null,
                    else => return error.CorruptStore,
                };
            } else @field(result, name) = try d.get(@FieldType(T, name));
        }
        break :request result;
    } else if (version == tag(T)) try d.get(T) else return error.CorruptStore;
    if (d.bytes.len != 0) return error.CorruptStore;
    if (T == FrozenCreation) try validate(&value) else if (T == Reply) {
        if (!validId(value.request_id) or !validId(value.frozen_id) or value.admission == 0 or
            (value.outcome == .created and value.revision != 1) or
            (value.outcome == .aborted and (value.revision != null or value.admission != null))) return error.CorruptStore;
    } else try value.validate();
    return value;
}

fn validate(request: *const FrozenCreation) !void {
    const s = &request.settings;
    _ = try saved.permissionMode(s.permission_mode);
    if (request.origin) |*origin| if (origin.workspace.len == 0 or origin.workspace_key == 0) return error.CorruptStore;
    if (s.model.len == 0 or s.tool_set_id == 0 or s.instructions_id == null or
        s.loaded_tool_set_id == 0 or s.app_tool_set_id == 0 or s.compaction_trigger == 0 or request.command_key.len == 0 or
        request.creator == null or !std.mem.eql(u8, &request.creator.?, &request.key.sender.ref) or
        (request.source == .configure and request.captures.len != 0)) return error.CorruptStore;
    if (s.app_lane) |*ref| if (!session_id.valid(ref.slice())) return error.CorruptStore;
    if (s.label) |label| if (label.len == 0) return error.CorruptStore;
    if ((request.source == .configure) != (request.task_content_id == null) or request.task_content_id == 0 or
        request.source.agent() != (request.action != null)) return error.CorruptStore;
    if (request.action) |a| if (a.action_id == 0 or a.turn_id == 0 or a.parent_operation_id == 0) return error.CorruptStore;
    if (request.action) |a| if (a.choice) |choice| if (choice.model.len == 0) return error.CorruptStore;
    for (request.captures) |capture| {
        const name = capture.name_or_directory;
        if (!validId(capture.content_id) or name.len == 0 or !std.unicode.utf8ValidateSlice(name) or
            (capture.kind == .skill and !skill.validName(name)) or name.len > @import("../../workspace_path.zig").max_bytes) return error.CorruptStore;
    }
}
