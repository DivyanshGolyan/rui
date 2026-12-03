const std = @import("std");
const d = @import("github_discussion.zig");
const c = @import("github_discussion_compare.zig");
const request = @import("github_discussion_request.zig");
const t = std.testing;

fn sample(scope: c.Scope, coverage: @FieldType(c.Sample, "coverage"), records: []const c.Record) c.Sample {
    return .{ .scope = scope, .visibility = 1, .coverage = coverage, .records = records };
}

fn comment(pull: d.PullId, id: []const u8) !c.Record {
    return .{ .conversation = .{ .pull = pull, .id = try d.ConversationId.parse(id), .author = null, .edited_at = null } };
}

test "a visibility gap disarms removal only for its own scope" {
    var state = try c.State.init(t.allocator, 4, 8, 4096);
    defer state.deinit();
    var out: [8]c.Event = undefined;
    var bytes: [4096]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };
    const pull = try d.PullId.parse("PR");
    const scope: c.Scope = .{ .conversation = pull };
    const thread = try d.ThreadId.parse("thread");
    const nested: c.Scope = .{ .inline_comment = thread };
    const parent: c.Record = .{ .thread = .{ .id = thread, .pull = pull, .resolved = false, .outdated = false, .resolved_by = null } };
    _ = try state.observe(sample(.{ .thread = pull }, .complete, &.{parent}), &out, &ids);
    const original = try comment(pull, "original");
    const second = try comment(pull, "second");
    const inline_row: c.Record = .{ .inline_comment = .{ .id = try d.InlineId.parse("inline"), .thread = thread, .review = try d.ReviewId.parse("review"), .reply_to = try d.InlineId.parse("parent"), .author = null, .edited_at = null } };
    try t.expectEqual(0, (try state.observe(sample(nested, .partial, &.{inline_row}), &out, &ids)).len);
    try t.expectEqual(0, (try state.observe(sample(nested, .complete, &.{inline_row}), &out, &ids)).len);
    try t.expectEqual(0, (try state.observe(sample(scope, .complete, &.{ original, second }), &out, &ids)).len);
    var reply = inline_row;
    reply.inline_comment.id = try d.InlineId.parse("second-inline");
    const addition = try state.observe(sample(nested, .complete, &.{ inline_row, reply }), &out, &ids);
    try t.expectEqual(.added, addition[0].change);
    try t.expect(d.equal(c.Event.project(addition[0].change, reply), addition[0]));
    for ([_]@FieldType(c.Sample, "coverage"){ .partial, .unavailable }) |gap| {
        _ = try state.observe(sample(nested, .complete, &.{inline_row}), &out, &ids);
        try t.expectEqual(0, (try state.observe(sample(nested, gap, &.{}), &out, &ids)).len);
        var edited = original;
        edited.conversation.edited_at = .{ .utc = if (gap == .partial) 1 else 2 };
        const edit = try state.observe(sample(scope, .partial, &.{edited}), &out, &ids);
        try t.expectEqual(1, edit.len);
        try t.expectEqual(.edited, edit[0].change);
        try t.expect(d.equal(c.Event.project(edit[0].change, edited), edit[0]));
        try t.expectEqual(0, (try state.observe(sample(nested, .complete, &.{}), &out, &ids)).len);
    }
    _ = try state.observe(sample(scope, .complete, &.{ original, second }), &out, &ids);
    const deletion = try state.observe(sample(scope, .complete, &.{original}), &out, &ids);
    try t.expectEqual(1, deletion.len);
    try t.expectEqual(.removed, deletion[0].change);
    try t.expect(d.equal(c.Event.project(deletion[0].change, second), deletion[0]));
    var changed_visibility = sample(scope, .complete, &.{});
    changed_visibility.visibility = 2;
    try t.expectEqual(0, (try state.observe(changed_visibility, &out, &ids)).len);
}

test "equal reaction counts yield one identity addition and removal per parent" {
    var state = try c.State.init(t.allocator, 8, 8, 4096);
    defer state.deinit();
    var out: [2]c.Event = undefined;
    var bytes: [4096]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };
    const Id = @FieldType(d.Reaction, "id");
    const targets = [_]d.ReactionTarget{
        .{ .pull = try d.PullId.parse("PR") },                      .{ .review = try d.ReviewId.parse("review") },
        .{ .conversation = try d.ConversationId.parse("comment") }, .{ .inline_comment = try d.InlineId.parse("inline") },
    };
    const pull = targets[0].pull;
    const thread = try d.ThreadId.parse("thread");
    const parents = [_]c.Record{
        .{ .review = .{ .id = targets[1].review, .pull = pull, .state = .approved, .submitted_at = null, .edited_at = null, .author = null } },
        try comment(pull, "comment"),
        .{ .thread = .{ .id = thread, .pull = pull, .resolved = false, .outdated = false, .resolved_by = null } },
        .{ .inline_comment = .{ .id = targets[3].inline_comment, .thread = thread, .review = null, .reply_to = null, .author = null, .edited_at = null } },
    };
    const scopes = [_]c.Scope{ .{ .review = pull }, .{ .conversation = pull }, .{ .thread = pull }, .{ .inline_comment = thread } };
    for (parents, scopes) |parent, scope| _ = try state.observe(sample(scope, .complete, &.{parent}), &out, &ids);
    for (targets) |target| {
        const scope: c.Scope = .{ .reaction = target };
        const old: c.Record = .{ .reaction = .{ .id = try Id.parse("old"), .target = target, .actor = null, .emoji = .heart } };
        const new: c.Record = .{ .reaction = .{ .id = try Id.parse("new"), .target = target, .actor = null, .emoji = .heart } };
        try t.expectEqual(0, (try state.observe(sample(scope, .complete, &.{old}), &out, &ids)).len);
        try t.expectEqual(0, (try state.observe(sample(scope, .deferred, &.{}), &out, &ids)).len);
        try t.expectError(error.PendingOutputFull, state.observe(sample(scope, .complete, &.{new}), out[0..1], &ids));
        const swap = try state.observe(sample(scope, .complete, &.{new}), &out, &ids);
        try expectEvents(&.{ c.Event.project(.added, new), c.Event.project(.removed, old) }, swap);
        try t.expectEqual(0, (try state.observe(sample(scope, .complete, &.{new}), &out, &ids)).len);
    }
}

test "review request, review decision, review state and thread changes carry their own targets" {
    var state = try c.State.init(t.allocator, 4, 8, 4096);
    defer state.deinit();
    var out: [4]c.Event = undefined;
    var bytes: [4096]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };
    const pull = try d.PullId.parse("PR");
    const request_scope: c.Scope = .{ .review_request = pull };
    const review_scope: c.Scope = .{ .review = pull };
    const thread_scope: c.Scope = .{ .thread = pull };
    const decision_scope: c.Scope = .{ .decision = pull };
    const team: d.Actor = .{ .kind = .team, .id = try @FieldType(d.Actor, "id").parse("team") };
    const user: d.Actor = .{ .kind = .user, .id = try @FieldType(d.Actor, "id").parse("user") };
    const RequestId = @FieldType(d.ReviewRequest, "id");
    const requested = [_]c.Record{
        .{ .review_request = .{ .id = try RequestId.parse("request-team"), .pull = pull, .reviewer = team } },
        .{ .review_request = .{ .id = try RequestId.parse("request-user"), .pull = pull, .reviewer = user } },
    };
    _ = try state.observe(sample(request_scope, .complete, &.{}), &out, &ids);
    const adds = try state.observe(sample(request_scope, .complete, &requested), &out, &ids);
    try expectEvents(&.{ c.Event.project(.added, requested[0]), c.Event.project(.added, requested[1]) }, adds);
    var review: c.Record = .{ .review = .{ .id = try d.ReviewId.parse("review"), .pull = pull, .author = user, .state = .pending, .submitted_at = null, .edited_at = null } };
    _ = try state.observe(sample(review_scope, .complete, &.{review}), &out, &ids);
    review.review.state = .approved;
    try t.expectEqual(.review_submitted, (try state.observe(sample(review_scope, .complete, &.{review}), &out, &ids))[0].change);
    review.review.state = .dismissed;
    review.review.edited_at = .{ .utc = 1 };
    const reviewed = try state.observe(sample(review_scope, .complete, &.{review}), &out, &ids);
    try expectEvents(&.{ c.Event.project(.review_dismissed, review), c.Event.project(.edited, review) }, reviewed);
    const removed = try state.observe(sample(request_scope, .complete, &.{}), &out, &ids);
    try expectEvents(&.{ c.Event.project(.removed, requested[0]), c.Event.project(.removed, requested[1]) }, removed);
    var thread: c.Record = .{ .thread = .{ .id = try d.ThreadId.parse("thread"), .pull = pull, .resolved = false, .outdated = false, .resolved_by = null } };
    _ = try state.observe(sample(thread_scope, .complete, &.{thread}), &out, &ids);
    thread.thread.resolved = true;
    try t.expectEqual(.thread_resolved, (try state.observe(sample(thread_scope, .complete, &.{thread}), &out, &ids))[0].change);
    thread.thread.resolved = false;
    thread.thread.outdated = true;
    const changed = try state.observe(sample(thread_scope, .complete, &.{thread}), &out, &ids);
    try expectEvents(&.{ c.Event.project(.thread_reopened, thread), c.Event.project(.thread_outdated, thread) }, changed);
    _ = try state.observe(sample(decision_scope, .complete, &.{.{ .decision = .{ .pull = pull, .decision = null } }}), &out, &ids);
    try t.expectEqual(.review_decision, (try state.observe(sample(decision_scope, .complete, &.{.{ .decision = .{ .pull = pull, .decision = .approved } }}), &out, &ids))[0].change);
}

test "coverage requires a contiguous cursor chain with one parent and unique IDs" {
    const pull = try d.PullId.parse("PR");
    const other = try d.PullId.parse("other");
    const a = (try comment(pull, "a")).conversation;
    const b = (try comment(pull, "b")).conversation;
    var buffer: [2]c.Record = undefined;
    var bytes: [64]u8 = undefined;
    for (0..7) |case| {
        var ids: d.IdBytes = .{ .buffer = &bytes };
        var read: c.Read = .{};
        const storage = buffer[0..if (case == 6) 1 else 2];
        const initial = sample(.{ .conversation = pull }, .unavailable, &.{});
        const first = read.append(.conversation, .{ .parent = pull, .len = 1, .total = 2, .end = .more, .next_cursor = "next" }, initial, storage, 0, null, &.{a}, &ids);
        const second = read.append(.conversation, .{ .parent = if (case == 3) other else pull, .len = 1, .total = if (case == 4) 3 else 2, .end = .last }, first, storage, if (case == 2) 0 else 1, if (case == 1) "wrong" else "next", &.{if (case == 5) a else b}, &ids);
        const expected: @FieldType(c.Sample, "coverage") = if (case == 0) .complete else .partial;
        try t.expectEqual(expected, second.coverage);
    }
}

test "a raw checked ID is usable in a serialized continuation" {
    const id = try d.ReviewId.parse("review+/=");
    const payload = try (request.Request{ .continuations = &.{.{ .cursor = "next", .target = .{ .reactions = .{ .review = id.bytes() } } }} }).body(t.allocator);
    defer t.allocator.free(payload);
    try t.expect(std.mem.indexOf(u8, payload, id.bytes()) != null);
}

test "capacity loss disarms removals without resetting other collections" {
    var state = try c.State.init(t.allocator, 2, 2, 4096);
    defer state.deinit();
    var out: [4]c.Event = undefined;
    var bytes: [4096]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };
    const pull = try d.PullId.parse("PR");
    const scope: c.Scope = .{ .conversation = pull };
    const other = try d.PullId.parse("other");
    const other_scope: c.Scope = .{ .conversation = other };
    const a = try comment(pull, "a");
    const b = try comment(pull, "b");
    const independent = try comment(other, "other-comment");
    _ = try state.observe(sample(scope, .complete, &.{a}), &out, &ids);
    _ = try state.observe(sample(other_scope, .complete, &.{independent}), &out, &ids);
    try t.expectError(error.DiscussionCapacity, state.observe(sample(scope, .complete, &.{ a, b }), &out, &ids));
    try t.expectEqual(0, (try state.observe(sample(scope, .complete, &.{}), &out, &ids)).len);
    const events = try state.observe(sample(other_scope, .complete, &.{}), &out, &ids);
    try expectEvents(&.{c.Event.project(.removed, independent)}, events);
}

fn expectEvents(expected: []const c.Event, actual: []const c.Event) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try t.expect(d.equal(want, got));
}

test "PRW-3 a scope batch commits only with both event slots and ID bytes" {
    const pull = try d.PullId.parse("pull");
    const scope: c.Scope = .{ .conversation = pull };
    const previous = try comment(pull, "previous");
    const next = try comment(pull, "next");
    for ([_]bool{ true, false }) |exhaust_slots| {
        var state = try c.State.init(t.allocator, 1, 2, 128);
        defer state.deinit();
        var out: [2]c.Event = undefined;
        var bytes: [32]u8 = undefined;
        var ids: d.IdBytes = .{ .buffer = &bytes, .used = 1 };
        _ = try state.observe(sample(scope, .complete, &.{previous}), &out, &ids);
        if (!exhaust_slots) ids.buffer = bytes[0..6];
        const expected: anyerror = if (exhaust_slots) error.PendingOutputFull else error.IdBytesFull;
        try t.expectError(expected, state.observe(sample(scope, .complete, &.{next}), out[0..if (exhaust_slots) 1 else 2], &ids));
        try t.expectEqual(1, ids.used);
        ids.buffer = &bytes;
        try expectEvents(&.{ c.Event.project(.added, next), c.Event.project(.removed, previous) }, try state.observe(sample(scope, .complete, &.{next}), &out, &ids));
    }
}

test "PRW-3 omitted scopes disarm removals and an authoritative disappearance retires children" {
    var state = try c.State.init(t.allocator, 4, 8, 512);
    defer state.deinit();
    const pull = try d.PullId.parse("pull");
    const conversation: c.Scope = .{ .conversation = pull };
    const parent = try comment(pull, "conversation");
    const target: d.ReactionTarget = .{ .conversation = parent.conversation.id };
    const reaction: c.Scope = .{ .reaction = target };
    const row: c.Record = .{ .reaction = .{ .id = try @FieldType(d.Reaction, "id").parse("reaction"), .target = target, .emoji = .heart, .actor = null } };
    var out: [2]c.Event = undefined;
    var bytes: [128]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };
    const parent_sample = sample(conversation, .complete, &.{parent});
    _ = try state.observe(parent_sample, &out, &ids);
    _ = try state.observe(sample(reaction, .complete, &.{row}), &out, &ids);
    state.omit(&.{parent_sample});
    try t.expectEqual(0, (try state.observe(sample(reaction, .complete, &.{}), &out, &ids)).len);
    _ = try state.observe(sample(reaction, .complete, &.{row}), &out, &ids);
    try expectEvents(&.{c.Event.project(.removed, parent)}, try state.observe(sample(conversation, .complete, &.{}), &out, &ids));
    try t.expectEqual(0, (try state.observe(sample(reaction, .complete, &.{}), &out, &ids)).len);
}

test "PRW-3 complete parent replacements reclaim held descendants across coverage gaps" {
    const pull = try d.PullId.parse("pull");
    const thread = try d.ThreadId.parse("thread");
    const inline_id = try d.InlineId.parse("inline");
    const threads: c.Scope = .{ .thread = pull };
    const comments: c.Scope = .{ .inline_comment = thread };
    const target: d.ReactionTarget = .{ .inline_comment = inline_id };
    const reactions: c.Scope = .{ .reaction = target };
    const spare: c.Scope = .{ .conversation = pull };
    const parent: c.Record = .{ .thread = .{ .id = thread, .pull = pull, .resolved = false, .outdated = false, .resolved_by = null } };
    const child: c.Record = .{ .inline_comment = .{ .id = inline_id, .thread = thread, .review = null, .reply_to = null, .author = null, .edited_at = null } };
    const reaction: c.Record = .{ .reaction = .{ .id = try @FieldType(d.Reaction, "id").parse("reaction"), .target = target, .emoji = .heart, .actor = null } };

    const Gap = enum { partial_gap, unavailable_gap, changed_visibility, provisional };
    for (std.enums.values(Gap)) |gap| {
        var state = try c.State.init(t.allocator, 3, 3, 128);
        defer state.deinit();
        var out: [3]c.Event = undefined;
        var bytes: [128]u8 = undefined;
        var ids: d.IdBytes = .{ .buffer = &bytes };
        try expectEvents(&.{}, try state.observe(sample(threads, if (gap == .provisional) .partial else .complete, &.{parent}), &out, &ids));
        try expectEvents(&.{}, try state.observe(sample(comments, .complete, &.{child}), &out, &ids));
        try expectEvents(&.{}, try state.observe(sample(reactions, .complete, &.{reaction}), &out, &ids));
        var replacement = sample(threads, .complete, &.{});
        switch (gap) {
            .partial_gap => try expectEvents(&.{}, try state.observe(sample(threads, .partial, &.{}), &out, &ids)),
            .unavailable_gap => try expectEvents(&.{}, try state.observe(sample(threads, .unavailable, &.{}), &out, &ids)),
            .changed_visibility => {
                replacement.visibility = 2;
                var partial = replacement;
                partial.coverage = .partial;
                try expectEvents(&.{}, try state.observe(partial, &out, &ids));
            },
            .provisional => {},
        }
        try t.expectError(error.DiscussionCapacity, state.observe(sample(spare, .complete, &.{}), &out, &ids));
        try expectEvents(&.{}, try state.observe(replacement, &out, &ids));
        try expectEvents(&.{}, try state.observe(sample(spare, .complete, &.{ try comment(pull, "one"), try comment(pull, "two"), try comment(pull, "three") }), &out, &ids));
        // A previously held reaction would emit a removal here if it survived the replacement.
        try expectEvents(&.{}, try state.observe(sample(reactions, .complete, &.{}), &out, &ids));
    }
}

test "PRW-3 partial baselines report known changes and seed historical identities silently" {
    var state = try c.State.init(t.allocator, 1, 3, 128);
    defer state.deinit();
    var out: [3]c.Event = undefined;
    var bytes: [128]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };
    const pull = try d.PullId.parse("pull");
    const scope: c.Scope = .{ .review = pull };
    var known: c.Record = .{ .review = .{ .id = try d.ReviewId.parse("known"), .pull = pull, .state = .pending, .author = null, .submitted_at = null, .edited_at = null } };
    var historical = known;
    historical.review.id = try d.ReviewId.parse("historical");
    historical.review.state = .approved;
    var complete_only = historical;
    complete_only.review.id = try d.ReviewId.parse("complete-only");
    var later = historical;
    later.review.id = try d.ReviewId.parse("later");

    try expectEvents(&.{}, try state.observe(sample(scope, .partial, &.{known}), &out, &ids));
    try expectEvents(&.{}, try state.observe(sample(scope, .partial, &.{historical}), &out, &ids));
    known.review.state = .approved;
    known.review.edited_at = .{ .utc = 1 };
    try expectEvents(&.{ c.Event.project(.review_submitted, known), c.Event.project(.edited, known) }, try state.observe(sample(scope, .partial, &.{known}), &out, &ids));
    known.review.state = .dismissed;
    try expectEvents(&.{c.Event.project(.review_dismissed, known)}, try state.observe(sample(scope, .complete, &.{ known, complete_only }), &out, &ids));
    try expectEvents(&.{c.Event.project(.review_submitted, later)}, try state.observe(sample(scope, .partial, &.{later}), &out, &ids));
}

test "PRW-3 rejected parents cannot seed children and replacement reuses retired capacity" {
    const pull = try d.PullId.parse("pull");
    const scope: c.Scope = .{ .conversation = pull };
    const first = try comment(pull, "first");
    const next = try comment(pull, "0123456789ABCDEF");
    const extra = try comment(pull, "extra");
    const first_target: d.ReactionTarget = .{ .conversation = first.conversation.id };
    const next_target: d.ReactionTarget = .{ .conversation = next.conversation.id };
    const first_scope: c.Scope = .{ .reaction = first_target };
    const next_scope: c.Scope = .{ .reaction = next_target };
    const ReactionId = @FieldType(d.Reaction, "id");
    const old_reaction: c.Record = .{ .reaction = .{ .id = try ReactionId.parse("long_old_reaction"), .target = first_target, .emoji = .heart, .actor = null } };
    const reaction: c.Record = .{ .reaction = .{ .id = try ReactionId.parse("y"), .target = next_target, .emoji = .heart, .actor = null } };
    var out: [3]c.Event = undefined;
    var bytes: [256]u8 = undefined;
    var ids: d.IdBytes = .{ .buffer = &bytes };

    var state = try c.State.init(t.allocator, 2, 2, 52);
    defer state.deinit();
    _ = try state.observe(sample(scope, .complete, &.{first}), &out, &ids);
    _ = try state.observe(sample(first_scope, .complete, &.{old_reaction}), &out, &ids);
    try t.expectError(error.PendingOutputFull, state.observe(sample(scope, .complete, &.{next}), out[0..1], &ids));
    try expectEvents(&.{}, try state.observe(sample(next_scope, .complete, &.{reaction}), &out, &ids));
    try expectEvents(&.{ c.Event.project(.added, next), c.Event.project(.added, extra), c.Event.project(.removed, first) }, try state.observe(sample(scope, .complete, &.{ next, extra }), &out, &ids));
    try expectEvents(&.{}, try state.observe(sample(next_scope, .complete, &.{}), &out, &ids));
    try expectEvents(&.{}, try state.observe(sample(first_scope, .complete, &.{old_reaction}), &out, &ids));
}
