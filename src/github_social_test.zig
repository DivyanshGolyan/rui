const std = @import("std");
const transport = @import("github_transport.zig");
const observe = @import("github_social.zig").observe;
const parse = @import("github_target.zig").parse;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const web = "https://github.com/a/b";
const api = "/repos/a/b";

const Page = struct { path: Text, body: Text, status: u16 = 200, link: ?Text = null };
const Client = struct {
    pages: []const Page,

    pub fn get(self: Client, arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
        for (self.pages) |page| {
            if (!std.mem.eql(u8, page.path, endpoint.resource)) continue;
            return .{ .status = page.status, .body = try arena.dupe(u8, page.body), .link = if (page.link) |h| try arena.dupe(u8, h) else null };
        }
        return error.UnexpectedResource;
    }

    pub fn graphql(_: Client, _: Allocator, _: transport.GraphqlRequest) !transport.Response {
        return error.UnexpectedResource;
    }
};

fn resource(comptime path: Text, comptime body: Text) Client {
    return .{ .pages = &.{.{ .path = path, .body = body }} };
}

const first = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const second = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const branch_path = api ++ "/git/ref/heads/feat/x";
fn branch(comptime name: Text, comptime sha: Text) Text {
    return "{\"ref\":\"refs/heads/" ++ name ++ "\",\"object\":{\"type\":\"commit\",\"sha\":\"" ++ sha ++ "\"}}";
}

test "GitHub social push preserves before on quiet polls and proves deletion by matching refs" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try parse(web ++ "/tree/feat/x");
    const old = try observe(a, resource(branch_path, branch("feat/x", first)), target, "push", null);
    const next = resource(branch_path, branch("feat/x", second));
    const changed = try observe(a, next, target, "push", old);
    const quiet = try observe(a, next, target, "push", changed);
    try equal(first, quiet[0].payload.object.get("before").?.string);
    try equal(second, quiet[0].payload.object.get("after").?.string);
    try std.testing.expectError(error.InvalidResponse, observe(a, resource(branch_path, branch("feat", first)), target, "push", old));
    const missing: Page = .{ .path = branch_path, .body = "{}", .status = 404 };
    const probe = api ++ "/git/matching-refs/heads/feat/x";
    const denied = Client{ .pages = &.{ missing, .{ .path = probe, .body = "{}", .status = 403 } } };
    try std.testing.expectError(error.AccessDenied, observe(a, denied, target, "push", quiet));
    const gone = Client{ .pages = &.{ missing, .{ .path = probe, .body = "[]" } } };
    const end = (try observe(a, gone, target, "push", quiet))[0];
    try expect(end.terminal and end.payload.object.get("deleted").?.bool);
    try equal(second, end.payload.object.get("before").?.string);
}

const issue =
    \\{"number":7,"html_url":"https://github.com/a/b/issues/7","title":"ticket","body":null,"assignees":
;
const open = issue ++ "[],\"state\":\"open\"}";
const assigned = issue ++ "[{\"login\":\"alice\"}],\"state\":\"open\"}";
const replaced = issue ++ "[{\"login\":\"bob\"}],\"state\":\"open\"}";
const closed = issue ++ "[],\"state\":\"closed\"}";
const renamed_issue =
    \\{"number":7,"html_url":"https://github.com/a/b/issues/7","title":"new","body":null,"state":"open","assignees":
;
const reassigned = renamed_issue ++ "[{\"login\":\"alice\"},{\"login\":\"carol\"}]}";

fn issueRows(a: Allocator, target: @import("github_target.zig").Target, body: Text, previous: ?[]const Observation) ![]const Observation {
    const direct = target.subject == .issue;
    const path = if (direct) api ++ "/issues/7" else api ++ "/issues?state=all&sort=created&direction=desc&per_page=100&page=1";
    const page = if (direct) body else try std.fmt.allocPrint(a, "[{s}]", .{body});
    return observe(a, Client{ .pages = &.{.{ .path = path, .body = page }} }, target, "issues", previous);
}

test "GitHub social issue watches deliver each changed action once and give closure precedence" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const reordered = renamed_issue ++ "[{\"login\":\"carol\"},{\"login\":\"alice\"}]}";
    const steps = [_]struct { body: Text, actions: []const Text }{
        .{ .body = open, .actions = &.{} },
        .{ .body = assigned, .actions = &.{"assigned"} },
        .{ .body = open, .actions = &.{"unassigned"} },
        .{ .body = assigned, .actions = &.{"assigned"} },
        .{ .body = replaced, .actions = &.{ "assigned", "unassigned" } },
        .{ .body = reassigned, .actions = &.{ "assigned", "unassigned", "edited" } },
        .{ .body = reordered, .actions = &.{} },
        .{ .body = reordered, .actions = &.{} },
        .{ .body = replaced, .actions = &.{ "assigned", "unassigned", "edited" } },
        .{ .body = renamed_issue ++ "[{\"login\":\"alice\"},{\"login\":\"bob\"}]}", .actions = &.{ "assigned", "edited" } },
        .{ .body = closed, .actions = &.{"closed"} },
    };
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"only\":[\"issues\"]}", .{});
    for ([_]Text{ web ++ "/issues/7", web }) |url| {
        const target = try parse(url);
        const sub = (try @import("github_selector.zig").parse(a, args, target.kind())).ok;
        var previous: ?[]const Observation = null;
        for (steps) |step| {
            const current = try issueRows(a, target, step.body, previous);
            const changes = try sample.compare(a, sub, previous, current);
            try std.testing.expectEqual(step.actions.len, changes.deliveries.items.len);
            try expect(changes.active == (step.actions.len != 0));
            for (changes.deliveries.items, step.actions) |delivery, action| {
                try equal(action, delivery.payload.object.get("action").?.string);
                const ends = target.subject == .issue and std.mem.eql(u8, action, "closed");
                try expect(if (ends) delivery.end == .target_terminal else delivery.end == null);
            }
            previous = current;
        }
    }
}

test "GitHub social issue selectors see simultaneous changes up to the first end" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const removal =
        \\{"only":[{"event":"issues","match":{"action":"unassigned"}}]}
    ;
    const edit =
        \\{"only":[{"event":"issues","match":{"action":"edited","issue":{"title":"new"}}}]}
    ;
    const stop =
        \\{"only":[{"event":"issues","match":{"action":"edited"}}],
        \\ "exclude":[{"event":"issues","match":{"action":"unassigned"}}],
        \\ "until":[{"event":"issues","match":{"action":"unassigned"}}]}
    ;
    const cases = [_]struct { args: Text, action: Text, ends: bool }{
        .{ .args = removal, .action = "unassigned", .ends = false },
        .{ .args = edit, .action = "edited", .ends = false },
        .{ .args = stop, .action = "unassigned", .ends = true },
    };
    for ([_]Text{ web ++ "/issues/7", web }) |url| {
        const target = try parse(url);
        const before = try issueRows(a, target, replaced, null);
        const after = try issueRows(a, target, reassigned, before);
        for (cases) |case| {
            const args = try std.json.parseFromSliceLeaky(std.json.Value, a, case.args, .{});
            const sub = (try @import("github_selector.zig").parse(a, args, target.kind())).ok;
            const deliveries = (try sample.compare(a, sub, before, after)).deliveries.items;
            try std.testing.expectEqual(1, deliveries.len);
            try equal(case.action, deliveries[0].payload.object.get("action").?.string);
            try expect(if (case.ends) deliveries[0].end == .until_matched else deliveries[0].end == null);
        }
    }
}

test "GitHub social repository issues skip pull requests without ending on a closed child" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const mixed = "[{\"pull_request\":{},\"number\":9,\"state\":\"open\",\"html_url\":\"https://github.com/a/b/pull/9\",\"title\":\"other\",\"body\":null,\"assignees\":[]}," ++ closed ++ "]";
    const list = api ++ "/issues?state=all&sort=created&direction=desc&per_page=100&page=1";
    const children = try observe(a, resource(list, mixed), try parse(web), "issues", null);
    try expect(children.len == 1 and !children[0].terminal);
}

const root =
    \\{"id":10,"html_url":"https://github.com/a/b/pull/7#discussion_r10","user":{"login":"a","type":"User"},"body":"root"}
;
const reply =
    \\{"id":12,"html_url":"https://github.com/a/b/pull/7#discussion_r12","user":{"login":"b","type":"Bot"},"body":"reply","in_reply_to_id":10}
;
const other =
    \\{"id":13,"html_url":"https://github.com/a/b/pull/7#discussion_r13","user":{"login":"a","type":"User"},"body":"other"}
;

test "GitHub social review reply selects its own thread across pages and rejects incomplete removal evidence" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try parse(web ++ "/pull/7#discussion_r12");
    const event = "pull_request_review_comment";
    const path = api ++ "/pulls/7/comments?per_page=100&page=";
    const page: Page = .{ .path = path ++ "1", .body = "[" ++ root ++ "," ++ other ++ "]", .link = "<https://api.github.com" ++ path ++ "2>; rel=\"next\"" };
    const client = Client{ .pages = &.{ page, .{ .path = path ++ "2", .body = "[" ++ reply ++ "]" } } };
    const initial = try observe(a, client, target, event, null);
    try expect(initial.len == 2 and !initial[0].terminal_if_missing and initial[1].terminal_if_missing);
    try equal("reply", initial[1].payload.object.get("comment").?.object.get("body").?.string);
    try std.testing.expectError(error.UnexpectedResource, observe(a, Client{ .pages = &.{page} }, target, event, initial));
    const current = try observe(a, resource(path ++ "1", page.body), target, event, initial);
    try expect(current.len == 1);
    try equal(initial[0].identity, current[0].identity);
    try equal("deleted", initial[1].on_missing);
}

const note =
    \\{"id":8,"html_url":"https://github.com/a/b/issues/7#issuecomment-8","user":{"login":"alice","type":"User"},"body":"hello"}
;

test "GitHub conditional REST social sources follow a renamed repository through 304 replies" {
    const PollPeer = @import("github_subscription.zig").PollPeer;
    const Peer = @import("http").testing.Peer;
    const list = "?state=all&sort=created&direction=desc&per_page=100&page=1";
    const cases = comptime [_]struct { Text, Text, Text, Text }{
        .{ "/issues/7", "issues", "/repositories/44/issues/7", open },
        .{ "", "issues", api ++ "/issues" ++ list, "[" ++ open ++ "]" },
        .{ "", "pull_request", api ++ "/pulls" ++ list, "[" ++ pullChild("7", first, "false", "open") ++ "]" },
        .{ "/issues/7", "issue_comment", api ++ "/issues/7/comments?per_page=100&page=1", "[" ++ note ++ "]" },
        .{ "/issues/7#issuecomment-8", "issue_comment", api ++ "/issues/comments/8", note },
        .{ "/pull/7", "pull_request_review_comment", api ++ "/pulls/7/comments?per_page=100&page=1", "[" ++ root ++ "]" },
        .{ "/issues/7", "reaction", api ++ "/issues/7/reactions?per_page=100&page=1", "[{\"id\":4,\"user\":{\"login\":\"b\"},\"content\":\"heart\"}]" },
    };
    try PollPeer.exercise(struct {
        pub fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const path = stream.path.items;
            if (std.mem.cutPrefix(u8, path, "/repos/old/name")) |suffix| {
                var buf: [256]u8 = undefined;
                const moved = std.fmt.bufPrint(&buf, "{s}{s}", .{ if (std.mem.eql(u8, suffix, "/issues/7")) "/repositories/44" else api, suffix }) catch unreachable;
                return peer.respondHeaders(stream, 301, "", &.{.{ .name = "location", .value = moved }});
            }
            if (std.mem.eql(u8, stream.if_none_match.items, "\"saved\"")) return peer.respond(stream, 304, "");
            if (stream.index < 2 * (cases.len + 1)) for (cases) |case| {
                if (std.mem.eql(u8, path, case[2])) return peer.respondHeaders(stream, 200, case[3], &.{.{ .name = "etag", .value = "\"saved\"" }});
            };
            peer.respond(stream, 400, "");
        }

        pub fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            const a = self.client.memory;
            for (0..2) |_| {
                defer self.client.endPoll();
                inline for (cases) |case| {
                    const rows = try observe(a, self.client, try parse("https://github.com/old/name" ++ case[0]), case[1], null);
                    try expect(rows.len == 1);
                    try expect(std.mem.indexOf(u8, try std.json.Stringify.valueAlloc(a, rows[0].payload, .{}), web ++ "/") != null);
                }
            }
        }
    }, 4 * (cases.len + 1), null);
}

test "GitHub social reaction belongs to the exact anchored comment and has removal behavior" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const client = Client{ .pages = &.{
        .{ .path = api ++ "/issues/comments/8", .body = note },
        .{ .path = api ++ "/issues/comments/8/reactions?per_page=100&page=1", .body = "[{\"id\":4,\"user\":{\"login\":\"b\"},\"content\":\"heart\"}]" },
    } };
    const target = try parse(web ++ "/issues/7#issuecomment-8");
    const items = try observe(a, client, target, "reaction", null);
    try equal("deleted", items[0].on_missing);
    try equal("heart", items[0].payload.object.get("reaction").?.object.get("content").?.string);
    try std.testing.expectError(error.InvalidResponse, observe(a, client, try parse(web ++ "/issues/9#issuecomment-8"), "reaction", null));
}

test "GitHub social anchored issue comment deletion needs a complete parent list" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try parse(web ++ "/issues/7#issuecomment-8");
    const direct = api ++ "/issues/comments/8";
    const event = "issue_comment";
    const initial = try observe(a, resource(direct, note), target, event, null);
    try expect(initial[0].terminal_if_missing);
    try equal("edited", initial[0].on_change);
    const missing: Page = .{ .path = direct, .body = "{}", .status = 404 };
    const list = api ++ "/issues/7/comments?per_page=100&page=1";
    const denied = Client{ .pages = &.{ missing, .{ .path = list, .body = "{}", .status = 404 } } };
    try std.testing.expectError(error.AccessDenied, observe(a, denied, target, event, initial));
    const gone = Client{ .pages = &.{ missing, .{ .path = list, .body = "[]" } } };
    try expect((try observe(a, gone, target, event, initial)).len == 0);
}

fn child(comptime n: Text) Text {
    return "{\"number\":" ++ n ++ ",\"html_url\":\"https://github.com/a/b/issues/" ++ n ++ "\",\"title\":\"ticket\",\"state\":\"open\",\"body\":null,\"assignees\":[]}";
}

test "GitHub social repository page shifts never open older children after a checkpoint or an empty poll" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"until":[{"event":"issues","match":{"action":"opened"}}]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    const path = api ++ "/issues?state=all&sort=created&direction=desc&per_page=100&page=";
    const next = "<https://api.github.com" ++ path ++ "2>; rel=\"next\"";
    const mixed =
        \\{"number":9,"pull_request":{},"state":"open","body":null,"assignees":[],"title":"PR","html_url":"https://github.com/a/b/pull/9"}
    ;
    const initial = Client{ .pages = &.{.{ .path = path ++ "1", .body = "[" ++ (comptime child("8")) ++ "," ++ open ++ "]", .link = next }} };
    const baseline = try observe(a, initial, target, "issues", null);
    const shifted = resource(path ++ "1", "[" ++ open ++ "," ++ (comptime child("6")) ++ "]");
    const moved = try observe(a, shifted, target, "issues", baseline);
    try expect(!(try sample.compare(a, sub, baseline, moved)).active);
    const empty = try observe(a, resource(path ++ "1", "[]"), target, "issues", moved);
    try expect(!(try sample.compare(a, sub, moved, empty)).active);
    const bytes = try std.json.Stringify.valueAlloc(a, empty, .{});
    const restored = try std.json.parseFromSliceLeaky([]const sample.Observation, a, bytes, .{});
    const older = try observe(a, shifted, target, "issues", restored);
    try expect(!(try sample.compare(a, sub, restored, older)).active);
    const fresh = Client{ .pages = &.{
        .{ .path = path ++ "1", .body = "[" ++ (comptime child("10")) ++ "," ++ mixed ++ "]", .link = next },
        .{ .path = path ++ "2", .body = "[" ++ open ++ "]" },
    } };
    const current = try observe(a, fresh, target, "issues", older);
    const changes = try sample.compare(a, sub, older, current);
    try expect(changes.deliveries.items.len == 1);
    const opened = changes.deliveries.items[0];
    try expect(opened.end == .until_matched);
    try expect(opened.payload.object.get("issue").?.object.get("number").?.integer == 10);
    const initially_empty = try observe(a, resource(path ++ "1", "[]"), target, "issues", null);
    const first_child = try observe(a, resource(path ++ "1", "[" ++ open ++ "]"), target, "issues", initially_empty);
    try expect((try sample.compare(a, sub, initially_empty, first_child)).deliveries.items.len == 1);
}

fn pullChild(comptime n: Text, comptime sha: Text, comptime draft: Text, comptime state: Text) Text {
    return "{\"number\":" ++ n ++ ",\"html_url\":\"https://github.com/a/b/pull/" ++ n ++ "\",\"title\":\"pr\",\"draft\":" ++ draft ++ ",\"state\":\"" ++ state ++ "\",\"merged_at\":null,\"head\":{\"sha\":\"" ++ sha ++ "\"}}";
}

test "GitHub social repository follows tracked issues and PRs onto later pages without replay" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"only":["issues","pull_request"]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    inline for (.{ false, true }) |pr| {
        const event = if (pr) "pull_request" else "issues";
        const path = api ++ (if (pr) "/pulls" else "/issues") ++ "?state=all&sort=created&direction=desc&per_page=100&page=";
        const seven = comptime if (pr) pullChild("7", first, "false", "open") else open;
        const eight = comptime if (pr) pullChild("8", first, "false", "open") else child("8");
        const nine = comptime if (pr) pullChild("9", first, "true", "open") else child("9");
        const ended = comptime if (pr) pullChild("7", first, "false", "closed") else closed;
        const initial = try observe(a, resource(path ++ "1", "[" ++ eight ++ "," ++ seven ++ "]"), target, event, null);
        const front: Page = .{ .path = path ++ "1", .body = "[" ++ nine ++ "," ++ eight ++ "]", .link = "<https://api.github.com" ++ path ++ "2>; rel=\"next\"" };
        try std.testing.expectError(error.UnexpectedResource, observe(a, Client{ .pages = &.{front} }, target, event, initial));
        const client = Client{ .pages = &.{ front, .{ .path = path ++ "2", .body = "[" ++ ended ++ "]" } } };
        const grown = try observe(a, client, target, event, initial);
        const changes = (try sample.compare(a, sub, initial, grown)).deliveries.items;
        try expect(changes.len == 2);
        try equal("opened", changes[0].payload.object.get("action").?.string);
        try equal("closed", changes[1].payload.object.get("action").?.string);
        try expect(changes[1].end == null);
        const repeat = try observe(a, client, target, event, grown);
        try expect(!(try sample.compare(a, sub, grown, repeat)).active);
    }
}

test "GitHub social repository classifies simultaneous PR transitions separately and scopes by number" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"only":["pull_request"],"until":[{"event":"pull_request","match":{"action":"ready_for_review"}}]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    const path = api ++ "/pulls?state=all&sort=created&direction=desc&per_page=100&page=1";
    const original = resource(path, "[" ++ (comptime pullChild("8", first, "false", "open")) ++ "," ++ (comptime pullChild("7", first, "false", "open")) ++ "]");
    const changed = resource(path, "[" ++ (comptime pullChild("8", second, "true", "open")) ++ "," ++ (comptime pullChild("7", second, "false", "open")) ++ "]");
    const event = "pull_request";
    const initial = try observe(a, original, target, event, null);
    const next = try observe(a, changed, target, event, initial);
    const updates = (try sample.compare(a, sub, initial, next)).deliveries.items;
    try expect(updates.len == 3);
    try equal("synchronize", updates[0].payload.object.get("action").?.string);
    try equal("converted_to_draft", updates[1].payload.object.get("action").?.string);
    try equal("synchronize", updates[2].payload.object.get("action").?.string);
    const repeat = try observe(a, changed, target, event, next);
    try expect(!(try sample.compare(a, sub, next, repeat)).active);
    const ready = resource(path, "[" ++ (comptime pullChild("8", second, "false", "open")) ++ "," ++ (comptime pullChild("7", second, "false", "open")) ++ "]");
    const current = try observe(a, ready, target, event, repeat);
    const delivered = (try sample.compare(a, sub, repeat, current)).deliveries.items;
    try expect(delivered.len == 1 and delivered[0].end == .until_matched);
    try equal("ready_for_review", delivered[0].payload.object.get("action").?.string);
}

test "GitHub social repository assignments use the previous issue with the same number" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"only":[{"event":"issues","match":{"action":"assigned"}}],"until":[{"event":"issues","match":{"action":"unassigned"}}]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    const path = api ++ "/issues?state=all&sort=created&direction=desc&per_page=100&page=1";
    const prefix = "[" ++ (comptime child("8")) ++ ",";
    const before = resource(path, prefix ++ open ++ "]");
    const after = resource(path, prefix ++ assigned ++ "]");
    const baseline = try observe(a, before, target, "issues", null);
    const added = try observe(a, after, target, "issues", baseline);
    const assignments = (try sample.compare(a, sub, baseline, added)).deliveries.items;
    try expect(assignments.len == 1 and assignments[0].end == null);
    try equal("assigned", assignments[0].payload.object.get("action").?.string);
    const removed = try observe(a, before, target, "issues", added);
    const removals = (try sample.compare(a, sub, added, removed)).deliveries.items;
    try expect(removals.len == 1 and removals[0].end == .until_matched);
    try equal("unassigned", removals[0].payload.object.get("action").?.string);
}

test "GitHub social repository edits of closed children cannot satisfy a future closure" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"only":["issues","pull_request"],"until":[{"event":"issues","match":{"action":"closed"}},{"event":"pull_request","match":{"action":"closed"}}]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    inline for (.{ false, true }) |pr| {
        const event = if (pr) "pull_request" else "issues";
        const path = api ++ (if (pr) "/pulls" else "/issues") ++ "?state=all&sort=created&direction=desc&per_page=100&page=1";
        const active = comptime if (pr) pullChild("7", first, "false", "open") else open;
        const ended = comptime if (pr) pullChild("7", first, "false", "closed") else closed;
        const before = try observe(a, resource(path, "[" ++ active ++ "]"), target, event, null);
        const baseline = try observe(a, resource(path, "[" ++ ended ++ "]"), target, event, before);
        const closure = (try sample.compare(a, sub, before, baseline)).deliveries.items;
        try expect(closure.len == 1 and closure[0].end == .until_matched);
        const renamed = try std.mem.replaceOwned(u8, a, "[" ++ ended ++ "]", "\"title\":\"", "\"title\":\"new ");
        const edited = try observe(a, Client{ .pages = &.{.{ .path = path, .body = renamed }} }, target, event, baseline);
        const changes = (try sample.compare(a, sub, baseline, edited)).deliveries.items;
        try expect(changes.len == 1 and changes[0].end == null);
        try equal("edited", changes[0].payload.object.get("action").?.string);
    }
}

test "GitHub social repository PR description edits satisfy until once" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"until":[{"event":"pull_request","match":{"action":"edited"}}]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    const path = api ++ "/pulls?state=all&sort=created&direction=desc&per_page=100&page=1";
    const row = comptime pullChild("7", first, "false", "open");
    const event = "pull_request";
    const prefix: [4096]u8 = @splat('a');
    const original = resource(path, "[{\"body\":\"" ++ prefix ++ "original\"," ++ row[1..] ++ "]");
    const revised = resource(path, "[{\"body\":\"" ++ prefix ++ "revised\"," ++ row[1..] ++ "]");
    const baseline = try observe(a, original, target, event, null);
    const updated = try observe(a, revised, target, event, baseline);
    const changes = (try sample.compare(a, sub, baseline, updated)).deliveries.items;
    try expect(changes.len == 1 and changes[0].end == .until_matched);
    try equal("edited", changes[0].payload.object.get("action").?.string);
    const encoded = try @import("github_delivery.zig").encode(a, changes[0], 8192);
    const delivered = try std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{});
    try expect(delivered.object.get("truncated").?.bool);
    try equal(&prefix, delivered.object.get("pull_request").?.object.get("body").?.string);
    try equal(prefix ++ "revised", changes[0].payload.object.get("pull_request").?.object.get("body").?.string);
    const quiet = try observe(a, revised, target, event, updated);
    try expect(!(try sample.compare(a, sub, updated, quiet)).active);
    const cleared = resource(path, "[{\"body\":null," ++ row[1..] ++ "]");
    const empty = try observe(a, cleared, target, event, quiet);
    const removed = (try sample.compare(a, sub, quiet, empty)).deliveries.items;
    try expect(removed.len == 1 and removed[0].end == .until_matched);
    try expect(removed[0].payload.object.get("pull_request").?.object.get("body").? == .null);
}

test "GitHub social repository PR metadata tracks membership without ordering or replay" {
    const sample = @import("github_sample.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"until":[{"event":"pull_request","match":{"action":"edited"}}]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .repository)).ok;
    const target = try parse(web);
    const path = api ++ "/pulls?state=all&sort=created&direction=desc&per_page=100&page=1";
    const row = comptime pullChild("7", first, "false", "open");
    const event = "pull_request";
    inline for (.{ "labels", "assignees", "requested_reviewers", "requested_teams" }) |key| {
        const start = "[{\"" ++ key ++ "\":[";
        const end = "]," ++ row[1..] ++ "]";
        const original = resource(path, start ++ "{\"id\":1},{\"id\":2}" ++ end);
        const reordered = resource(path, start ++ "{\"id\":2},{\"id\":1}" ++ end);
        const revised = resource(path, start ++ "{\"id\":3},{\"id\":1}" ++ end);
        const baseline = try observe(a, original, target, event, null);
        const same = try observe(a, reordered, target, event, baseline);
        try expect(!(try sample.compare(a, sub, baseline, same)).active);
        const updated = try observe(a, revised, target, event, same);
        const changes = (try sample.compare(a, sub, same, updated)).deliveries.items;
        try expect(changes.len == 1 and changes[0].end == .until_matched);
        try equal("edited", changes[0].payload.object.get("action").?.string);
        const ids = changes[0].payload.object.get("pull_request").?.object.get(key).?.array.items;
        try expect(ids.len == 2 and ids[0].integer == 1 and ids[1].integer == 3);
        const quiet = try observe(a, revised, target, event, updated);
        try expect(!(try sample.compare(a, sub, updated, quiet)).active);
    }
}

const streamComments = @import("github_social.zig").streamComments;
const Observation = @import("github_sample.zig").Observation;

const LargeComments = struct {
    seen: usize = 0,
    issued: usize = 0,
    edited: bool = false,
    const body: Text = &@as([16 * 1024]u8, @splat('x'));

    pub fn get(self: *LargeComments, arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
        var path: [100]u8 = undefined;
        try equal(try std.fmt.bufPrint(&path, api ++ "/issues/7/comments?per_page=100&page={d}", .{self.issued / 100 + 1}), endpoint.resource);
        const bytes = try arena.alloc(u8, 100 * (body.len + 200));
        bytes[0] = '[';
        var used: usize = 1;
        for (1..101) |i| {
            const id = self.issued + i;
            const row = try std.fmt.bufPrint(bytes[used..],
                \\{{"id":{d},"html_url":"https://github.com/a/b/issues/7#issuecomment-{d}","user":{{"login":"a","type":"User"}},"body":"{s}"}},
            , .{ id, id, body });
            if (self.edited and id == 900) row[row.len - 4] = 'y';
            used += row.len;
        }
        self.issued += 100;
        bytes[used - 1] = ']';
        @memset(bytes[used..], ' ');
        const next = "<https://api.github.com" ++ api ++ "/issues/7/comments?per_page=100&page={d}>; rel=\"next\"";
        return .{ .status = 200, .body = bytes, .link = if (self.issued == 900) null else try std.fmt.allocPrint(arena, next, .{self.issued / 100 + 1}) };
    }

    pub fn append(self: *LargeComments, item: Observation) !void {
        self.seen += 1;
        var identity: [40]u8 = undefined;
        try equal(try std.fmt.bufPrint(&identity, "issue_comment/{d}", .{self.seen}), item.identity);
        try equal(body, item.comparison.?.string);
        try equal(body, item.payload.object.get("comment").?.object.get("body").?.string);
    }
};

test "GitHub social streams 900 comments of 16 KiB within a fixed buffer" {
    const bytes = try std.testing.allocator.alloc(u8, 12 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var fixed: std.heap.FixedBufferAllocator = .init(bytes);
    var comments: LargeComments = .{};
    try streamComments(fixed.allocator(), &comments, try parse(web ++ "/issues/7"), "issue_comment", null, &comments);
    try expect(comments.seen == 900);
}

test "GitHub social streams review replies only for unanchored targets" {
    const Sink = struct {
        seen: bool = false,
        pub fn append(self: *@This(), item: Observation) !void {
            try equal("pull_request_review_comment/12", item.identity);
            try expect(!item.terminal_if_missing);
            self.seen = true;
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const client = resource(api ++ "/pulls/7/comments?per_page=100&page=1", "[" ++ reply ++ "]");
    const event = "pull_request_review_comment";
    var sink: Sink = .{};
    try std.testing.expectError(error.UnsupportedTarget, streamComments(storage.allocator(), client, try parse(web ++ "/pull/7#discussion_r12"), event, null, &sink));
    try streamComments(storage.allocator(), client, try parse(web ++ "/pull/7"), event, null, &sink);
    try expect(sink.seen);
}

test "GitHub social keeps two large watches in scratch while their publications wait" {
    const scratch = @import("github_watch_file.zig");
    const backing = @import("github_checkpoint.zig");
    const staged = @import("github_comment_stream.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(0);
    const budget = @import("ScratchBudget.zig"){ .used = &usage, .limit = 72 * 1024 * 1024 };
    const bytes = try std.testing.allocator.alloc(u8, 14 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    {
        var left = try scratch.Pool.open(std.testing.io, tmp.dir, 12, budget);
        defer left.deinit();
        var right = try scratch.Pool.open(std.testing.io, tmp.dir, 13, budget);
        defer right.deinit();
        var journals = [_]backing.Storage{ backing.Storage.init(&left), backing.Storage.init(&right) };
        var batches: [2]staged.Batch = undefined;
        for ([_]bool{ false, true }) |edited| {
            for (&journals, [_]*scratch.Pool{ &left, &right }, &batches) |*journal, pool, *batch| {
                var fixed = std.heap.FixedBufferAllocator.init(bytes);
                const arena = fixed.allocator();
                var comments: LargeComments = .{ .edited = edited };
                const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"only\":[\"issue_comment\"]}", .{});
                const sub = (try @import("github_selector.zig").parse(arena, args, .issue)).ok;
                try journal.begin(0);
                var sink = try staged.Sink.init(arena, sub, journal, 0, edited, pool.file(.events));
                try streamComments(arena, &comments, try parse(web ++ "/issues/7"), "issue_comment", null, &sink);
                batch.* = try sink.finish();
                try journal.commit(0);
                try expect(batch.active == edited);
            }
        }
        @memset(bytes, 0);
        var buffer: [8192]u8 = undefined;
        for (&batches) |*batch| {
            const event = (try batch.next(&buffer)) orelse return error.MissingEdit;
            try expect(std.mem.indexOf(u8, event.bytes, "\"edited\"") != null);
            try expect(std.mem.indexOf(u8, event.bytes, "\"truncated\":true") != null);
            try expect(try batch.next(&buffer) == null);
        }
        try expect(usage.load(.acquire) >= 2 * 900 * LargeComments.body.len);
    }
    try expect(usage.load(.acquire) == 0);
}
