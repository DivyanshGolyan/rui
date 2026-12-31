const std = @import("std");

pub fn join(comptime alias: []const u8, comptime reference: []const u8) []const u8 {
    return "LEFT JOIN content " ++ alias ++ " ON " ++ alias ++ ".content_id=" ++ reference ++ " ";
}

pub fn joinIdentity(comptime alias: []const u8, comptime digest: []const u8, comptime length: []const u8, comptime private: []const u8) []const u8 {
    return "LEFT JOIN content " ++ alias ++ " ON " ++ alias ++ ".digest=" ++ digest ++ " AND " ++ alias ++ ".byte_length=" ++ length ++ " AND " ++ alias ++ ".private=" ++ private ++ " ";
}

pub fn joinStored(comptime alias: []const u8, comptime reference: []const u8) []const u8 {
    return "JOIN content " ++ alias ++ " ON " ++ alias ++ ".content_id=" ++ reference ++ " ";
}

pub const TextPair = struct {
    first: [32]u8,
    second: [32]u8,

    pub fn matches(comptime pair: TextPair) []const u8 {
        return "(ca.digest=X'" ++ std.fmt.bytesToHex(pair.first, .lower) ++ "' AND cb.digest=X'" ++ std.fmt.bytesToHex(pair.second, .lower) ++ "')";
    }
};

pub fn publicTextPair(comptime first: []const u8, comptime second: []const u8, comptime selected: []const u8) []const u8 {
    return "(SELECT " ++ selected ++ " FROM content ca " ++ joinStored("cb", second) ++ "WHERE ca.content_id=" ++ first ++
        " AND ca.private=0 AND cb.private=0 AND ca.form=0 AND cb.form=0)";
}
