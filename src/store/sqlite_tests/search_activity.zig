const std = @import("std");
const failure_report = @import("../../failure_report.zig");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const reads_domain = @import("../domain/reads.zig");
const skills_domain = @import("../domain/skills.zig");
const store_testing = @import("../testing.zig");
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const testingPublicProjection = store_testing.testingPublicProjection;
const testingStore = store_testing.testingSqliteStore;

fn windowEdgesKindsAndPaging() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "search-config");
    try submitTestMessage(&storage, &tmp, "search-old", "search-old", session.slice(), "needle old");
    const text = try arena.alloc(u8, 64 * 1024 + 300);
    @memset(text, 'x');
    @memcpy(text[65534..][0..6], "NeEdLe");
    try submitTestMessage(&storage, &tmp, "search-edge", "search-edge", session.slice(), text);
    try submitTestMessage(&storage, &tmp, "search-new", "search-new", session.slice(), "needle new");
    for (0..18) |i| {
        const key = try std.fmt.allocPrint(arena, "search-miss-{d}", .{i});
        try submitTestMessage(&storage, &tmp, key, key, session.slice(), "unrelated");
    }
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.admission), .limit = 1 };
    try request.query.set("NEEDLE");
    var previous: u64 = std.math.maxInt(u64);
    for (0..3) |i| {
        try storage.searchActivity(&request, result);
        try std.testing.expectEqual(@as(usize, 1), result.count);
        const item = &result.items[0];
        try std.testing.expect(item.position < previous);
        previous = item.position;
        try std.testing.expectEqual(protocol.ActivityItem.Kind.admission, item.kind);
        try std.testing.expectEqual(@as(usize, 1), item.count);
        const hit = &item.hits[0];
        try std.testing.expect(hit.snippet.len <= 160);
        try std.testing.expect(std.unicode.utf8ValidateSlice(hit.snippet.slice()));
        try std.testing.expectEqualStrings(if (i == 1) "NeEdLe" else "needle", hit.snippet.slice()[hit.offset..][0..hit.length]);
        if (i != 2) {
            const next = result.next.?;
            try std.testing.expectEqual(item.position, next.position);
            request.before_position = next.position;
            request.before_ordinal = next.ordinal;
        } else try std.testing.expect(result.next == null);
    }
    request.before_position = null;
    request.before_ordinal = null;
    request.kinds = .initOne(.assistant);
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try std.testing.expect(result.next == null);
    try std.testing.expect(!storage.isFenced());
}

fn budgetEmptyPageKeepsUsableCursor() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "search-budget");
    try submitTestMessage(&storage, &tmp, "budget-old", "budget-old", session.slice(), "needle");
    const text = try arena.alloc(u8, reads_domain.activity_search_budget + 32);
    @memset(text, 'x');
    @memcpy(text[text.len - 6 ..], "needle");
    try submitTestMessage(&storage, &tmp, "budget-large", "budget-large", session.slice(), text);
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.admission), .limit = 1 };
    try request.query.set("needle");
    const before = storage.testing_content_work.read.load(.monotonic);
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try std.testing.expectEqual(@as(u64, reads_domain.activity_search_budget), storage.testing_content_work.read.load(.monotonic) - before);
    request.before_position = result.next.?.position;
    request.before_ordinal = result.next.?.ordinal;
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expect(result.items[0].position < request.before_position.?);
    try std.testing.expect(result.next == null);
    try std.testing.expect(!storage.isFenced());
}

fn privateProviderExtrasAreNotSearched() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "search-private");
    try submitTestMessage(&storage, &tmp, "search-task", "search-task", session.slice(), "public task");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleItemsForTesting(&storage, &tmp, binding, &.{"{\"type\":\"message\",\"id\":\"private-marker\",\"role\":\"assistant\",\"secret\":\"private-marker\",\"content\":[{\"type\":\"output_text\",\"text\":\"public answer\"}]}"}, "public answer");
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT bag.private FROM model_output_item item JOIN content bag ON bag.content_id=item.extras_content_id WHERE item.item_kind=2", .{}));
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session };
    try request.query.set("private-marker");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try std.testing.expect(result.next == null);
    try request.query.set("public answer");
    try storage.searchActivity(&request, result);
    try std.testing.expect(result.count >= 1);
    try std.testing.expect(!storage.isFenced());
}

fn corruptContentFences() !void {
    const Case = struct { config: []const u8, key: []const u8, text: []const u8, query: []const u8, damage: [:0]const u8 };
    const cases = [_]Case{
        .{ .config = "search-corruption", .key = "search-corrupt-message", .text = "secret", .query = "secret", .damage = "UPDATE content SET private=1 WHERE content_id=(SELECT m.content_id FROM admission m WHERE m.command_key='search-corrupt-message')" },
        .{ .config = "search-digest", .key = "search-digest-message", .text = "correct", .query = "absent", .damage = "UPDATE content SET payload=CAST('damaged' AS BLOB) WHERE content_id=(SELECT m.content_id FROM admission m WHERE m.command_key='search-digest-message')" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const session = try configureTestSession(&storage, case.config);
        try submitTestMessage(&storage, &tmp, case.key, case.key, session.slice(), case.text);
        try store_testing.sqlite_only.exec(&storage, case.damage, .{});
        const result = try arena_state.allocator().create(protocol.ActivitySearchFacts);
        var request: protocol.ActivitySearch = .{ .session = session };
        try request.query.set(case.query);
        try std.testing.expectError(error.SessionDamaged, storage.searchActivity(&request, result));
        try std.testing.expect(!storage.isFenced());
    }
}

fn exactBudgetEntryHasNoContinuation() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "search-exact-budget");
    const text = try arena.alloc(u8, reads_domain.activity_search_budget);
    @memset(text, 'x');
    try submitTestMessage(&storage, &tmp, "budget-exact", "budget-exact", session.slice(), text);
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.admission) };
    try request.query.set("absent");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try std.testing.expect(result.next == null);
    try std.testing.expect(!storage.isFenced());
}

fn missingAssistantFencesOnlyInScannedRange() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const missing = try testingPublicProjection(&storage, &tmp, &.{.{ .encoded = "lost answer", .decoded = "lost answer" }});
    try submitTestMessage(&storage, &tmp, "after-missing", "after-missing", missing.session.slice(), "later match");
    try store_testing.sqlite_only.exec(&storage, "DELETE FROM conversation_entry WHERE entry_kind=3", .{});
    const result = try arena_state.allocator().create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = missing.session, .limit = 1 };
    try request.query.set("later match");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expect(!storage.isFenced());
    const next = result.next.?;
    request.before_position = next.position;
    request.before_ordinal = next.ordinal;
    try std.testing.expectError(error.SessionDamaged, storage.searchActivity(&request, result));
    try std.testing.expect(!storage.isFenced());
}

fn textPartsAreSearchedEachAlone() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "search-parts-config");
    const png = @embedFile("../../codecs/fixtures/image-input/pixel.png");
    const first_text = "a nee";
    const second_text = "dle é needle";
    const image_marker = "IHDR";
    try std.testing.expect(std.mem.indexOf(u8, png, image_marker) != null);
    try store_testing.submitTestMessageParts(&storage, &tmp, "search-parts", session.slice(), &.{
        .{ .bytes = first_text },
        .{ .bytes = second_text },
        .{ .bytes = png, .kind = .{ .image = .{} } },
        .{ .bytes = image_marker ++ " needle" },
    });
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.admission) };
    try request.query.set("NEEDLE");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    const item = &result.items[0];
    try std.testing.expectEqual(@as(usize, 2), item.count);
    for (item.hits[0..item.count], [_]u32{ 1, 3 }, [_][]const u8{ second_text, image_marker ++ " needle" }) |*hit, part, snippet| {
        try std.testing.expectEqual(@as(?u32, part), hit.part);
        try std.testing.expectEqualStrings(snippet, hit.snippet.slice());
        try std.testing.expectEqualStrings("needle", hit.snippet.slice()[hit.offset..][0..hit.length]);
    }
    try request.query.set(image_marker);
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqual(@as(?u32, 3), result.items[0].hits[0].part);
    try std.testing.expectEqual(@as(usize, 1), result.items[0].count);

    const page = try arena.create(protocol.ActivityFacts);
    const page_request: protocol.ActivityPage = .{ .session = session, .kinds = request.kinds };
    try storage.activityPage(&page_request, page);
    try std.testing.expectEqual(@as(usize, 1), page.count);
    const parts_position = page.items[0].position;
    const value = page.items[0].value.admission.content.value;
    try std.testing.expect(value == .parts);
    const manifest_bytes: usize = @intCast(value.parts.identity.length);

    const through_match = first_text.len + second_text.len + image_marker.len;
    const filler = try arena.alloc(u8, reads_domain.activity_search_budget - manifest_bytes - through_match);
    @memset(filler, 'x');
    try submitTestMessage(&storage, &tmp, "parts-budget-filler", "parts-budget-filler", session.slice(), filler);
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqual(parts_position, result.items[0].position);
    try std.testing.expectEqual(@as(usize, 1), result.items[0].count);
    try std.testing.expectEqual(@as(?u32, 3), result.items[0].hits[0].part);
    try std.testing.expectEqualStrings(image_marker, result.items[0].hits[0].snippet.slice());
    try std.testing.expect(result.next == null);

    try submitTestMessage(&storage, &tmp, "parts-budget-boundary", "parts-budget-boundary", session.slice(), filler[0 .. through_match + 1]);
    try storage.activityPage(&page_request, page);
    try std.testing.expectEqual(@as(usize, 3), page.count);
    const last_scanned = &page.items[1];
    try std.testing.expectEqualStrings("parts-budget-filler", last_scanned.value.admission.key.slice());
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    const cursor = result.next orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(last_scanned.position, cursor.position);
    try std.testing.expectEqual(last_scanned.ordinal, cursor.ordinal);

    request.before_position = cursor.position;
    request.before_ordinal = cursor.ordinal;
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqual(parts_position, result.items[0].position);
    try std.testing.expectEqual(@as(usize, 1), result.items[0].count);
    try std.testing.expectEqual(@as(?u32, 3), result.items[0].hits[0].part);
    try std.testing.expectEqualStrings(image_marker ++ " needle", result.items[0].hits[0].snippet.slice());
    try std.testing.expect(result.next == null);
    try std.testing.expect(!storage.isFenced());
}

fn instructionSkillAndHostedText() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = skills_domain.Initial{ .ready = .{
        .encoded = "{\"entries\":[{\"name\":\"audit\",\"description\":\"Audit a change\",\"path\":\"/skills/audit/SKILL.md\"}]}",
        .instruction = "Available skills: audit with instrword at /skills/audit/SKILL.md",
    } };
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var create = try completeConfiguration("search-kinds-config", "", workspace, "model-a");
    const session = (try storage.configureWithInitialSkills(&create, null, &catalog, .{})).accepted.session;
    try store_testing.submitTestMessageBound(&storage, &tmp, "search-kinds-input", "search-kinds-input", session.slice(), "use the skill", .{ .skills = &.{
        .{ .name = "audit", .bytes = "Check every change for skillword first." },
    } });
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleItemsForTesting(&storage, &tmp, binding, &.{
        "{\"type\":\"web_search_call\",\"id\":\"ws1\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"queries\":[\"alphatarget\",\"betatarget\"]}}",
        "{\"type\":\"web_search_call\",\"id\":\"ws2\",\"status\":\"completed\",\"action\":{\"type\":\"find_in_page\",\"url\":\"gammahost.example\",\"pattern\":\"deltapattern\"}}",
        "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}",
    }, "done");

    const page = try arena.create(protocol.ActivityFacts);
    try storage.activityPage(&.{ .session = session }, page);
    var instruction: ?u64 = null;
    var skill: ?u64 = null;
    var hosted: [2]u64 = undefined;
    var hosted_count: usize = 0;
    for (page.items[0..page.count]) |item| switch (item.value) {
        .instruction => instruction = item.position,
        .skill => skill = item.position,
        .hosted_call => {
            hosted[hosted_count] = item.position;
            hosted_count += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), hosted_count);
    const Case = struct { query: []const u8, kind: protocol.ActivityItem.Kind, position: u64 };
    const cases = [_]Case{
        .{ .query = "INSTRWORD", .kind = .instruction, .position = instruction.? },
        .{ .query = "skillword", .kind = .skill, .position = skill.? },
        .{ .query = "alphatarget", .kind = .hosted_call, .position = hosted[0] },
        .{ .query = "BetaTarget", .kind = .hosted_call, .position = hosted[0] },
        .{ .query = "gammahost", .kind = .hosted_call, .position = hosted[1] },
        .{ .query = "deltapattern", .kind = .hosted_call, .position = hosted[1] },
    };
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session };
    for (cases) |case| {
        try request.query.set(case.query);
        try storage.searchActivity(&request, result);
        try std.testing.expectEqual(@as(usize, 1), result.count);
        const item = &result.items[0];
        try std.testing.expectEqual(case.kind, item.kind);
        try std.testing.expectEqual(case.position, item.position);
        try std.testing.expectEqual(@as(usize, 1), item.count);
        const hit = &item.hits[0];
        try std.testing.expectEqual(@as(?u32, null), hit.part);
        try std.testing.expect(std.ascii.eqlIgnoreCase(case.query, hit.snippet.slice()[hit.offset..][0..hit.length]));
        try std.testing.expect(result.next == null);
    }

    try request.query.set("alphatarget betatarget");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try request.query.set("alphatarget\nbetatarget");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqualStrings("alphatarget\nbetatarget", result.items[0].hits[0].snippet.slice());
    try request.query.set("gammahost.example\ndeltapattern");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);

    request.kinds = .initOne(.hosted_call);
    try request.query.set("absent");
    const before = storage.testing_content_work.read.load(.monotonic);
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try std.testing.expectEqual(@as(u64, "alphatarget".len + "betatarget".len + "gammahost.example".len + "deltapattern".len), storage.testing_content_work.read.load(.monotonic) - before);
    request.kinds = .initOne(.instruction);
    const instruction_before = storage.testing_content_work.read.load(.monotonic);
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(u64, catalog.ready.instruction.?.len), storage.testing_content_work.read.load(.monotonic) - instruction_before);

    for (cases) |case| {
        request.kinds = .initOne(.assistant);
        try request.query.set(case.query);
        try storage.searchActivity(&request, result);
        try std.testing.expectEqual(@as(usize, 0), result.count);
    }
    request.kinds = .initMany(&.{ .instruction, .skill });
    try request.query.set("alphatarget");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try request.query.set("skillword");
    try storage.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expect(!storage.isFenced());
}

fn failureReportText() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "search-report-config");
    var long: [300]u8 = undefined;
    @memset(&long, 'y');
    @memcpy(long[0..9], "longstart");
    const reports = [_]failure_report.Report{
        report("codeonlyword", ""),
        report("", "messageonlyword"),
        report("bothcode", "bothmessage"),
        report("", &long),
        failure_report.Report.empty,
    };
    for (reports, 0..) |failure, index| {
        const key = try std.fmt.allocPrint(arena, "search-report-{d}", .{index});
        try submitTestMessage(&storage, &tmp, key, key, session.slice(), "work");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try storage.settleModelAttemptFailure(binding, .{ .correlated = .{ .code = "provider_http_400", .request_id = .{}, .report = failure } }, .ordinary, .{});
    }
    const result = try arena.create(protocol.ActivitySearchFacts);
    var request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.turn_ended) };
    const cases = [_]struct { query: []const u8, hits: usize }{
        .{ .query = "CODEONLYWORD", .hits = 1 },
        .{ .query = "messageonlyword", .hits = 1 },
        .{ .query = "bothcode: bothmessage", .hits = 1 },
        .{ .query = "longstart", .hits = 1 },
        .{ .query = "yy…", .hits = 1 },
        .{ .query = "provider_http_400", .hits = 0 },
    };
    for (cases) |case| {
        try request.query.set(case.query);
        try storage.searchActivity(&request, result);
        try std.testing.expectEqual(case.hits, result.count);
        if (case.hits != 0) {
            try std.testing.expectEqual(activity_kind_turn_ended, result.items[0].kind);
            try std.testing.expectEqual(@as(usize, 1), result.items[0].count);
        }
    }
}

const activity_kind_turn_ended = @import("../../activity_facts.zig").Item.Kind.turn_ended;

fn report(code: []const u8, message: []const u8) failure_report.Report {
    var read: failure_report.Report = .{};
    for ([_]*failure_report.Part{ &read.code, &read.message }, [_][]const u8{ code, message }) |part, bytes| {
        _ = part.append(bytes);
        part.finish();
    }
    return read;
}

test "INS-8 searchActivity matches only documented public text with bounded snippets, budget and continuation" {
    try windowEdgesKindsAndPaging();
    try textPartsAreSearchedEachAlone();
    try instructionSkillAndHostedText();
    try failureReportText();
    try budgetEmptyPageKeepsUsableCursor();
    try exactBudgetEntryHasNoContinuation();
    try privateProviderExtrasAreNotSearched();
    try corruptContentFences();
    try missingAssistantFencesOnlyInScannedRange();
}

test "bundled SQLite FTS5 supports descending bounded reads over combined terms under the Store connection policy" {
    const sqlite = @import("../sqlite.zig");
    const c = sqlite.c;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const database = storage.sqliteDatabase();
    try sqlite.exec(database, "CREATE VIRTUAL TABLE temp.corpus USING fts5(body, linked)");
    try sqlite.exec(database, "INSERT INTO temp.corpus(rowid,body) VALUES (1,'parser regression'),(2,'parser only'),(3,'Regression Parser'),(4,'parser regression'),(5,'parser regression')");
    const statement = try sqlite.prepare(database, "SELECT rowid FROM temp.corpus WHERE corpus MATCH ?1 AND rowid<?2 ORDER BY rowid DESC LIMIT 2");
    defer _ = c.sqlite3_finalize(statement);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_text(statement, 1, "\"parser\" AND \"regression\"", -1, null));
    for ([_]struct { upper: i64, expected: []const i64 }{
        .{ .upper = 5, .expected = &.{ 4, 3 } },
        .{ .upper = 3, .expected = &.{1} },
        .{ .upper = 1, .expected = &.{} },
    }) |page| {
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_int64(statement, 2, page.upper));
        for (page.expected) |key| {
            try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
            try std.testing.expectEqual(key, c.sqlite3_column_int64(statement, 0));
        }
        try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(statement));
        try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_SORT, 0));
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_reset(statement));
    }
    try sqlite.exec(database, "INSERT INTO temp.corpus(rowid,body,linked) VALUES (6,'message_agent','description'),(7,'read_transcript','description')");
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_text(statement, 1, "body:\"parser\" OR linked:description", -1, null));
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_int64(statement, 2, 7));
    for ([_]i64{ 6, 5 }) |key| {
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
        try std.testing.expectEqual(key, c.sqlite3_column_int64(statement, 0));
    }
    try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(statement));
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_SORT, 0));
}

test "corpus search returns a person's exact admission once and keeps a cursor below later writes" {
    const api = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try configureTestSession(&storage, "corpus-first");
    const second = try configureTestSession(&storage, "corpus-second");
    try store_testing.submitTestMessageParts(&storage, &tmp, "corpus-old", first.slice(), &.{
        .{ .bytes = "amber first" }, .{ .bytes = "old quartz" },
    });
    const applied = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleItemsForTesting(&storage, &tmp, applied, &.{"{\"type\":\"message\",\"id\":\"ordinary-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"assistant amber quartz\"}]}"}, "assistant amber quartz");
    const message = "[pending](https://example.org/Amber/QUARTZ)";
    try submitTestMessage(&storage, &tmp, "corpus-new", "corpus-new", second.slice(), message);
    var archive: protocol.SessionArchiveCommand = .{ .archived = true };
    try archive.key.set("corpus-archive");
    try archive.session.set(first.slice());
    try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
    while (try storage.catchUpCorpus()) {}

    const out = try arena.create(api.Page);
    const request: api.Request = .{ .start = .{ .query = try api.Query.from("\"AMBER\" quartz"), .kinds = .initOne(.user), .limit = 1 } };
    try storage.searchSessions(&request, out);
    try std.testing.expect(out.status == .ready and out.count == 1 and out.next != null);
    try std.testing.expect(out.hits[0].session.eql(second.slice()));
    try std.testing.expectEqualStrings(message, out.hits[0].witnesses[0].snippet.slice());
    const token = out.next.?;
    try submitTestMessage(&storage, &tmp, "corpus-later", "corpus-later", second.slice(), "later amber quartz");
    while (try storage.catchUpCorpus()) {}
    try storage.searchSessions(&.{ .continue_from = token }, out);
    try std.testing.expect(out.status == .ready and out.count == 1 and out.next == null);
    const hit = &out.hits[0];
    try std.testing.expect(hit.session.eql(first.slice()) and hit.archived);
    try std.testing.expectEqual(@as(u8, 2), hit.witness_count);
    try std.testing.expectEqual(@as(?u32, 0), hit.witnesses[0].part);
    try std.testing.expectEqual(@as(?u32, 1), hit.witnesses[1].part);
    const activity = try arena.create(protocol.ActivityFacts);
    try storage.activityPage(&.{ .session = first, .kinds = .initOne(.admission) }, activity);
    try std.testing.expectEqual(@as(usize, 1), activity.count);
    try std.testing.expectEqual(activity.items[0].position, hit.position);
    try std.testing.expectEqual(activity.items[0].ordinal, hit.ordinal);

    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("quartz"), .archive = .archived, .kinds = .initOne(.assistant) } }, out);
    try std.testing.expect(out.status == .ready and out.count == 1 and out.hits[0].session.eql(first.slice()));
    try std.testing.expectEqualStrings("assistant amber quartz", out.hits[0].witnesses[0].snippet.slice());
}

test "corpus search keeps partial large publications invisible and resumes them after Store reopen" {
    const api = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    var open = true;
    defer if (open) storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = try configureTestSession(&storage, "corpus-large-session");
    const text = try arena.alloc(u8, 300 * 1024);
    @memset(text, 'x');
    @memcpy(text[0.."firsttoken ".len], "firsttoken ");
    @memcpy(text[text.len - " lasttoken".len ..], " lasttoken");
    try submitTestMessage(&storage, &tmp, "corpus-large", "corpus-large", session.slice(), text);
    const request: api.Request = .{ .start = .{ .query = try api.Query.from("firsttoken lasttoken") } };
    const out = try arena.create(api.Page);
    try std.testing.expect(try storage.catchUpCorpus());
    try storage.searchSessions(&request, out);
    try std.testing.expect(out.status == .ready and out.catching_up and out.count == 0);

    try storage.close();
    open = false;
    try testingStore(&storage, &tmp, std.testing.io);
    open = true;
    while (try storage.catchUpCorpus()) {}
    try storage.searchSessions(&request, out);
    try std.testing.expect(out.status == .ready and !out.catching_up and out.count == 1);
    const hit = &out.hits[0];
    try std.testing.expect(hit.session.eql(session.slice()) and hit.witness_count == 2);
    try std.testing.expectEqual(@as(u64, 0), hit.witnesses[0].byte_offset);
    try std.testing.expect(hit.witnesses[1].byte_offset > 256 * 1024);
}

test "corpus search keeps the original Message address when a Session is retried" {
    const search = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store: Store = undefined;
    try testingStore(&store, &tmp, std.testing.io);
    defer store.close() catch unreachable;
    const session = try configureTestSession(&store, "corpus-retry-session");
    try submitTestMessage(&store, &tmp, "corpus-retry-input", "corpus-retry-input", session.slice(), "original amber");
    const attempt = (try store.admitNextModelAttempt(.{})).?.permit.binding;
    try store.settleModelAttemptFailure(attempt, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
    var retry: protocol.SessionRetryCommand = .{ .session = session, .retry_offer = attempt.turn_id };
    try retry.key.set("retry-original");
    try std.testing.expect(store.retrySession(&retry, .{}) == .accepted);
    const retried = (try store.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expect(retried.turn_id != attempt.turn_id);
    while (try store.catchUpCorpus()) {}

    const activity = try store_core.activityPageForTesting(&store, .{ .session = session, .kinds = .initOne(.admission) });
    try std.testing.expectEqual(@as(usize, 1), activity.count);
    const page = try std.testing.allocator.create(search.Page);
    defer std.testing.allocator.destroy(page);
    try store.searchSessions(&.{ .start = .{ .query = try search.Query.from("amber") } }, page);
    try std.testing.expect(page.status == .ready and page.count == 1 and page.next == null);
    try std.testing.expect(page.hits[0].session.eql(session.slice()) and page.hits[0].kind == .user);
    try std.testing.expectEqual(activity.items[0].position, page.hits[0].position);
    try std.testing.expectEqual(activity.items[0].ordinal, page.hits[0].ordinal);
}

fn publishLinkedCorpusCalls(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, peer: []const u8, count: usize) !protocol.Bounded(protocol.max_session_bytes) {
    const fixtures = @import("../tests.zig");
    var workspace: [protocol.max_workspace_bytes]u8 = undefined;
    var create = try completeConfiguration(key, "", try canonicalCwd(std.testing.io, &workspace), "model-a");
    create.configuration.tools = try .of(&.{ "message_agent", "read_transcript" });
    create.configuration.permission_mode.state = .value;
    try create.configuration.permission_mode.value.set("bypass");
    const session = (try storage.configure(&create, .{})).accepted.session;
    var input_key: [64]u8 = undefined;
    const input = try std.fmt.bufPrint(&input_key, "{s}-input", .{key});
    try submitTestMessage(storage, tmp, input, input, session.slice(), "go");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const arguments = [2][]const u8{
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"text\":\"hello\"}}", .{peer}),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\"}}", .{peer}),
    };
    var encoded: [2][]const u8 = undefined;
    for (arguments, &encoded) |argument, *quoted| {
        const text = try std.json.Stringify.valueAlloc(arena, argument, .{});
        quoted.* = text[1 .. text.len - 1];
    }
    const calls = try arena.alloc(fixtures.TestingCall, count);
    for (calls, 0..) |*call, index| {
        const item = try std.fmt.allocPrint(arena, "linked-{d}", .{index});
        const tool = index % 2;
        call.* = .{
            .item_id = item,
            .name = if (tool == 0) "message_agent" else "read_transcript",
            .encoded_call_id = item,
            .decoded_call_id = item,
            .encoded_arguments = encoded[tool],
            .decoded_arguments = arguments[tool],
        };
    }
    try fixtures.settleCallsForTesting(storage, tmp, binding, key, calls);
    return session;
}

fn setCorpusPeerLabel(storage: *Store, peer: []const u8, key: []const u8, label: ?[]const u8) !void {
    var command: @import("../../wire_request.zig").ConfigureCommand = .{};
    try command.key.set(key);
    try command.session.set(peer);
    if (label) |text| {
        command.configuration.label.state = .value;
        try command.configuration.label.value.set(text);
    } else command.configuration.label.state = .explicit_null;
    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
}

fn expectCorpusDescription(storage: *Store, hit: *const @import("../../session_search.zig").Hit, expected_word: []const u8) !void {
    var request: protocol.ActivityPage = .{
        .position = hit.position - 1,
        .kinds = .initOne(.call),
        .limit = 1,
    };
    try request.session.set(hit.session.slice());
    const page = try store_core.activityPageForTesting(storage, request);
    try std.testing.expectEqual(@as(usize, 1), page.count);
    try std.testing.expectEqual(hit.position, page.items[0].position);
    try std.testing.expectEqual(hit.ordinal, page.items[0].ordinal);
    const description = page.items[0].value.call.description orelse return error.TestUnexpectedResult;
    const witness = &hit.witnesses[hit.witness_count - 1];
    try std.testing.expectEqual(@as(@TypeOf(witness.field), .description), witness.field);
    try std.testing.expectEqual(@as(?u32, null), witness.part);
    try std.testing.expectEqualStrings(witness.snippet.slice(), description.slice()[@intCast(witness.byte_offset)..][0..witness.snippet.len]);
    for (witness.highlights.slice()) |range| {
        if (std.ascii.eqlIgnoreCase(expected_word, witness.snippet.slice()[range.offset..][0..range.length])) break;
    } else return error.TestUnexpectedResult;
}

test "corpus search reads current linked call descriptions across label edits and older pages" {
    const api = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const peer = try configureTestSession(&storage, "corpus-linked-peer");
    const sender = try publishLinkedCorpusCalls(&storage, &tmp, "corpus-linked-source", peer.slice(), 2);
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-initial", "unused Amber");
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-prechange", "unused Beryl");
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-preclear", null);
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-first", "steady Cinnabar");
    while (try storage.catchUpCorpus()) {}
    const page = try std.testing.allocator.create(api.Page);
    defer std.testing.allocator.destroy(page);
    const call_only: api.Kinds = .initOne(.call);
    for ([_][]const u8{ "amber", "beryl" }) |word| {
        try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(word), .kinds = call_only } }, page);
        try std.testing.expect(page.status == .ready and page.count == 0);
    }
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("cinnabar"), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 2);
    var newer: u64 = 0;
    var older: u64 = 0;
    for (page.hits[0..page.count], 0..) |*hit, index| {
        try std.testing.expect(hit.session.eql(sender.slice()));
        try expectCorpusDescription(&storage, hit, "cinnabar");
        if (index == 0) newer = hit.position else older = hit.position;
    }
    try std.testing.expect(older < newer);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("steady"), .kinds = call_only, .limit = 1 } }, page);
    try std.testing.expect(page.count == 1 and page.hits[0].position == newer);
    const cursor = page.next orelse return error.TestUnexpectedResult;
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-new-label", "steady Émeraude");
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("cinnabar"), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 0);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("ÉMERAUDE"), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 2);
    for (page.hits[0..page.count]) |*hit| try expectCorpusDescription(&storage, hit, "ÉMERAUDE");
    const later = try publishLinkedCorpusCalls(&storage, &tmp, "corpus-linked-later", peer.slice(), 2);
    while (try storage.catchUpCorpus()) {}
    try storage.searchSessions(&.{ .continue_from = cursor }, page);
    try std.testing.expect(page.status == .ready and page.count == 1 and page.next == null);
    try std.testing.expect(page.hits[0].session.eql(sender.slice()) and page.hits[0].position == older);
    try expectCorpusDescription(&storage, &page.hits[0], "steady");
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("read Émeraude"), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 2);
    try std.testing.expect(page.hits[0].session.eql(later.slice()));
    for (page.hits[0..page.count]) |*hit| {
        try std.testing.expectEqual(@as(u8, 2), hit.witness_count);
        try std.testing.expectEqual(@as(api.Field, .name), hit.witnesses[0].field);
        try expectCorpusDescription(&storage, hit, "Émeraude");
    }
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-clear", null);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("steady"), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 0);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(peer.slice()), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 4);
    for (page.hits[0..page.count]) |*hit| try expectCorpusDescription(&storage, hit, peer.slice());
    try setCorpusPeerLabel(&storage, peer.slice(), "corpus-linked-after-clear", "Obsidian");
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("obsidian"), .kinds = call_only } }, page);
    try std.testing.expect(page.status == .ready and page.count == 4);
    for (page.hits[0..page.count]) |*hit| try expectCorpusDescription(&storage, hit, "obsidian");
}

test "corpus search bounds dense linked calls on pages with no hits" {
    const api = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const peer = try configureTestSession(&storage, "corpus-dense-peer");
    for (0..9) |index| {
        var key: [32]u8 = undefined;
        _ = try publishLinkedCorpusCalls(&storage, &tmp, try std.fmt.bufPrint(&key, "corpus-dense-{d}", .{index}), peer.slice(), 16);
    }
    while (try storage.catchUpCorpus()) {}
    const page = try std.testing.allocator.create(api.Page);
    defer std.testing.allocator.destroy(page);
    const request: api.Request = .{ .start = .{ .query = try api.Query.from("absent-quartz"), .kinds = .initOne(.call) } };
    const before = storage.testing_content_work.rounds;
    try storage.searchSessions(&request, page);
    try std.testing.expect(page.status == .ready and page.count == 0);
    try std.testing.expectEqual(@as(u16, 128 * 3), storage.testing_content_work.rounds - before);
    const cursor = page.next orelse return error.TestUnexpectedResult;
    const before_next = storage.testing_content_work.rounds;
    try storage.searchSessions(&.{ .continue_from = cursor }, page);
    try std.testing.expect(page.status == .ready and page.count == 0 and page.next == null);
    try std.testing.expectEqual(@as(u16, 16 * 3), storage.testing_content_work.rounds - before_next);
}

test "corpus search lists every Session whose label holds every word ahead of Activity, paging both" {
    const api = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const named = try configureTestSession(&storage, "label-named");
    const other = try configureTestSession(&storage, "label-other");
    const archived = try configureTestSession(&storage, "label-archived");
    try setCorpusPeerLabel(&storage, named.slice(), "label-named-name", "Schema cleanup");
    try setCorpusPeerLabel(&storage, other.slice(), "label-other-name", "Release notes");
    try setCorpusPeerLabel(&storage, archived.slice(), "label-archived-name", "Old schema CLEANUP");
    var archive: protocol.SessionArchiveCommand = .{ .archived = true };
    try archive.key.set("label-archive");
    try archive.session.set(archived.slice());
    try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
    try submitTestMessage(&storage, &tmp, "label-message", "label-message", other.slice(), "the schema cleanup plan");
    while (try storage.catchUpCorpus()) {}

    const out = try arena.create(api.Page);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("cleanup schema") } }, out);
    try std.testing.expect(out.status == .ready);
    try std.testing.expectEqual(@as(u8, 3), out.count);
    const kinds = [_]api.Kind{ .label, .label, .user };
    const sessions = [_][]const u8{ archived.slice(), named.slice(), other.slice() };
    for (kinds, sessions, out.hits[0..3]) |kind, session, *hit| {
        try std.testing.expectEqual(kind, hit.kind);
        try std.testing.expect(hit.session.eql(session));
    }
    const name = &out.hits[1];
    try std.testing.expectEqualStrings("Schema cleanup", name.session_label.?.slice());
    try std.testing.expectEqual(@as(u8, 2), name.witness_count);
    try std.testing.expectEqual(api.Field.label, name.witnesses[0].field);
    try std.testing.expectEqualStrings("Schema cleanup", name.witnesses[0].snippet.slice());
    try std.testing.expectEqualSlices(api.Highlight, &.{ .{ .offset = 0, .length = 6 }, .{ .offset = 7, .length = 7 } }, name.witnesses[0].highlights.slice());
    const activity = try arena.create(protocol.ActivityFacts);
    try storage.activityPage(&.{ .session = named, .direction = .backward, .limit = 1 }, activity);
    try std.testing.expectEqual(activity.items[0].position, name.position);

    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("schema"), .archive = .active, .kinds = .initOne(.label) } }, out);
    try std.testing.expect(out.count == 1 and out.hits[0].session.eql(named.slice()) and out.next == null);

    for ([_]?api.Kinds{ null, .initOne(.label) }) |only| {
        const expected: []const api.Kind = if (only == null) &.{ .label, .label, .user } else &.{ .label, .label };
        var request: api.Request = .{ .start = .{ .query = try api.Query.from("schema cleanup"), .limit = 1, .kinds = only orelse .full } };
        var listed: usize = 0;
        while (true) {
            try storage.searchSessions(&request, out);
            for (out.hits[0..out.count]) |*hit| {
                try std.testing.expect(listed < expected.len and hit.kind == expected[listed] and hit.session.eql(sessions[listed]));
                listed += 1;
            }
            request = .{ .continue_from = out.next orelse break };
        }
        try std.testing.expectEqual(expected.len, listed);
    }

    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("schema"), .kinds = .initOne(.user) } }, out);
    try std.testing.expect(out.count == 1 and out.hits[0].kind == .user);
    const Typed = struct { query: []const u8, count: u8 };
    for ([_]Typed{
        .{ .query = "schema clea", .count = 3 },
        .{ .query = "sche", .count = 3 },
        .{ .query = "schema clea ", .count = 0 },
        .{ .query = "sche cleanup", .count = 0 },
    }) |typed| {
        try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(typed.query) } }, out);
        try std.testing.expectEqual(typed.count, out.count);
    }
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("schema clea") } }, out);
    try std.testing.expectEqualSlices(api.Highlight, &.{ .{ .offset = 0, .length = 6 }, .{ .offset = 7, .length = 4 } }, out.hits[1].witnesses[0].highlights.slice());
}

const CorpusDamage = enum {
    entry,
    content,
    private,
    part,
    payload,
    shortened,
    truncated,
    session,
    call,
    name,
    action,

    fn sql(damage: CorpusDamage) [:0]const u8 {
        return switch (damage) {
            .entry => "DELETE FROM conversation_entry WHERE session_ref=?1 AND entry_kind=3",
            .content => "DELETE FROM content WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1)",
            .private => "UPDATE content SET private=1 WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1)",
            .part => "DELETE FROM content_part WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1) AND ordinal=1",
            .payload => "UPDATE content SET payload=zeroblob(byte_length) WHERE content_id=(SELECT part_content_id FROM content_part JOIN admission USING(content_id) WHERE session_ref=?1 AND ordinal=1)",
            .shortened => "UPDATE content SET payload=substr(payload,1,7),byte_length=7 WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1)",
            .truncated => "UPDATE content SET payload=substr(payload,1,7) WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1)",
            .name => "UPDATE content SET form=1 WHERE content_id=(SELECT name_content_id FROM model_output_item WHERE session_ref=?1 AND call_ordinal=0)",
            .session => "DELETE FROM session WHERE session_ref=?1",
            .action => "DELETE FROM action_operation WHERE session_ref=?1",
            .call => "UPDATE model_output_item SET field_metadata=zeroblob(120) WHERE session_ref=?1 AND call_ordinal=0",
        };
    }
};

const CorpusPosition = enum { first, middle, last, partial, indexed };

fn checkCorpusDamage(damage: CorpusDamage, position: CorpusPosition, reopen: bool) !void {
    const api = @import("../../session_search.zig");
    const fixtures = @import("../tests.zig");
    const sql = store_testing.sqlite_only;
    errdefer std.debug.print("corpus damage {t}, {t}, reopen={}\n", .{ damage, position, reopen });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const good = try configureTestSession(&storage, "intact");
    const bad = try fixtures.configurePeerSender(&storage, "damaged");
    const text = try arena.allocator().alloc(u8, if (position == .partial) 600 * 1024 else "amber vanished".len);
    @memset(text, ' ');
    const call = damage == .call or damage == .action or damage == .name;
    if (call) @memcpy(text[0..6], "prompt") else @memcpy(text[0.."amber vanished".len], "amber vanished");
    const model = if (damage == .entry or call) blk: {
        try submitTestMessage(&storage, &tmp, "prompt", "prompt", bad.slice(), if (call and position == .partial) text else "prompt");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        if (!call or position != .partial) try std.testing.expect(!try storage.catchUpCorpus());
        break :blk binding;
    } else null;
    if (position != .first) try submitTestMessage(&storage, &tmp, "older", "older", good.slice(), "amber older");
    switch (damage) {
        .entry => try store_testing.settleAnswerTestTurn(&storage, &tmp, model.?, "answer", &.{.{ .encoded = text, .decoded = text }}),
        .call, .action => {
            const message = try fixtures.messageCall(arena.allocator(), "send", .{ .id = good.slice(), .text = "hello" });
            try fixtures.settleCallsForTesting(&storage, &tmp, model.?, "linked", &.{message});
        },
        .name => try fixtures.settleCallsForTesting(&storage, &tmp, model.?, "named", &.{.{ .item_id = "read", .name = "message_reader", .encoded_call_id = "read", .decoded_call_id = "read", .encoded_arguments = "{}", .decoded_arguments = "{}" }}),
        .part, .payload => try store_testing.submitTestMessageParts(&storage, &tmp, "parts", bad.slice(), &.{ .{ .bytes = if (position == .indexed) "head" else text }, .{ .bytes = if (position == .indexed) text else "tail" } }),
        else => try submitTestMessage(&storage, &tmp, "lost", "lost", bad.slice(), text),
    }
    if (position != .last) try submitTestMessage(&storage, &tmp, "newer", "newer", good.slice(), "amber newer");
    if (position == .partial) {
        try std.testing.expect(try storage.catchUpCorpus());
        try std.testing.expect(try storage.catchUpCorpus());
    }
    if (position == .indexed) try std.testing.expect(!try storage.catchUpCorpus());
    switch (damage) {
        .truncated => {
            const c = @import("../sqlite.zig").c;
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON", null, null, null));
            defer _ = c.sqlite3_exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF", null, null, null);
            try sql.exec(&storage, damage.sql(), .{bad.slice()});
        },
        .content, .session, .action => try sql.withoutForeignKeys(&storage, damage.sql(), .{bad.slice()}),
        else => try sql.exec(&storage, damage.sql(), .{bad.slice()}),
    }
    try std.testing.expectEqual(1, @import("../sqlite.zig").c.sqlite3_changes(storage.sqliteDatabase()));
    if (reopen) {
        try storage.close();
        try testingStore(&storage, &tmp, std.testing.io);
    }
    if (position != .indexed) {
        try std.testing.expect(!try storage.catchUpCorpus());
        try storage.close();
        try testingStore(&storage, &tmp, std.testing.io);
    }
    const page = try arena.allocator().create(api.Page);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("amber") } }, page);
    try std.testing.expect(page.status == .ready and !page.catching_up and page.next == null);
    try std.testing.expectEqual(@as(u8, if (position == .first or position == .last) 1 else 2), page.count);
    for (page.hits[0..page.count]) |*hit| try std.testing.expect(hit.session.eql(good.slice()));
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(if (call) "message" else "vanished") } }, page);
    try std.testing.expectEqual(0, page.count);
    switch (damage) {
        .session => try std.testing.expect(!(try storage.inspectSessionForTesting(bad.slice())).found),
        .content, .part => {
            const id = try sql.queryU64(&storage, "SELECT admission_id FROM admission WHERE session_ref=?1", .{bad.slice()});
            try std.testing.expectError(error.ContentNotFound, storage.openPublicPart(bad.slice(), .{ .message = id }, 1, 0));
        },
        .name => {},
        .payload, .shortened, .truncated => {
            const result = try arena.allocator().create(protocol.ActivitySearchFacts);
            var request: protocol.ActivitySearch = .{ .session = bad };
            try request.query.set("tail");
            try std.testing.expectError(error.SessionDamaged, storage.searchActivity(&request, result));
        },
        else => try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, .{ .session = bad })),
    }
    try std.testing.expect(!storage.isFenced());
}

test "corpus damage skips a pending publication and finishes its batch durably" {
    for (std.enums.values(CorpusDamage)) |damage| {
        for ([_]CorpusPosition{ .first, .middle, .last, .partial }) |position| {
            for ([_]bool{ false, true }) |reopen| try checkCorpusDamage(damage, position, reopen);
        }
    }
}

test "corpus damage after indexing omits only the stale hit" {
    for (std.enums.values(CorpusDamage)) |damage| {
        for ([_]bool{ false, true }) |reopen| try checkCorpusDamage(damage, .indexed, reopen);
    }
}

test "corpus damage to a partly indexed publication or its progress leaves a healthy message searchable" {
    const api = @import("../../session_search.zig");
    const Damage = enum { deleted, replaced, outgrown, offset, at_end, field, field_past_max, chunk, chunk_past_max, past_last, encoding };
    for (std.enums.values(Damage)) |damage| for ([_]bool{ false, true }) |reopen| {
        errdefer std.debug.print("publication {t}, reopen={}\n", .{ damage, reopen });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "publication");
        const text = try std.testing.allocator.alloc(u8, 600 * 1024);
        defer std.testing.allocator.free(text);
        @memset(text, ' ');
        @memcpy(text[0.."amber".len], "amber");
        @memcpy(text[text.len - "ending".len ..], "ending");
        try submitTestMessage(&storage, &tmp, "long", "long", session.slice(), text);
        if (damage == .deleted or damage == .encoding) try submitTestMessage(&storage, &tmp, "short", "short", session.slice(), "amber short");
        try std.testing.expect(try storage.catchUpCorpus());
        try std.testing.expect(try storage.catchUpCorpus());
        switch (damage) {
            .offset => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_byte_offset=1<<40 WHERE slot=1", .{}),
            .at_end => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_byte_offset=614400 WHERE slot=1", .{}),
            .chunk => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_chunk=0 WHERE slot=1", .{}),
            .field => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_field=1 WHERE slot=1", .{}),
            .field_past_max => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_field=1<<32 WHERE slot=1", .{}),
            .chunk_past_max => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_chunk=1<<24 WHERE slot=1", .{}),
            .past_last => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_field=1,corpus_byte_offset=0 WHERE slot=1", .{}),
            .encoding => try store_testing.sqlite_only.exec(&storage, "UPDATE content SET payload=CAST(substr(payload,1,590000)||x'207461696E74FF6564'||substr(payload,590010) AS BLOB) WHERE byte_length=614400", .{}),
            .deleted, .replaced, .outgrown => try store_testing.sqlite_only.exec(&storage, "DELETE FROM corpus_publication WHERE key=(SELECT min(key) FROM corpus_publication WHERE session_ref=?1)", .{session.slice()}),
        }
        if (damage == .outgrown) {
            @memcpy(text[0.."amber longer".len], "amber longer");
            try submitTestMessage(&storage, &tmp, "longer", "longer", session.slice(), text);
        }
        if (damage == .replaced) try submitTestMessage(&storage, &tmp, "short", "short", session.slice(), "amber short");
        if (reopen) {
            try storage.close();
            try testingStore(&storage, &tmp, std.testing.io);
        }
        while (try storage.catchUpCorpus()) {}
        const page = try std.testing.allocator.create(api.Page);
        defer std.testing.allocator.destroy(page);
        try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("amber") } }, page);
        try std.testing.expectEqual(@as(u8, if (damage == .encoding) 2 else @intFromBool(damage != .chunk)), page.count);
        for ([_][]const u8{ "longer", "ending", "taint" }, [_]bool{ damage == .outgrown, damage != .deleted and damage != .replaced, false }) |word, found| {
            try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(word) } }, page);
            try std.testing.expectEqual(@intFromBool(found), page.count);
        }
        try std.testing.expectEqual(0, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM corpus_fts WHERE rowid<(SELECT min(key) FROM corpus_publication)*16777216", .{}));
    };
}

test "corpus damage to a later part removes the earlier part's chunks whatever count was saved" {
    const api = @import("../../session_search.zig");
    for ([_]bool{ false, true }) |forget| for ([_]bool{ false, true }) |reopen| {
        errdefer std.debug.print("forget={}, reopen={}\n", .{ forget, reopen });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "holder");
        const text = try std.testing.allocator.alloc(u8, 600 * 1024);
        defer std.testing.allocator.free(text);
        @memset(text, ' ');
        @memcpy(text[0.."amber".len], "amber");
        try store_testing.submitTestMessageParts(&storage, &tmp, "parts", session.slice(), &.{ .{ .bytes = text }, .{ .bytes = "tail" } });
        try submitTestMessage(&storage, &tmp, "next", "next", session.slice(), "later");
        try std.testing.expect(try storage.catchUpCorpus());
        const sql = store_testing.sqlite_only;
        try sql.exec(&storage, "UPDATE store SET corpus_field=1,corpus_byte_offset=0 WHERE slot=1", .{});
        if (forget) try sql.exec(&storage, "UPDATE store SET corpus_chunk=0 WHERE slot=1", .{});
        try sql.exec(&storage, "UPDATE content SET payload=zeroblob(byte_length) WHERE content_id=(SELECT part_content_id FROM content_part WHERE ordinal=1)", .{});
        if (reopen) {
            try storage.close();
            try testingStore(&storage, &tmp, std.testing.io);
        }
        while (try storage.catchUpCorpus()) {}
        const page = try std.testing.allocator.create(api.Page);
        defer std.testing.allocator.destroy(page);
        for ([_][]const u8{ "amber", "later" }, 0..) |word, found| {
            try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(word) } }, page);
            try std.testing.expectEqual(found, page.count);
        }
        try std.testing.expect(!storage.isFenced());
    };
}

test "corpus damage that empties the index queue leaves the next message searchable" {
    const api = @import("../../session_search.zig");
    const Queue = enum { unread, partial, partial_twice, partial_past_gap, indexed, uncounted, rebuilding };
    for (std.enums.values(Queue)) |queue| for ([_]bool{ false, true }) |reopen| {
        errdefer std.debug.print("queue {t}, reopen={}\n", .{ queue, reopen });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "queue");
        const text = try std.testing.allocator.alloc(u8, 600 * 1024);
        defer std.testing.allocator.free(text);
        @memset(text, ' ');
        @memcpy(text[0.."amber".len], "amber");
        try submitTestMessage(&storage, &tmp, "first", "first", session.slice(), text);
        try submitTestMessage(&storage, &tmp, "second", "second", session.slice(), text);
        switch (queue) {
            .unread => {},
            .partial => try std.testing.expect(try storage.catchUpCorpus()),
            .partial_twice, .partial_past_gap => {
                try std.testing.expect(try storage.catchUpCorpus());
                try store_testing.sqlite_only.exec(&storage, "DELETE FROM corpus_publication WHERE key=(SELECT min(key) FROM corpus_publication)", .{});
                try std.testing.expect(try storage.catchUpCorpus());
                if (queue == .partial_past_gap) try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_indexed=0 WHERE slot=1", .{});
            },
            .indexed, .uncounted => while (try storage.catchUpCorpus()) {},
            .rebuilding => try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_initial=2 WHERE slot=1", .{}),
        }
        try store_testing.sqlite_only.exec(&storage, "DELETE FROM corpus_publication", .{});
        if (queue == .uncounted) try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_chunk=NULL WHERE slot=1", .{});
        if (reopen) {
            try storage.close();
            try testingStore(&storage, &tmp, std.testing.io);
        }
        while (try storage.catchUpCorpus()) {}
        if (queue != .indexed and queue != .uncounted) try std.testing.expectEqual(0, try store_testing.sqlite_only.queryU64(&storage, "SELECT (SELECT count(*) FROM corpus_fts)+corpus_field+corpus_byte_offset+corpus_chunk FROM store WHERE slot=1", .{}));
        const page = try std.testing.allocator.create(api.Page);
        defer std.testing.allocator.destroy(page);
        for (0..2) |healthy| {
            try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("amber") } }, page);
            try std.testing.expectEqual(.ready, page.status);
            try std.testing.expectEqual(healthy, page.count);
            if (healthy == 1) break;
            try submitTestMessage(&storage, &tmp, "healthy", "healthy", session.slice(), "amber healthy");
            while (try storage.catchUpCorpus()) {}
        }
    };
}

test "corpus damage that skips a word before any text was read leaves the next message searchable" {
    const api = @import("../../session_search.zig");
    for ([_]bool{ false, true }) |queued| for ([_]bool{ false, true }) |reopen| {
        errdefer std.debug.print("queued={}, reopen={}\n", .{ queued, reopen });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "skip");
        try submitTestMessage(&storage, &tmp, "first", "first", session.slice(), "first");
        while (try storage.catchUpCorpus()) {}
        if (queued) {
            try submitTestMessage(&storage, &tmp, "next", "next", session.slice(), "amber");
        } else try store_testing.sqlite_only.exec(&storage, "DELETE FROM corpus_publication", .{});
        try store_testing.sqlite_only.exec(&storage, "UPDATE store SET corpus_skipping=1 WHERE slot=1", .{});
        if (reopen) {
            try storage.close();
            try testingStore(&storage, &tmp, std.testing.io);
        }
        if (!queued) try submitTestMessage(&storage, &tmp, "next", "next", session.slice(), "amber");
        while (try storage.catchUpCorpus()) {}
        const page = try std.testing.allocator.create(api.Page);
        defer std.testing.allocator.destroy(page);
        try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("amber") } }, page);
        try std.testing.expectEqual(.ready, page.status);
        try std.testing.expectEqual(1, page.count);
    };
}

test "a damaged index row leaves out its own message, and later messages stay searchable" {
    const api = @import("../../session_search.zig");
    for ([_][:0]const u8{
        "UPDATE corpus_publication SET kind=0 WHERE key=1",
        "UPDATE corpus_publication SET kind=99 WHERE key=1",
        "UPDATE corpus_publication SET kind=-9223372036854775808 WHERE key=1",
        "UPDATE corpus_publication SET position=0 WHERE key=1",
        "UPDATE corpus_publication SET position=2 WHERE key=1",
        "UPDATE corpus_publication SET position=3 WHERE key=1",
        "UPDATE corpus_publication SET key=549755813886 WHERE key=1",
        "UPDATE corpus_publication SET key=549755813885 WHERE key=1",
        "UPDATE corpus_publication SET key=-1 WHERE key=1",
        "UPDATE corpus_publication SET key=9223372036854775807 WHERE key=1",
        "UPDATE corpus_fts SET field=99 WHERE rowid IN (SELECT rowid FROM corpus_fts ORDER BY rowid LIMIT 1)",
        "UPDATE corpus_fts SET byte_offset=-1 WHERE rowid IN (SELECT rowid FROM corpus_fts ORDER BY rowid LIMIT 1)",
    }) |damage| for ([_]bool{ false, true }) |indexed| {
        if (!indexed and std.mem.indexOf(u8, damage, "corpus_fts") != null) continue;
        errdefer std.debug.print("indexed={} {s}\n", .{ indexed, damage });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "publication");
        try submitTestMessage(&storage, &tmp, "text", "text", session.slice(), "amber");
        if (indexed) try std.testing.expect(!try storage.catchUpCorpus());
        try store_testing.sqlite_only.exec(&storage, damage, .{});
        try submitTestMessage(&storage, &tmp, "later", "later", session.slice(), "amber later");
        try submitTestMessage(&storage, &tmp, "last", "last", session.slice(), "amber last");
        while (try storage.catchUpCorpus()) {}
        const page = try std.testing.allocator.create(api.Page);
        defer std.testing.allocator.destroy(page);
        try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("amber") } }, page);
        try std.testing.expectEqual(.ready, page.status);
        try std.testing.expectEqual(2, page.count);
        try std.testing.expectEqualStrings("amber last", page.hits[0].witnesses[0].snippet.slice());
        try std.testing.expectEqualStrings("amber later", page.hits[1].witnesses[0].snippet.slice());
        try std.testing.expect(page.next == null and !page.catching_up);
        try std.testing.expect(!storage.isFenced());
    };
}

test "corpus damage in a Session label omits its metadata and label hits" {
    const api = @import("../../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "label");
    try submitTestMessage(&storage, &tmp, "text", "text", session.slice(), "amber");
    try std.testing.expect(!try storage.catchUpCorpus());
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET label=CAST(x'616D62657220FF' AS TEXT) WHERE session_ref=?1", .{session.slice()});
    const page = try std.testing.allocator.create(api.Page);
    defer std.testing.allocator.destroy(page);
    try storage.searchSessions(&.{ .start = .{ .query = try api.Query.from("amber") } }, page);
    try std.testing.expect(page.status == .ready and page.count == 0 and page.next == null);
    try std.testing.expect(!storage.isFenced());
}
