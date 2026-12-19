const std = @import("std");

pub const Field = struct {
    path: []const u8,
    kind: enum { string, integer, boolean },
    nullable: bool = false,
    required: bool = false,
    values: []const []const u8 = &.{},
};

pub fn fields(event: []const u8) ?[]const Field {
    if (std.mem.eql(u8, event, "check_run")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "completed", "created" } },
        .{ .path = "check_run.id", .kind = .integer, .required = true },
        .{ .path = "check_run.name", .kind = .string, .required = true },
        .{ .path = "check_run.status", .kind = .string, .required = true, .values = &.{ "completed", "in_progress", "pending", "queued" } },
        .{ .path = "check_run.conclusion", .kind = .string, .nullable = true, .required = true, .values = &.{ "action_required", "cancelled", "failure", "neutral", "pending", "skipped", "stale", "startup_failure", "success", "timed_out", "waiting" } },
        .{ .path = "check_run.head_sha", .kind = .string, .required = true },
    };
    if (std.mem.eql(u8, event, "commit_comment")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{"created"} },
        .{ .path = "comment.id", .kind = .integer, .required = true },
        .{ .path = "comment.user.login", .kind = .string },
        .{ .path = "comment.user.type", .kind = .string, .values = &.{ "Bot", "Organization", "User" } },
        .{ .path = "comment.body", .kind = .string, .required = true },
    };
    if (std.mem.eql(u8, event, "discussion")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "answered", "category_changed", "closed", "edited", "locked", "unanswered", "unlocked" } },
        .{ .path = "discussion.number", .kind = .integer, .required = true },
        .{ .path = "discussion.title", .kind = .string, .required = true },
        .{ .path = "discussion.state", .kind = .string, .required = true, .values = &.{ "closed", "converting", "locked", "open", "transferring" } },
        .{ .path = "discussion.locked", .kind = .boolean, .required = true },
        .{ .path = "discussion.answer_html_url", .kind = .string, .nullable = true, .required = true },
        .{ .path = "discussion.body", .kind = .string, .required = true },
        .{ .path = "discussion.category.name", .kind = .string, .required = true },
    };
    if (std.mem.eql(u8, event, "discussion_comment")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "created", "deleted", "edited" } },
        .{ .path = "comment.id", .kind = .integer, .required = true },
        .{ .path = "comment.body", .kind = .string, .required = true },
        .{ .path = "comment.user.login", .kind = .string },
        .{ .path = "comment.parent_id", .kind = .integer, .nullable = true, .required = true },
    };
    if (std.mem.eql(u8, event, "issue_comment")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "created", "deleted", "edited" } },
        .{ .path = "comment.id", .kind = .integer, .required = true },
        .{ .path = "comment.user.login", .kind = .string },
        .{ .path = "comment.user.type", .kind = .string, .values = &.{ "Bot", "Mannequin", "Organization", "User" } },
        .{ .path = "comment.body", .kind = .string, .required = true },
    };
    if (std.mem.eql(u8, event, "issues")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "assigned", "closed", "edited", "opened", "unassigned" } },
        .{ .path = "issue.number", .kind = .integer },
        .{ .path = "issue.state", .kind = .string, .values = &.{ "closed", "open" } },
        .{ .path = "issue.title", .kind = .string },
    };
    if (std.mem.eql(u8, event, "pull_request")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "closed", "converted_to_draft", "dequeued", "edited", "enqueued", "opened", "ready_for_review", "synchronize" } },
        .{ .path = "pull_request.number", .kind = .integer },
        .{ .path = "pull_request.merged", .kind = .boolean, .nullable = true },
        .{ .path = "pull_request.draft", .kind = .boolean },
        .{ .path = "pull_request.head.sha", .kind = .string },
    };
    if (std.mem.eql(u8, event, "pull_request_review")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "dismissed", "edited", "submitted" } },
        .{ .path = "review.id", .kind = .integer, .required = true },
        .{ .path = "review.user.login", .kind = .string },
        .{ .path = "review.state", .kind = .string, .required = true },
        .{ .path = "review.body", .kind = .string, .nullable = true, .required = true },
    };
    if (std.mem.eql(u8, event, "pull_request_review_comment")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "created", "deleted", "edited" } },
        .{ .path = "comment.id", .kind = .integer, .required = true },
        .{ .path = "comment.user.login", .kind = .string },
        .{ .path = "comment.user.type", .kind = .string, .values = &.{ "Bot", "Organization", "User" } },
        .{ .path = "comment.body", .kind = .string, .required = true },
    };
    if (std.mem.eql(u8, event, "pull_request_review_thread")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "resolved", "unresolved" } },
    };
    if (std.mem.eql(u8, event, "push")) return &.{
        .{ .path = "ref", .kind = .string, .required = true },
        .{ .path = "after", .kind = .string, .required = true },
        .{ .path = "before", .kind = .string, .required = true },
        .{ .path = "deleted", .kind = .boolean, .required = true },
    };
    if (std.mem.eql(u8, event, "reaction")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "created", "deleted" } },
        .{ .path = "reaction.id", .kind = .integer, .required = true },
        .{ .path = "reaction.content", .kind = .string, .required = true, .values = &.{ "+1", "-1", "confused", "eyes", "heart", "hooray", "laugh", "rocket" } },
        .{ .path = "reaction.user.login", .kind = .string },
    };
    if (std.mem.eql(u8, event, "status")) return &.{
        .{ .path = "state", .kind = .string, .required = true, .values = &.{ "error", "failure", "pending", "success" } },
        .{ .path = "context", .kind = .string, .required = true },
        .{ .path = "sha", .kind = .string, .required = true },
    };
    if (std.mem.eql(u8, event, "workflow_job")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "completed", "in_progress", "queued", "waiting" } },
        .{ .path = "workflow_job.id", .kind = .integer },
        .{ .path = "workflow_job.name", .kind = .string },
        .{ .path = "workflow_job.status", .kind = .string },
        .{ .path = "workflow_job.conclusion", .kind = .string, .nullable = true },
    };
    if (std.mem.eql(u8, event, "workflow_run")) return &.{
        .{ .path = "action", .kind = .string, .required = true, .values = &.{ "completed", "in_progress", "requested" } },
        .{ .path = "workflow_run.id", .kind = .integer, .required = true },
        .{ .path = "workflow_run.name", .kind = .string, .nullable = true, .required = true },
        .{ .path = "workflow_run.head_branch", .kind = .string, .nullable = true, .required = true },
        .{ .path = "workflow_run.head_sha", .kind = .string, .required = true },
        .{ .path = "workflow_run.run_attempt", .kind = .integer, .required = true },
        .{ .path = "workflow_run.status", .kind = .string, .required = true, .values = &.{ "completed", "in_progress", "pending", "queued", "requested", "waiting" } },
        .{ .path = "workflow_run.conclusion", .kind = .string, .nullable = true, .required = true, .values = &.{ "action_required", "cancelled", "failure", "neutral", "skipped", "stale", "startup_failure", "success", "timed_out" } },
    };
    return null;
}
