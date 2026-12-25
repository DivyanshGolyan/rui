pub const Step = struct {
    sqlite_strict_only: bool = false,
    sqlite: []const [:0]const u8,
    sqlite_plain: ?[]const [:0]const u8 = null,
    mysql: []const [:0]const u8,
};
