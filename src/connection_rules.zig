const std = @import("std");
const connection = @import("connection.zig");

pub const RequestFormat = enum {
    open_responses,
    openai_responses,
    anthropic_messages,
    openai_chat_completions,

    pub const labels = [_][]const u8{ "Open Responses", "OpenAI Responses", "Anthropic Messages", "OpenAI Chat Completions" };

    pub fn of(saved: connection.Codec) RequestFormat {
        return switch (saved) {
            .@"open-responses/1" => .open_responses,
            .@"openai-client-clock/1", .@"openai-plan-clock/1", .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3" => .openai_responses,
            .@"anthropic-messages/1" => .anthropic_messages,
            .@"openai-chat-completions/1" => .openai_chat_completions,
        };
    }

    pub fn dialect(self: RequestFormat) connection.Codec {
        return switch (self) {
            .open_responses => .@"open-responses/1",
            .openai_responses => .@"openai-responses/2",
            .anthropic_messages => .@"anthropic-messages/1",
            .openai_chat_completions => .@"openai-chat-completions/1",
        };
    }

    pub fn first(which: connection.Family) RequestFormat {
        for (std.enums.values(RequestFormat)) |format| if (format.family() == which) return format;
        unreachable;
    }

    pub fn label(self: RequestFormat) []const u8 {
        return labels[@backingInt(self)];
    }

    pub fn family(self: RequestFormat) connection.Family {
        return connection.codecFamily(self.dialect());
    }
};

pub const Dialects = struct {
    by_family: std.enums.EnumArray(connection.Family, connection.Codec) = blk: {
        var table: std.enums.EnumArray(connection.Family, connection.Codec) = .initUndefined();
        for (std.enums.values(connection.Family)) |family| table.set(family, RequestFormat.first(family).dialect());
        break :blk table;
    },

    pub fn record(self: *Dialects, codec: connection.Codec) void {
        self.by_family.set(connection.codecFamily(codec), codec);
    }

    pub fn get(self: Dialects, family: connection.Family) connection.Codec {
        return self.by_family.get(family);
    }

    pub fn formatFor(self: Dialects, family: connection.Family) RequestFormat {
        return RequestFormat.of(self.get(family));
    }
};

pub const Formats = struct {
    fallback: connection.Family = .responses,
    dialects: Dialects = .{},
    rules: []const Rule = &.{},

    pub fn single(codec: connection.Codec) Formats {
        var formats: Formats = .{ .fallback = connection.codecFamily(codec) };
        formats.dialects.record(codec);
        return formats;
    }

    pub fn copy(self: Formats, a: std.mem.Allocator) !Formats {
        var result = self;
        result.rules = try Rule.copy(a, self.rules);
        return result;
    }
};

const group_separators = "-:/";

pub const Rule = struct {
    pattern: []const u8,
    family: connection.Family,
    assignment: ?usize = null,

    pub fn group(id: []const u8) []const u8 {
        const separator = std.mem.indexOfAny(u8, id, group_separators) orelse return id;
        return id[0 .. separator + 1];
    }

    pub fn groupPattern(a: std.mem.Allocator, id: []const u8) ![]const u8 {
        const prefix = group(id);
        return if (std.mem.indexOfAny(u8, prefix, group_separators) == null) a.dupe(u8, id) else std.fmt.allocPrint(a, "{s}*", .{prefix});
    }

    pub fn copy(a: std.mem.Allocator, source: []const Rule) ![]Rule {
        const rules = try a.dupe(Rule, source);
        for (rules) |*rule| rule.pattern = try a.dupe(u8, rule.pattern);
        return rules;
    }
};
