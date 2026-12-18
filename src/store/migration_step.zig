pub const Step = struct {
    sqlite_strict_only: bool = false,
    sqlite: []const [:0]const u8,
    mysql: []const [:0]const u8,
};
