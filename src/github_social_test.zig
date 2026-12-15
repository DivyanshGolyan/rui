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
const closed = issue ++ "[],\"state\":\"closed\"}";

test "GitHub social direct issue assignment transitions and closure are distinct from repository children" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try parse(web ++ "/issues/7");
    const path = api ++ "/issues/7";
    const initial = try observe(a, resource(path, open), target, "issues", null);
    const added = try observe(a, resource(path, assigned), target, "issues", initial);
    try equal("assigned", added[0].on_change);
    const removed = try observe(a, resource(path, open), target, "issues", added);
    try equal("unassigned", removed[0].on_change);
    const ended = try observe(a, resource(path, closed), target, "issues", removed);
    try expect(ended[0].terminal);
    try equal("closed", ended[0].on_change);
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

test "GitHub social pagination accepts repository aliases only for the named repository" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try parse(web ++ "/pull/7");
    const path = api ++ "/pulls/7/comments?per_page=100&page=";
    const page: Page = .{ .path = path ++ "1", .body = "[" ++ root ++ "]", .link = "<https://api.github.com/repositories/44/pulls/7/comments?per_page=100&page=2>; rel=\"next\"" };
    const last: Page = .{ .path = path ++ "2", .body = "[" ++ reply ++ "]" };
    const valid = Client{ .pages = &.{ page, last, .{ .path = api, .body = "{\"id\":44,\"full_name\":\"A/B\"}" } } };
    const rows = try observe(a, valid, target, "pull_request_review_comment", null);
    try expect(rows.len == 2);
    const other_repo = Client{ .pages = &.{ page, last, .{ .path = api, .body = "{\"id\":45,\"full_name\":\"a/b\"}" } } };
    try std.testing.expectError(error.InvalidLink, observe(a, other_repo, target, "pull_request_review_comment", null));
}
