pub fn positionSql(comptime call: []const u8, comptime action: []const u8) []const u8 {
    return "coalesce(" ++ call ++ ".acceptance_position," ++ action ++ ".background_position," ++ action ++ ".acceptance_position)";
}

pub fn contentSql(comptime call: []const u8, comptime action: []const u8) []const u8 {
    return "coalesce(" ++ call ++ ".rejection_content_id," ++ action ++ ".background_content_id," ++ action ++ ".resolution_content_id)";
}

pub fn actionPositionSql(comptime action: []const u8) []const u8 {
    return "coalesce(" ++ action ++ ".background_position," ++ action ++ ".acceptance_position)";
}

pub fn actionContentSql(comptime action: []const u8) []const u8 {
    return "coalesce(" ++ action ++ ".background_content_id," ++ action ++ ".resolution_content_id)";
}

pub fn resolutionPublicationSql(comptime action: []const u8, comptime publication: []const u8) []const u8 {
    return "CASE WHEN " ++ action ++ ".acceptance_position=" ++ actionPositionSql(action) ++ " THEN " ++ publication ++ " END";
}
