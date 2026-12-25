const std = @import("std");
const golden_json = @import("testing/golden_json.zig");
const store = @import("store.zig");
const protocol = @import("protocol.zig");
const activity_facts = @import("activity_facts.zig");
const host_reply = @import("host_reply.zig");
const wire_request = @import("wire_request.zig");

const header = "{\"version\":\"" ++ protocol.wire_version ++ "\",";
const mixed_first = header ++
    \\"type":"activity_page","end":"13","direction":"forward","items":[{"position":"1","ordinal":"0","at":"<time>","value":{"session_changed":{"revision":"2","field":"label","report":null,"provider":null}}},{"position":"2","ordinal":"0","at":"<time>","value":{"admission":{"admission":"1","key":"golden-answer-key","turn":"1","state":"applied","admitted_at":"<time>","origin":{"person":{}},"content":{"type":"text","bytes":"5","sha256":"295e577a7a0c2608c470cb327496d5b7f60b8f53b5ebf48f6878d2cdd614e333"}}}},{"position":"3","ordinal":"0","at":"<time>","value":{"user":{"admission":"1","key":"golden-answer-key","turn":"1","state":"applied","admitted_at":"<time>","origin":{"person":{}},"content":{"type":"text","bytes":"5","sha256":"295e577a7a0c2608c470cb327496d5b7f60b8f53b5ebf48f6878d2cdd614e333"}}}},{"position":"4","ordinal":"0","at":"<time>","value":{"model_call":{"operation":"1","model":"model-a","served_model":null,"input_tokens":null,"output_tokens":null,"cached_tokens":null,"latency_ms":null,"first_event_ms":null,"status":"answer","attempts":"1","tools":{"sha256":"<tools>","count":"2"}}}},{"position":"5","ordinal":"0","at":"<time>","value":{"assistant":{"content":{"type":"text","bytes":"10","sha256":"6ccf7b7f01e0630973470dfef6d2d1d59f1f6d8541b08d170fd276abbd5be7c3"},"final":true}}},{"position":"6","ordinal":"0","at":"<time>","value":{"turn_ended":{"session":"<session>","turn":"1","operation":"1","ending":"done","code":"completed","content":{"type":"text","bytes":"10","sha256":"6ccf7b7f01e0630973470dfef6d2d1d59f1f6d8541b08d170fd276abbd5be7c3"},"report":null,"timer_source":null,"chatgpt":false,"diagnostic":null}}},{"position":"7","ordinal":"0","at":"<time>","value":{"admission":{"admission":"2","key":"golden-activity-key","turn":"2","state":"applied","admitted_at":"<time>","origin":{"person":{}},"content":{"type":"text","bytes":"13","sha256":"3c4f20957d172bd1973eaef8182190c29051893ebf7091a7f1a561ae6190ec57"}}}},{"position":"8","ordinal":"0","at":"<time>","value":{"user":{"admission":"2","key":"golden-activity-key","turn":"2","state":"applied","admitted_at":"<time>","origin":{"person":{}},"content":{"type":"text","bytes":"13","sha256":"3c4f20957d172bd1973eaef8182190c29051893ebf7091a7f1a561ae6190ec57"}}}},{"position":"9","ordinal":"0","at":"<time>","value":{"model_call":{"operation":"2","model":"model-a","served_model":null,"input_tokens":null,"output_tokens":null,"cached_tokens":null,"latency_ms":null,"first_event_ms":null,"status":"tool_proposals","attempts":"1","tools":{"sha256":"<tools>","count":"2"}}}},{"position":"10","ordinal":"0","at":"<time>","value":{"call":{"operation":"2","turn":"2","call_ordinal":"0","action":"1","rejection":null,"fields":[{"type":"text","bytes":"4","sha256":"a0fbca0ae84c22252231e4bffa4714809c6d0949720b266767b8fce2aae50557"},{"type":"text","bytes":"3","sha256":"b4457cfe347adbf6057d2f6ac87b2892672e8e9c1aed61119da906cf6089f160"},{"type":"text","bytes":"52","sha256":"7ef3f0e0b68ea2d333b93093dbe1261a18c901ad73ef684361bf94d12056045c"}],"description":"Run","tool":"bash","server":null}}},{"position":"10","ordinal":"1","at":"<time>","value":{"approval_requested":{"session":"<session>","action":"1","operation":"2","call_ordinal":"0","description":"Run","tool":"bash","server":null}}},{"position":"11","ordinal":"0","at":"<time>","value":{"call":{"operation":"2","turn":"2","call_ordinal":"1","action":null,"rejection":"unknown_tool","fields":[{"type":"text","bytes":"5","sha256":"f23807757d15c3493a5f622898047eee4f2949fc3ae4d5d05afa1185dcbd240b"},{"type":"text","bytes":"3","sha256":"8e86e6644aa2b109430eaa8ca07939190490ac61a33862f788b398d49d2e35a5"},{"type":"text","bytes":"2","sha256":"de16d1a68a8e3c9eea4e69185cb547810c9ac3a2999dec7e76dbf073dac34663"}],"description":null,"tool":"other","server":null}}},{"position":"13","ordinal":"0","at":"<time>","value":{"admission":{"admission":"3","key":"golden-activity-queued-key","turn":null,"state":"queued","admitted_at":"<time>","origin":{"person":{}},"content":{"type":"text","bytes":"10","sha256":"d189ef49e79c8c1487ebf6e7405e05c8d66724ad7dbe7323c8d6a67919eeff79"}}}}],"more":false,"aggregates":{"as_of":"13","call_activity":{"total":"2","entries":[{"operation":"2","ordinal":"0","presentation":{"line":{"before":"Run","peer":null,"after":null},"code":"pending_permission","sign":"needs_you","publication_position":null}},{"operation":"2","ordinal":"1","presentation":{"line":null,"code":"unknown_tool","sign":"failed","publication_position":null}}]},"queued":{"count":"1","oldest_position":"13","newest_admission":"3","newest_position":"13","newest_content":{"type":"text","bytes":"10","sha256":"d189ef49e79c8c1487ebf6e7405e05c8d66724ad7dbe7323c8d6a67919eeff79"}}},"work":{"creator":null,"read_version":"<read_version>","state":{"kind":"approval","since":"<time>"},"turn":"2","operation":"2","first_action":null,"actions":{"stop":true,"interrupt":null,"decide":null,"retry_offer":null},"revision":"2","workspace":"<workspace>"},"delta":"full","since":"<token>"}
;
const mixed_admissions = header ++
    \\"type":"activity_page","end":"13","direction":"backward","items":[{"position":"13","ordinal":"0","at":"<time>","value":{"admission":{"admission":"3","key":"golden-activity-queued-key","turn":null,"state":"queued","admitted_at":"<time>","origin":{"person":{}},"content":{"type":"text","bytes":"10","sha256":"d189ef49e79c8c1487ebf6e7405e05c8d66724ad7dbe7323c8d6a67919eeff79"}}}}],"more":true,"aggregates":null,"work":{"creator":null,"read_version":"<read_version>","state":{"kind":"approval","since":"<time>"},"turn":"2","operation":"2","first_action":null,"actions":{"stop":true,"interrupt":null,"decide":null,"retry_offer":null},"revision":"2","workspace":"<workspace>"},"delta":"full","since":null}
;
const unchanged = header ++
    \\"type":"activity_page","delta":"not_modified","since":"<token>"}
;
const search_all = header ++
    \\"type":"activity_search","items":[{"position":"13","ordinal":"0","kind":"admission","hits":[{"snippet":"queued Run","offset":"7","length":"3","part":null}]},{"position":"10","ordinal":"0","kind":"call","hits":[{"snippet":"bash\n{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}","offset":"21","length":"3","part":null}]},{"position":"8","ordinal":"0","kind":"user","hits":[{"snippet":"propose a Run","offset":"10","length":"3","part":null}]},{"position":"7","ordinal":"0","kind":"admission","hits":[{"snippet":"propose a Run","offset":"10","length":"3","part":null}]}],"next":null}
;
const search_next = header ++
    \\"type":"activity_search","items":[{"position":"6","ordinal":"0","kind":"turn_ended","hits":[{"snippet":"done \"雪\"","offset":"6","length":"3","part":null}]}],"next":{"position":"6","ordinal":"0"}}
;

const every_kind_rest = header ++
    \\"type":"activity_page","end":"20","direction":"backward","items":[{"position":"17","ordinal":"0","at":"1016","value":{"reasoning":{"operation":"3","part":"summary","content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}}],"more":true,"aggregates":{"as_of":"20","call_activity":{"total":"5","entries":[{"operation":"3","ordinal":"0","presentation":{"line":{"before":"Run \"it\"","peer":null,"after":null},"code":"succeeded","sign":"finished","publication_position":"4"}},{"operation":"3","ordinal":"1","presentation":{"line":null,"code":"succeeded","sign":"finished","publication_position":null}}]},"queued":{"count":"2","oldest_position":"9","newest_admission":"6","newest_position":"12","newest_content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}},"work":{"creator":"cr3at0","read_version":"00000000000000000000000000000000.0","state":{"kind":"stopped","since":"50","cause":"stop"},"turn":"2","operation":null,"first_action":null,"actions":{"stop":false,"interrupt":null,"decide":null,"retry_offer":null},"revision":"3","workspace":"/w \"x\""},"delta":"full","since":null}
;
const every_kind = header ++
    \\"type":"activity_page","end":"20","direction":"backward","items":[{"position":"1","ordinal":"0","at":"1000","value":{"admission":{"admission":"1","key":"key \" é","turn":null,"state":"queued","admitted_at":"100","origin":{"person":{}},"content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}},{"position":"2","ordinal":"1","at":"1001","value":{"user":{"admission":"1","key":"key \" é","turn":"2","state":"applied","admitted_at":"100","origin":{"person":{}},"content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}},{"position":"3","ordinal":"0","at":"1002","value":{"assistant":{"content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"},"final":true}}},{"position":"4","ordinal":"1","at":"1003","value":{"call":{"operation":"3","turn":"2","call_ordinal":"1","action":null,"rejection":"unknown_tool","fields":[{"type":"text","bytes":"2","sha256":"0101010101010101010101010101010101010101010101010101010101010101"},{"type":"text","bytes":"0","sha256":"0202020202020202020202020202020202020202020202020202020202020202"},{"type":"text","bytes":"2","sha256":"0101010101010101010101010101010101010101010101010101010101010101"}],"description":null,"tool":null,"server":null}}},{"position":"5","ordinal":"0","at":"1004","value":{"tool_result":{"content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"},"presentation":{"line":{"before":"Run \"it\"","peer":null,"after":null},"code":"succeeded","sign":"finished","publication_position":"4"},"call":"4","input":{"type":"text","bytes":"2","sha256":"0101010101010101010101010101010101010101010101010101010101010101"},"diagnostic":null}}},{"position":"6","ordinal":"1","at":"1005","value":{"hosted_call":{"presentation":{"line":null,"code":"succeeded","sign":"finished","publication_position":null},"action":{"kind":"find_in_page","targets":[{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"},{"type":"text","bytes":"0","sha256":"0202020202020202020202020202020202020202020202020202020202020202"}],"targets_total":"12","pattern":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}}},{"position":"7","ordinal":"0","at":"1006","value":{"turn_ended":{"session":"a1b2c3","turn":"2","operation":"3","ending":"done","code":"completed","content":null,"report":null,"timer_source":null,"chatgpt":false,"diagnostic":null}}},{"position":"8","ordinal":"1","at":"1007","value":{"stop":{"key":"key \" é","turn":null,"cutoff":"9","completion":"pending"}}},{"position":"9","ordinal":"0","at":"1008","value":{"received":{"admission":"5","key":"key \" é","turn":"3","state":"excluded","admitted_at":"102","origin":{"peer":{"session":"p3n4rs","label":"peer \\ label"}},"content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}},{"position":"10","ordinal":"1","at":"1009","value":{"approval_requested":{"session":"a1b2c3","action":"7","operation":"3","call_ordinal":"0","description":null,"tool":null,"server":null}}},{"position":"11","ordinal":"0","at":"1010","value":{"session_changed":{"revision":"2","field":"label","report":null,"provider":null}}},{"position":"12","ordinal":"1","at":"1011","value":{"compacted":{"operation":"8","dropped":"0","summary":null}}},{"position":"13","ordinal":"0","at":"1012","value":{"model_call":{"operation":"3","model":"requested \"雪\"","served_model":"served-model","input_tokens":"100","output_tokens":"7","cached_tokens":"40","latency_ms":"23","first_event_ms":"5","status":"completed","attempts":"2","tools":{"sha256":"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","count":"3"}}}},{"position":"14","ordinal":"0","at":"1013","value":{"instruction":{"turn":"2","revision":"3","content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}},{"position":"15","ordinal":"0","at":"1014","value":{"agents_md":{"turn":"2","content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}},{"position":"16","ordinal":"0","at":"1015","value":{"skill":{"admission":"4","turn":"2","ordinal":"2","name":"release-notes","content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}}}],"more":true,"aggregates":{"as_of":"20","call_activity":{"total":"5","entries":[{"operation":"3","ordinal":"0","presentation":{"line":{"before":"Run \"it\"","peer":null,"after":null},"code":"succeeded","sign":"finished","publication_position":"4"}},{"operation":"3","ordinal":"1","presentation":{"line":null,"code":"succeeded","sign":"finished","publication_position":null}}]},"queued":{"count":"2","oldest_position":"9","newest_admission":"6","newest_position":"12","newest_content":{"type":"text","bytes":"3","sha256":"abababababababababababababababababababababababababababababababab"}}},"work":{"creator":"cr3at0","read_version":"00000000000000000000000000000000.0","state":{"kind":"stopped","since":"50","cause":"stop"},"turn":"2","operation":null,"first_action":null,"actions":{"stop":false,"interrupt":null,"decide":null,"retry_offer":null},"revision":"3","workspace":"/w \"x\""},"delta":"full","since":null}
;

const Scenario = enum { mixed, unchanged, search };

fn run(case: *store.testing.Case, comptime scenario: Scenario) !void {
    if (case.rerun) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try store.testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var root: [protocol.max_store_bytes]u8 = undefined;
    const workspace = try golden_json.workspacePath(tmp.dir, &root);
    var command = try store.testingCompleteConfiguration("golden-activity-config", "", workspace, "model-a");
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    var update: wire_request.ConfigureCommand = .{};
    try update.key.set("golden-activity-revision");
    try update.session.set(session.slice());
    update.configuration.label.state = .value;
    try update.configuration.label.value.set("quote \" slash \\ café");
    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    try store.testing.answerTestTurn(&storage, &tmp, session.slice(), "golden-answer", &.{.{ .encoded = "done \\\"雪\\\"", .decoded = "done \"雪\"" }});
    try store.testingSubmitMessage(&storage, &tmp, "golden-activity-input", "golden-activity-key", session.slice(), "propose a Run");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]store.TestingCall{
        .{ .item_id = "one", .name = "bash", .encoded_call_id = "one", .decoded_call_id = "one", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}" },
        .{ .item_id = "two", .name = "other", .encoded_call_id = "two", .decoded_call_id = "two", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try store.settleCallsForTesting(&storage, &tmp, binding, "golden-activity-calls", &calls);
    try store.testingSubmitMessage(&storage, &tmp, "golden-activity-queued", "golden-activity-queued-key", session.slice(), "queued Run");
    var request: protocol.ActivityPage = .{};
    try request.session.set(session.slice());
    switch (scenario) {
        .mixed => {
            try expectPage(&storage, &request, session.slice(), workspace, mixed_first);
            var admissions: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initMany(&.{ .admission, .user }), .limit = 1 };
            try admissions.session.set(session.slice());
            try expectPage(&storage, &admissions, session.slice(), workspace, mixed_admissions);
        },
        .unchanged => {
            request.limit = protocol.ActivityPage.items;
            const page = try std.testing.allocator.create(protocol.ActivityFacts);
            defer std.testing.allocator.destroy(page);
            while (true) {
                try storage.activityPage(&request, page);
                if (!page.more) break;
                const last = page.items[page.count - 1];
                request.end = page.end;
                request.position = last.position;
                request.ordinal = last.ordinal;
            }
            request = .{ .since = page.token.? };
            try request.session.set(session.slice());
            try expectPage(&storage, &request, session.slice(), workspace, unchanged);
        },
        .search => {
            var search: protocol.ActivitySearch = .{};
            try search.session.set(session.slice());
            try search.query.set("Run");
            try expectSearch(&storage, &search, search_all);
            search.limit = 1;
            try search.query.set("雪");
            try expectSearch(&storage, &search, search_next);
        },
    }
}

fn expectPage(storage: *store.Store, request: *const protocol.ActivityPage, session: []const u8, workspace: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const page = try allocator.create(protocol.ActivityFacts);
    defer allocator.destroy(page);
    try storage.activityPage(request, page);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try host_reply.renderActivityPage(.{ .writer = &out.writer }, page);
    var normalized = try allocator.dupe(u8, out.written());
    defer allocator.free(normalized);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    if (parsed.value.object.get("since")) |since| if (since == .string) try golden_json.replaceField(&normalized, "since", since.string, "<token>");
    if (parsed.value.object.get("work")) |work| try golden_json.replaceField(&normalized, "read_version", work.object.get("read_version").?.string, "<read_version>");
    try golden_json.replaceField(&normalized, "session", session, "<session>");
    try golden_json.replaceField(&normalized, "workspace", workspace, "<workspace>");
    try normalizeTimes(&normalized, parsed.value);
    try std.testing.expectEqualStrings(expected, normalized);
}

fn expectSearch(storage: *store.Store, request: *const protocol.ActivitySearch, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const page = try allocator.create(protocol.ActivitySearchFacts);
    defer allocator.destroy(page);
    try storage.searchActivity(request, page);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try host_reply.renderActivitySearch(.{ .writer = &out.writer }, page);
    try std.testing.expectEqualStrings(expected, out.written());
}

fn normalizeTimes(bytes: *[]u8, value: std.json.Value) !void {
    switch (value) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                const child = entry.value_ptr.*;
                if (child == .string and (std.mem.eql(u8, key, "at") or std.mem.eql(u8, key, "admitted_at") or
                    (std.mem.eql(u8, key, "since") and object.get("kind") != null)))
                {
                    try golden_json.replaceField(bytes, key, child.string, "<time>");
                } else if (std.mem.eql(u8, key, "tools") and child == .object) {
                    try golden_json.replaceAfter(bytes, "\"tools\":{", "sha256", child.object.get("sha256").?.string, "<tools>");
                } else try normalizeTimes(bytes, child);
            }
        },
        .array => |items| for (items.items) |item| try normalizeTimes(bytes, item),
        else => {},
    }
}

test "activity golden mixed pages" {
    try store.testing.forEachEngine(struct {
        fn go(case: *store.testing.Case) !void {
            try run(case, .mixed);
        }
    }.go);
}
test "activity golden not modified" {
    try store.testing.forEachEngine(struct {
        fn go(case: *store.testing.Case) !void {
            try run(case, .unchanged);
        }
    }.go);
}
test "activity golden search" {
    try store.testing.forEachEngine(struct {
        fn go(case: *store.testing.Case) !void {
            try run(case, .search);
        }
    }.go);
}
test "activity golden every kind" {
    var key: protocol.Bounded(protocol.max_key_bytes) = .{};
    try key.set("key \" é");
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("completed");
    var bare: protocol.NamedPeer = .{ .session = .{} };
    try bare.session.set("p3n4rs");
    try bare.label.set("peer \\ label");
    const description = try protocol.ToolLine.plain("Run \"it\"");
    const presentation: protocol.ToolPresentation = .{ .line = description, .code = .succeeded, .sign = .finished, .publication_position = 4 };
    const content: @import("content_value.zig").Reference = .{ .length = 3, .digest = @splat(0xab) };
    const field: protocol.ProposalFieldReference = .{ .length = 2, .digest = @splat(0x01) };
    const session: protocol.Bounded(protocol.session_id_bytes) = .{ .bytes = "a1b2c3".*, .len = 6 };
    var model: protocol.Bounded(protocol.max_model_bytes) = .{};
    try model.set("requested \"雪\"");
    var served: protocol.Bounded(protocol.max_model_bytes) = .{};
    try served.set("served-model");
    var skill_name: protocol.Bounded(@import("skill_reference.zig").max_name_bytes) = .{};
    try skill_name.set("release-notes");
    var hosted_targets: protocol.ActivityItem.HostedAction.Targets = .{};
    try hosted_targets.append(.{ .text = content });
    try hosted_targets.append(.{ .text = .{ .length = 0, .digest = @splat(0x02) } });
    const values = [_]protocol.ActivityItem.Value{
        .{ .admission = .{ .admission = 1, .key = key, .turn = null, .state = .queued, .content = .{ .value = .{ .text = content } }, .admitted_at = 100 } },
        .{ .user = .{ .admission = 1, .key = key, .turn = 2, .state = .applied, .content = .{ .value = .{ .text = content } }, .admitted_at = 100 } },
        .{ .assistant = .{ .content = .{ .value = .{ .text = content } }, .final = true } },
        .{ .call = .{ .position = 5, .operation = 3, .turn = 2, .call_ordinal = 1, .action = null, .rejection = .unknown_tool, .fields = .{ field, .{ .length = 0, .digest = @splat(0x02) }, field } } },
        .{ .tool_result = .{ .content = .{ .value = .{ .text = content } }, .presentation = presentation, .call = 4, .input = .{ .value = .{ .text = .{ .length = field.length, .digest = field.digest } } } } },
        .{ .hosted_call = .{ .presentation = .{ .line = null, .code = .succeeded, .sign = .finished, .publication_position = null }, .action = .{ .kind = .find_in_page, .targets = hosted_targets, .targets_total = 12, .pattern = .{ .text = content } } } },
        .{ .turn_ended = .{ .session = session, .turn = 2, .operation = 3, .ending = .done, .code = code, .content = null } },
        .{ .stop = .{ .key = key, .turn = null, .cutoff = 9, .completion = .pending } },
        .{ .received = .{ .admission = 5, .key = key, .turn = 3, .state = .excluded, .content = .{ .value = .{ .text = content } }, .admitted_at = 102, .origin = .{ .peer = bare } } },
        .{ .approval_requested = .{ .session = session, .action = 7, .operation = 3, .call_ordinal = 0 } },
        .{ .session_changed = .{ .revision = 2, .field = .label } },
        .{ .compacted = .{ .operation = 8, .dropped = 0 } },
        .{ .model_call = .{ .operation = 3, .model = model, .served_model = served, .input_tokens = 100, .output_tokens = 7, .cached_tokens = 40, .latency_ms = 23, .first_event_ms = 5, .status = code, .attempts = 2, .tools = .{ .digest = @splat(0xcd), .count = 3 } } },
        .{ .instruction = .{ .turn = 2, .revision = 3, .content = .{ .value = .{ .text = content } } } },
        .{ .agents_md = .{ .turn = 2, .content = .{ .value = .{ .text = content } } } },
        .{ .skill = .{ .admission = 4, .turn = 2, .ordinal = 2, .name = skill_name, .content = .{ .value = .{ .text = content } } } },
        .{ .reasoning = .{ .operation = 3, .part = .summary, .content = .{ .value = .{ .text = content } } } },
    };
    comptime std.debug.assert(values.len == std.meta.tags(protocol.ActivityItem.Kind).len);
    const goldens = [_][]const u8{ every_kind, every_kind_rest };
    comptime std.debug.assert(values.len <= goldens.len * @import("activity_read.zig").ActivityPage.items);
    for (goldens, 0..) |golden, page| try renderEveryKind(&values, page * @import("activity_read.zig").ActivityPage.items, golden, presentation, content);
}

fn renderEveryKind(all: []const protocol.ActivityItem.Value, first: usize, golden: []const u8, presentation: protocol.ToolPresentation, content: @import("content_value.zig").Reference) !void {
    const values = all[first..@min(all.len, first + @import("activity_read.zig").ActivityPage.items)];
    const facts = try std.testing.allocator.create(protocol.ActivityFacts);
    defer std.testing.allocator.destroy(facts);
    facts.* = .{ .end = 20, .direction = .backward, .count = values.len, .more = true, .work = .{ .revision = 3, .work = .{ .state = .{ .stopped = .{ .since = 50, .cause = .stop } }, .turn = 2 } } };
    for (values, facts.items[0..values.len], first..) |value, *item, index| item.* = .{ .position = index + 1, .ordinal = if (value == .model_call or value == .instruction or value == .skill or value == .agents_md) 0 else index % 2, .at = 1000 + index, .value = value };
    facts.work.creator = try .from("cr3at0");
    try facts.work.workspace.set("/w \"x\"");
    var aggregates: activity_facts.Aggregates = .{ .as_of = 20, .call_activity = .{ .total = 5, .count = 2 } };
    aggregates.call_activity.entries[0] = .{ .operation = 3, .ordinal = 0, .presentation = presentation };
    aggregates.call_activity.entries[1] = .{ .operation = 3, .ordinal = 1, .presentation = .{ .line = null, .code = .succeeded, .sign = .finished, .publication_position = null } };
    aggregates.queued = .{ .count = 2, .oldest_position = 9, .newest_admission = 6, .newest_position = 12, .newest_content = .{ .value = .{ .text = content } } };
    facts.aggregates = aggregates;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try host_reply.renderActivityPage(.{ .writer = &out.writer }, facts);
    try std.testing.expectEqualStrings(golden, out.written());
}

test "activity golden normalization keeps the top token and unrelated matching digests" {
    const raw =
        \\{"since":"01010101010101010101010101010101.1","work":{"kind":"idle","since":"42"},"at":"42","tools":{"sha256":"abababababababababababababababababababababababababababababababab","count":"1"},"content":{"sha256":"abababababababababababababababababababababababababababababababab"}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
    defer parsed.deinit();
    var bytes = try std.testing.allocator.dupe(u8, raw);
    defer std.testing.allocator.free(bytes);
    try normalizeTimes(&bytes, parsed.value);
    try std.testing.expectEqualStrings(
        \\{"since":"01010101010101010101010101010101.1","work":{"kind":"idle","since":"<time>"},"at":"<time>","tools":{"sha256":"<tools>","count":"1"},"content":{"sha256":"abababababababababababababababababababababababababababababababab"}}
    , bytes);
}
