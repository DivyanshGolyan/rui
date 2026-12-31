const r = @import("rule.zig");

pub fn skill(comptime t: []const u8) r.Expr {
    return r.of("{t}.kind='skill' AND {t}.admission_id IS NOT NULL AND {t}.position IS NOT NULL AND {t}.name IS NOT NULL AND {t}.directory IS NULL AND {t}.directory_digest IS NULL", .{ .t = t });
}

pub fn guidance(comptime t: []const u8) r.Expr {
    return r.of("{t}.kind='agents_md' AND {t}.admission_id IS NULL AND {t}.position IS NULL AND {t}.name IS NULL AND {t}.directory IS NOT NULL AND {t}.directory_digest IS NOT NULL", .{ .t = t });
}
