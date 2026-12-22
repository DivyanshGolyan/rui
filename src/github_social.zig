const std = @import("std");
const transport = @import("github_transport.zig");
const Repository = @import("github_pages.zig").Repository;
const Pages = @import("github_pages.zig").Pages;
const decode = @import("github_pages.zig").decode;
const Target = @import("github_target.zig").Target;
const Observation = @import("github_sample.zig").Observation;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const invalid = error.InvalidResponse;
const fmt = std.fmt.allocPrint;

fn eql(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn payload(arena: Allocator, data: anytype) !Value {
    const bytes = try std.json.Stringify.valueAlloc(arena, data, .{ .emit_null_optional_fields = false });
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
}

fn single(arena: Allocator, observation: Observation) ![]const Observation {
    const result = try arena.alloc(Observation, 1);
    result[0] = observation;
    return result;
}

const Source = struct {
    arena: Allocator,
    target: Target,
    event: Text,
    previous: ?[]const Observation,
    repo: *Repository,

    fn init(arena: Allocator, target: Target, event: Text, previous: ?[]const Observation) !Source {
        const repo = try arena.create(Repository);
        repo.* = .{ .web = .{}, .base = try fmt(arena, "/repos/{s}/{s}", .{ target.owner, target.repo }) };
        return .{
            .arena = arena,
            .target = target,
            .event = event,
            .previous = previous,
            .repo = repo,
        };
    }

    fn read(self: Source, client: anytype, comptime suffix: Text, args: anytype) !transport.Response {
        const path = try fmt(self.arena, "{s}" ++ suffix, .{self.repo.base} ++ args);
        return self.repo.read(self.arena, client, path);
    }

    fn list(self: Source, arena: Allocator, path: Text) Pages {
        return .{ .arena = arena, .path = path, .repository = self.repo };
    }

    fn branch(self: Source, client: anytype, name: Text) ![]const Observation {
        const arena = self.arena;
        const ref = try fmt(arena, "refs/heads/{s}", .{name});
        var reply = try self.read(client, "/git/ref/heads/{s}", .{name});
        defer reply.deinit(arena);
        const old = if (self.previous != null and self.previous.?.len != 0) self.previous.?[0].payload.object else null;
        const deleted = reply.status == 404 and old != null;
        const after: Text = if (deleted) blk: {
            var check = try self.read(client, "/git/matching-refs/heads/{s}", .{name});
            defer check.deinit(arena);
            const matches = try decode([]const struct { ref: Text }, arena, check);
            if (check.link != null) return invalid;
            for (matches) |entry| if (!std.mem.startsWith(u8, entry.ref, ref) or eql(entry.ref, ref)) return invalid;
            break :blk &@as([40]u8, @splat('0'));
        } else blk: {
            const item = try decode(struct { ref: Text, object: struct { type: Text, sha: Text } }, arena, reply);
            if (!eql(item.ref, ref) or !eql(item.object.type, "commit") or item.object.sha.len != 40) return invalid;
            for (item.object.sha) |c| if (!std.ascii.isHex(c)) return invalid;
            break :blk item.object.sha;
        };
        const last = if (old) |obj| obj.get("after").?.string else after;
        const before = if (old != null and eql(last, after)) old.?.get("before").?.string else last;
        const url = try fmt(arena, "{s}/tree/{s}", .{ self.repo.web.?.slice(), name });
        return single(arena, .{ .identity = ref, .terminal = deleted, .payload = try payload(arena, .{ .event = self.event, .ref = ref, .before = before, .after = after, .deleted = deleted, .html_url = url }) });
    }

    fn parentUrl(self: Source, number: u64, is_pr: bool) !Text {
        return fmt(self.arena, "{s}/{s}/{d}", .{ self.repo.web.?.slice(), if (is_pr) "pull" else "issues", number });
    }

    fn issue(self: Source, client: anytype, number: u64) ![]const Observation {
        var reply = try self.read(client, "/issues/{d}", .{number});
        defer reply.deinit(self.arena);
        const item = try decode(Issue, self.arena, reply);
        if (item.number != number or item.pull_request != null or !std.ascii.eqlIgnoreCase(item.html_url, try self.parentUrl(number, false))) return invalid;
        const prior = self.previous orelse &.{};
        return single(self.arena, try self.issueItem(item, if (prior.len == 0) null else prior[0]));
    }

    fn issueItem(self: Source, item: Issue, previous: ?Observation) !Observation {
        const closed = eql(item.state, "closed");
        if (item.number == 0 or (!closed and !eql(item.state, "open"))) return invalid;
        std.mem.sort(Assignee, item.assignees, {}, Assignee.less);
        const action: Text = if (closed) "closed" else "opened";
        const change: Text = if (closing(previous, closed)) "closed" else if (previous) |old| assignment(old, item.assignees) else "edited";
        return .{
            .identity = try fmt(self.arena, "issues/{d}", .{item.number}),
            .payload = try payload(self.arena, .{ .event = self.event, .action = action, .issue = item }),
            .on_change = change,
            .terminal = self.target.subject == .issue and closed,
        };
    }
};

const Assignee = struct {
    login: Text,

    fn less(_: void, a: Assignee, b: Assignee) bool {
        return std.mem.lessThan(u8, a.login, b.login);
    }
};

const Issue = struct {
    number: u64,
    state: Text,
    title: Text,
    body: ?Text,
    html_url: Text,
    assignees: []Assignee,
    pull_request: ?struct {} = null,
};

fn closing(previous: ?Observation, closed: bool) bool {
    return closed and (previous == null or eql(previous.?.payload.object.get("action").?.string, "opened"));
}

fn assignment(previous: Observation, current: []const Assignee) Text {
    const old = previous.payload.object.get("issue").?.object.get("assignees").?.array.items;
    for (current) |person| {
        for (old) |other| {
            if (eql(person.login, other.object.get("login").?.string)) break;
        } else return "assigned";
    }
    return if (old.len > current.len) "unassigned" else "edited";
}

const Pull = struct {
    number: u64,
    html_url: Text,
    title: Text,
    body: ?Text = null,
    draft: bool,
    state: Text,
    merged_at: ?Text,
    head: struct { sha: Text },
};

fn repository(source: Source, client: anytype, comptime T: type) ![]const Observation {
    const arena = source.arena;
    const path = try fmt(arena, "{s}/{s}?state=all&sort=created&direction=desc", .{ source.repo.base, if (T == Pull) "pulls" else "issues" });
    var pages = source.list(arena, path);
    var result: std.ArrayList(Observation) = .empty;
    var known: std.AutoHashMapUnmanaged(u64, Observation) = .empty;
    var oldest: u64 = std.math.maxInt(u64);
    var newest: u64 = 0;
    var checkpoint: ?Observation = null;
    for (source.previous orelse &.{}) |old| {
        const entity = old.payload.object.get(if (T == Pull) "pull_request" else "issue").?;
        const number: u64 = @intCast(entity.object.get("number").?.integer);
        if (known.contains(number)) continue;
        try known.put(arena, number, old);
        oldest = @min(oldest, number);
        if (number > newest) {
            newest = number;
            checkpoint = old;
        }
    }
    while (try pages.next(if (T == Pull) Value else T, client)) |rows| {
        var reached_oldest = false;
        for (rows) |raw| {
            const row = if (T == Pull) std.json.parseFromValueLeaky(Pull, arena, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return invalid,
            } else raw;
            if (T == Issue and row.pull_request != null) continue;
            if (row.number == 0 or !std.ascii.eqlIgnoreCase(row.html_url, try source.parentUrl(row.number, T == Pull))) return invalid;
            if (newest != 0 and row.number <= oldest) reached_oldest = true;
            const previous = known.get(row.number);
            if (row.number <= newest and previous == null) continue;
            if (row.number >= newest) checkpoint = null;
            if (T == Issue) {
                try result.append(arena, try source.issueItem(row, previous));
            } else {
                try pullItems(source, &result, raw, row, previous);
            }
        }
        if (reached_oldest or (source.previous == null and result.items.len > 0)) break;
    }
    if (checkpoint) |old| try result.append(arena, old);
    return result.items;
}

fn pullItems(source: Source, result: *std.ArrayList(Observation), raw: Value, pull: Pull, previous: ?Observation) !void {
    const closed = eql(pull.state, "closed");
    if (!closed and !eql(pull.state, "open")) return invalid;
    const action: Text = if (closed) "closed" else "opened";
    const arena = source.arena;
    const data = try payload(arena, .{ .event = source.event, .action = action, .pull_request = .{
        .number = pull.number,
        .html_url = pull.html_url,
        .merged = pull.merged_at != null,
        .draft = pull.draft,
        .head = pull.head,
    } });
    const item = data.object.getPtr("pull_request").?;
    var metadata = try @import("github_pull.zig").addMetadata(arena, raw, item);
    try metadata.object.put(arena, "state", .{ .string = pull.state });
    try result.append(arena, .{
        .identity = try fmt(arena, "pull_request/{d}", .{pull.number}),
        .on_change = if (closing(previous, closed)) "closed" else "edited",
        .comparison = metadata,
        .payload = data,
    });
    if (!closed and previous != null) {
        const old = previous.?.payload.object.get("pull_request").?;
        try @import("github_pull.zig").headAndDraft(arena, result, item.*, old);
    }
}

const Actor = struct { login: Text, type: Text };
const Comment = struct {
    id: u64,
    html_url: Text,
    body: Text,
    user: Actor,
    in_reply_to_id: ?u64 = null,

    fn root(self: Comment) u64 {
        return self.in_reply_to_id orelse self.id;
    }
};
const Reaction = struct { id: u64, user: struct { login: Text }, content: Text };

const Discussion = struct {
    source: Source,
    number: u64,
    is_pr: bool,
    review: bool,
    anchor: ?u64 = null,

    fn route(self: Discussion) Text {
        return if (self.review) "pulls" else "issues";
    }

    fn verify(self: Discussion, item: Comment) !void {
        const parent = try self.source.parentUrl(self.number, self.is_pr);
        const anchor: Text = if (self.review) "discussion_r" else "issuecomment-";
        const url = try fmt(self.source.arena, "{s}#{s}{d}", .{ parent, anchor, item.id });
        if (item.id == 0 or item.root() == 0 or !std.ascii.eqlIgnoreCase(item.html_url, url)) return invalid;
    }

    fn anchored(self: Discussion, client: anytype, probe_missing: bool) !?Comment {
        var reply = try self.source.read(client, "/{s}/comments/{d}", .{ self.route(), self.anchor.? });
        defer reply.deinit(self.source.arena);
        if (probe_missing and reply.status == 404) return null;
        const item = try decode(Comment, self.source.arena, reply);
        if (item.id != self.anchor.?) return invalid;
        try self.verify(item);
        return item;
    }

    fn reactionUrl(self: Discussion, client: anytype) !Text {
        if (self.anchor != null) return (try self.anchored(client, false)).?.html_url;
        var reply = try self.source.read(client, "/issues/{d}", .{self.number});
        defer reply.deinit(self.source.arena);
        const parent = try decode(struct { number: u64, html_url: Text }, self.source.arena, reply);
        if (parent.number != self.number or !std.ascii.eqlIgnoreCase(parent.html_url, try self.source.parentUrl(self.number, self.is_pr))) return invalid;
        return parent.html_url;
    }

    fn reactions(self: Discussion, client: anytype) ![]const Observation {
        const arena = self.source.arena;
        const url = try self.reactionUrl(client);
        const path = if (self.anchor) |id| try fmt(arena, "{s}/{s}/comments/{d}/reactions", .{ self.source.repo.base, self.route(), id }) else try fmt(arena, "{s}/issues/{d}/reactions", .{ self.source.repo.base, self.number });
        var pages = self.source.list(arena, path);
        var result: std.ArrayList(Observation) = .empty;
        while (try pages.next(Reaction, client)) |rows| {
            for (rows) |row| {
                if (row.id == 0) return invalid;
                try result.append(arena, .{
                    .identity = try fmt(arena, "reaction/{d}", .{row.id}),
                    .on_missing = "deleted",
                    .comparison = .{ .string = row.content },
                    .payload = try payload(arena, .{ .event = self.source.event, .action = "created", .reaction = row, .html_url = url }),
                });
            }
        }
        return result.items;
    }

    fn commentItem(self: Discussion, item: Comment) !Observation {
        const arena = self.source.arena;
        return .{
            .identity = try fmt(arena, "{s}/{d}", .{ self.source.event, item.id }),
            .payload = try payload(arena, .{ .event = self.source.event, .action = "created", .comment = item }),
            .comparison = .{ .string = item.body },
            .on_change = "edited",
            .on_missing = "deleted",
            .terminal_if_missing = item.id == self.anchor,
        };
    }

    fn commentPages(self: Discussion, arena: Allocator) !Pages {
        const path = try fmt(self.source.arena, "{s}/{s}/{d}/comments", .{ self.source.repo.base, self.route(), self.number });
        return self.source.list(arena, path);
    }

    fn comments(self: Discussion, client: anytype) ![]const Observation {
        const arena = self.source.arena;
        if (!self.review and self.anchor != null) {
            if (try self.anchored(client, self.source.previous != null)) |item| return single(arena, try self.commentItem(item));
        }
        var pages = try self.commentPages(arena);
        var items: std.ArrayList(Comment) = .empty;
        var root: ?u64 = null;
        while (try pages.next(Comment, client)) |rows| {
            for (rows) |item| {
                try self.verify(item);
                if (self.anchor == item.id) root = if (self.review) item.root() else item.id;
                try items.append(arena, item);
            }
        }
        if (self.anchor != null and root == null) {
            for (self.source.previous orelse &.{}) |old| {
                if (!old.terminal_if_missing) continue;
                const comment = old.payload.object.get("comment").?.object;
                root = if (comment.get("in_reply_to_id")) |id| @intCast(id.integer) else self.anchor;
                break;
            } else return error.AccessDenied;
        }
        var result: std.ArrayList(Observation) = .empty;
        for (items.items) |item| {
            if (root != null and (if (self.review) item.root() else item.id) != root) continue;
            try result.append(arena, try self.commentItem(item));
        }
        return result.items;
    }
};

fn parentDiscussion(source: Source) !Discussion {
    const number = switch (source.target.subject) {
        .issue, .pull_request => |n| n,
        else => return error.UnsupportedTarget,
    };
    return .{ .source = source, .number = number, .is_pr = source.target.subject == .pull_request, .review = eql(source.event, "pull_request_review_comment") };
}

pub fn streamComments(arena: Allocator, client: anytype, target: Target, event: Text, previous: ?[]const Observation, sink: anytype) !void {
    var discussion = try parentDiscussion(try Source.init(arena, target, event, previous));
    if (!eql(event, "issue_comment") and !(discussion.is_pr and discussion.review)) return error.UnsupportedTarget;
    var page = std.heap.ArenaAllocator.init(arena);
    defer page.deinit();
    var pages = try discussion.commentPages(page.allocator());
    var row = std.heap.ArenaAllocator.init(arena);
    defer row.deinit();
    discussion.source.arena = row.allocator();
    while (try pages.next(Comment, client)) |rows| {
        defer _ = page.reset(.retain_capacity);
        for (rows) |item| {
            defer _ = row.reset(.retain_capacity);
            try discussion.verify(item);
            try sink.append(try discussion.commentItem(item));
        }
    }
}

pub fn observe(arena: Allocator, client: anytype, target: Target, event: Text, previous: ?[]const Observation) ![]const Observation {
    const source = try Source.init(arena, target, event, previous);
    if (target.subject == .issue and eql(event, "issues")) return source.issue(client, target.subject.issue);
    const discussion: Discussion = switch (target.subject) {
        .branch => |name| return source.branch(client, name),
        .repository => return if (eql(event, "issues")) repository(source, client, Issue) else repository(source, client, Pull),
        .issue, .pull_request => try parentDiscussion(source),
        .comment => |c| .{ .source = source, .number = c.number, .is_pr = c.is_pr, .review = false, .anchor = c.id },
        .review_comment => |c| .{ .source = source, .number = c.number, .is_pr = true, .review = true, .anchor = c.id },
        else => return error.UnsupportedTarget,
    };
    if (eql(event, "reaction")) return discussion.reactions(client);
    if (eql(event, "pull_request_review_thread")) {
        const item = (try discussion.anchored(client, false)).?;
        return @import("github_pull.zig").threads(arena, client, target, item.root());
    }
    return discussion.comments(client);
}

test {
    _ = @import("github_social_test.zig");
}
