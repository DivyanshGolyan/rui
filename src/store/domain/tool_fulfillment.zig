const std = @import("std");
const rules = @import("../rules/rule.zig");

/// The position a tool call's result is published at: the call's acceptance, else the Action's background, else its acceptance.
pub fn position(comptime call: []const u8, comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({call}.acceptance_position,{action}.background_position,{action}.acceptance_position)", .{ .call = call, .action = action });
}

/// The content a tool call's result is published at: the call's rejection, else the Action's background, else its resolution.
pub fn content(comptime call: []const u8, comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({call}.rejection_content_id,{action}.background_content_id,{action}.resolution_content_id)", .{ .call = call, .action = action });
}

/// The position an Action's result is published at: its background, else its acceptance.
pub fn actionPosition(comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({action}.background_position,{action}.acceptance_position)", .{ .action = action });
}

/// The content an Action's result is published at: its background, else its resolution.
pub fn actionContent(comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({action}.background_content_id,{action}.resolution_content_id)", .{ .action = action });
}

/// The publication of an Action's resolution, given only while its acceptance is the position the Action is published at.
pub fn resolutionPublication(comptime action: []const u8, comptime publication: rules.Expr) rules.Expr {
    return rules.of("CASE WHEN {action}.acceptance_position={position} THEN {publication} END", .{ .action = action, .position = actionPosition(action), .publication = publication });
}

test "tool-fulfillment rules render the text the fulfillment statements were built from" {
    try std.testing.expectEqualStrings("coalesce(c.acceptance_position,a.background_position,a.acceptance_position)", comptime rules.render(position("c", "a")));
    try std.testing.expectEqualStrings("coalesce(c.rejection_content_id,a.background_content_id,a.resolution_content_id)", comptime rules.render(content("c", "a")));
    try std.testing.expectEqualStrings("coalesce(a.background_position,a.acceptance_position)", comptime rules.render(actionPosition("a")));
    try std.testing.expectEqualStrings("coalesce(a.background_content_id,a.resolution_content_id)", comptime rules.render(actionContent("a")));
    try std.testing.expectEqualStrings("CASE WHEN a.acceptance_position=coalesce(a.background_position,a.acceptance_position) THEN p.publication END", comptime rules.render(resolutionPublication("a", rules.of("p.publication", .{}))));
}
