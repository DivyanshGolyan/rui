pub const FindTools = struct {
    words: [8][]const u8 = @splat(""),
    count: usize = 0,
    reload: bool = false,
    report: ?[]const u8 = null,
};
