const std = @import("std");
pub const Target = @import("github_target.zig").Kind;
const Text = []const u8;
const schema = @import("github_fields_generated.zig");

const repository_pull = blk: {
    const original = schema.fields("pull_request").?;
    var result = original[0..original.len].*;
    for (&result) |*field| {
        if (!std.mem.eql(u8, field.path, "action")) continue;
        var values: []const Text = &.{};
        for (field.values) |value| {
            if (std.mem.eql(u8, value, "enqueued") or std.mem.eql(u8, value, "dequeued")) continue;
            values = values ++ &[_]Text{value};
        }
        field.values = values;
    }
    break :blk result;
};

pub fn fields(target: ?Target, event: Text) ?[]const schema.Field {
    if (target == .repository and std.mem.eql(u8, event, "pull_request")) return &repository_pull;
    return schema.fields(event);
}

pub fn events(target: Target) []const Text {
    return switch (target) {
        .repository => &.{ "pull_request", "issues" },
        .pull_request => &.{ "pull_request", "pull_request_review", "pull_request_review_comment", "pull_request_review_thread", "issue_comment", "reaction", "check_run", "status", "workflow_run", "workflow_job" },
        .discussion => &.{ "discussion", "discussion_comment" },
        .issue => &.{ "issues", "issue_comment", "reaction" },
        .comment => &.{ "issue_comment", "reaction" },
        .review_comment => &.{ "pull_request_review_comment", "pull_request_review_thread", "reaction" },
        .workflow, .workflow_run => &.{ "workflow_run", "workflow_job" },
        .check_run => &.{"check_run"},
        .job => &.{"workflow_job"},
        .commit => &.{ "commit_comment", "check_run", "status", "workflow_run", "workflow_job" },
        .branch => &.{"push"},
    };
}

pub fn supports(target: Target, event: Text) bool {
    for (events(target)) |name| if (std.mem.eql(u8, name, event)) return true;
    return false;
}

const outcomes =
    \\["success","failure","cancelled","timed_out","action_required","startup_failure","stale"]
;
const commit_ci =
    \\{"event":"check_run","match":{"action":"completed","check_run":{"conclusion":
++ outcomes ++
    \\}}},{"event":"status","match":{"state":["success","failure","error"]}}
;
const new_comment =
    \\{"event":"issue_comment","match":{"action":"created"}}
;
const workflow_ci =
    \\[{"event":"workflow_run","match":{"action":"in_progress"}},
    \\{"event":"workflow_run","match":{"action":"completed","workflow_run":{"conclusion":
++ outcomes ++ "}}}]";
const run_ci =
    \\[{"event":"workflow_run","match":{"action":"completed"}},
    \\{"event":"workflow_job","match":{"action":"completed","workflow_job":{"conclusion":["failure","timed_out","action_required"]}}}]
;
const check_ci =
    \\[{"event":"check_run","match":{"check_run":{"status":["in_progress","completed"]}}}]
;
const job_ci =
    \\[{"event":"workflow_job","match":{"action":["in_progress","completed"]}}]
;

pub fn isGroup(name: Text) bool {
    return std.mem.eql(u8, name, "ci");
}

pub fn group(target: Target, name: Text) ?Text {
    if (!isGroup(name)) return null;
    return switch (target) {
        .pull_request, .commit => "[" ++ commit_ci ++ "]",
        .workflow => workflow_ci,
        .workflow_run => run_ci,
        .check_run => check_ci,
        .job => job_ci,
        else => null,
    };
}

pub fn defaults(target: Target) Text {
    return switch (target) {
        .repository =>
        \\[{"event":"pull_request","match":{"action":"opened"}},{"event":"issues","match":{"action":"opened"}}]
        ,
        .pull_request =>
        \\[{"event":"pull_request","match":{"action":["synchronize","converted_to_draft","ready_for_review","enqueued","dequeued","closed"]}},
        \\{"event":"pull_request_review","match":{"action":["submitted","dismissed"]}},
        \\{"event":"pull_request_review_comment","match":{"action":"created"}},
        \\"pull_request_review_thread",
        ++ new_comment ++ "," ++ commit_ci ++ "]",
        .discussion =>
        \\["discussion","discussion_comment"]
        ,
        .issue =>
        \\[{"event":"issues","match":{"action":["assigned","unassigned","edited","closed"]}},
        ++ new_comment ++ "]",
        .comment =>
        \\["issue_comment","reaction"]
        ,
        .review_comment =>
        \\["pull_request_review_comment","pull_request_review_thread","reaction"]
        ,
        .workflow, .workflow_run, .check_run, .job => group(target, "ci").?,
        .commit => "[\"commit_comment\"," ++ commit_ci ++ "]",
        .branch => "[\"push\"]",
    };
}
