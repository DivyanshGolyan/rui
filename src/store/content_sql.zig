pub fn join(comptime alias: []const u8, comptime reference: []const u8) []const u8 {
    return "LEFT JOIN content " ++ alias ++ " ON " ++ alias ++ ".content_id=" ++ reference ++ " ";
}

pub fn joinIdentity(comptime alias: []const u8, comptime digest: []const u8, comptime length: []const u8, comptime private: []const u8) []const u8 {
    return "LEFT JOIN content " ++ alias ++ " ON " ++ alias ++ ".digest=" ++ digest ++ " AND " ++ alias ++ ".byte_length=" ++ length ++ " AND " ++ alias ++ ".private=" ++ private ++ " ";
}

pub fn joinStored(comptime alias: []const u8, comptime reference: []const u8) []const u8 {
    return "JOIN content " ++ alias ++ " ON " ++ alias ++ ".content_id=" ++ reference ++ " ";
}
