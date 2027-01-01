const opening = @import("opening.zig");
const std = @import("std");
const platform = @import("../store_path.zig");
const tool_defs = @import("../tools.zig");
const named_scratch = @import("../named_scratch.zig");
const protocol = @import("../protocol.zig");
const isBounded = @import("../bounded.zig").isBounded;
const Bounded = @import("../bounded.zig").Bounded;
const session_id = @import("../session_id.zig");
const action_domain = @import("domain/action.zig");
const change_ring = @import("../change_ring.zig");
const store_slice = @import("../store_slice.zig");
const session_state = @import("../session_state.zig");
const wire_request = @import("../wire_request.zig");
const command_input = @import("../command_input.zig");
const output_format = @import("../output_format.zig");
const output_decode = @import("../output_decode.zig");
const store_core = @import("Store.zig");
const rsql = @import("rsql.zig");
const catalog = @import("catalog.zig");
const sqlite = @import("sqlite.zig");
const store_check = @import("store_check.zig");
const mysql_testing = @import("mysql_testing.zig");
const mysql_dialect_check = @import("mysql_dialect_check.zig");
const required_engines = @import("wire/required_engines.zig");
const Store = store_core.Store;
pub const engineOf = store_core.Lane.engineOf;
const command_domain = @import("domain/command.zig");
const historical_domain = @import("domain/historical.zig");
const replay_binding = @import("../replay_binding.zig");
const model_settlement_domain = @import("domain/model_settlement.zig");
const AttemptBinding = store_core.AttemptBinding;
const OutputItemKind = historical_domain.OutputItemKind;
const ValidatedOutput = model_settlement_domain.ValidatedOutput;

pub const served_content = struct {
    pub const id = @import("domain/content.zig").entryContentSql("e", "item");
    pub const entries = "conversation_entry e LEFT JOIN model_output_item item ON item.operation_id=e.source_operation_id AND item.item_ordinal=e.source_item_ordinal";
    pub const ids = "SELECT " ++ id ++ " FROM " ++ entries;
};

pub const session_changes: []const u8 = blk: {
    const settings = @import("../session_settings.zig");
    break :blk "WITH RECURSIVE " ++ settings.revision_fields_cte ++ ", session_change AS (SELECT r.session_ref,r.revision," ++ settings.revisionFieldNameSql("f.bit") ++ " AS field,r.change_position AS position,NULL AS refused_operation_id FROM session_revision r " ++
        "JOIN revision_fields f ON (r.changed_fields/f.weight)%2=1 UNION ALL SELECT session_ref,revision,'reasoning_effort_refused',refused_position,refused_operation_id FROM session_revision WHERE refused_operation_id IS NOT NULL) ";
};

pub const OutputMetadataWriter = output_format.OutputMetadataWriter;
pub const action_value_backlog_limit = @import("domain/action_value.zig").max_pending;

pub const TestingPage = struct {
    page: historical_domain.RequestPage,
    store: *Store,

    const RequestPage = historical_domain.RequestPage;

    pub fn open(self: *TestingPage, store: *Store, binding: AttemptBinding) void {
        self.store = store;
        self.page.open(binding);
    }

    pub fn pageFor(self: *TestingPage, store: *Store) *RequestPage {
        self.store = store;
        return &self.page;
    }

    fn answer(self: *TestingPage, err: anytype) !void {
        if (err != error.PageRead) return err;
        return self.store.readRequestPage(&self.page);
    }

    pub fn settings(self: *TestingPage, out: *historical_domain.HistoricalSettings) !void {
        while (true) return self.page.settings(out) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn validateOutputsStep(self: *TestingPage) !bool {
        while (true) return self.page.validateOutputsStep() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn coverage(self: *TestingPage) !RequestPage.Coverage {
        while (!try self.validateOutputsStep()) {}
        while (true) return self.page.coverage() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn nextEntryStep(self: *TestingPage, after_position: u64, bytes_left: *usize, items_left: *usize) !RequestPage.EntryProgress {
        const bytes = bytes_left.*;
        const items = items_left.*;
        while (true) return self.page.nextEntryStep(after_position, bytes_left, items_left) catch |err| {
            try self.answer(err);
            bytes_left.* = bytes;
            items_left.* = items;
            continue;
        };
    }

    pub fn nextEntry(self: *TestingPage, after_position: u64) !?historical_domain.HistoricalEntry {
        while (!try self.validateOutputsStep()) {}
        while (true) {
            var bytes: usize = 64 * 1024;
            var items: usize = 1024;
            switch (try self.nextEntryStep(after_position, &bytes, &items)) {
                .pending => {},
                .ready => |entry| return if (entry) |value| value.* else null,
            }
        }
    }

    pub fn nextDeclaredTool(self: *TestingPage, declaration: *historical_domain.Declaration, out: *historical_domain.HistoricalTool) !bool {
        while (true) return self.page.nextDeclaredTool(declaration, out) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn nextProviderTool(self: *TestingPage, out: *historical_domain.HistoricalTool) !bool {
        while (true) return self.page.nextProviderTool(out) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn nextTool(self: *TestingPage, out: *historical_domain.HistoricalTool) !bool {
        while (true) return self.page.nextTool(out) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn turnStart(self: *TestingPage) !u64 {
        while (true) return self.page.turnStart() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn prefixSeal(self: *TestingPage) !?historical_domain.PrefixSeal {
        while (true) return self.page.prefixSeal() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn recordPrefixSeal(self: *TestingPage, seal: *const historical_domain.PrefixSeal) !void {
        while (true) return self.page.recordPrefixSeal(seal) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn openOutput(self: *TestingPage, position: u64) !historical_domain.HistoricalOutput {
        while (true) return self.page.openOutput(position) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn replayOutput(self: *TestingPage, entry: *const historical_domain.HistoricalEntry, request: replay_binding.Binding) !?historical_domain.HistoricalOutput {
        while (true) return self.page.replayOutput(entry, request) catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn nextOutputPart(self: *TestingPage) !?historical_domain.HistoricalPart {
        while (true) return self.page.nextOutputPart() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn openMessage(self: *TestingPage, input: historical_domain.HistoricalInput) !void {
        try self.page.openMessage(input);
    }

    pub fn nextMessagePart(self: *TestingPage) !?historical_domain.HistoricalInputPart {
        while (true) return self.page.nextMessagePart() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn nextToolResult(self: *TestingPage) !?historical_domain.HistoricalToolResult {
        while (true) return self.page.nextToolResult() catch |err| {
            try self.answer(err);
            continue;
        };
    }

    pub fn openContent(self: *TestingPage, reference: historical_domain.HistoricalContent, out: *TestingReader) !void {
        out.store = self.store;
        return self.page.openContent(reference, &out.reader);
    }

    pub fn expectTools(self: *TestingPage, ahead: RequestPage.ToolsAhead) void {
        self.page.expectTools(ahead);
    }

    pub fn currentDeclaration(self: *const TestingPage) ?historical_domain.Declaration {
        return self.page.currentDeclaration();
    }

    pub fn admissionPosition(self: *const TestingPage) u64 {
        return self.page.admissionPosition();
    }

    pub fn resumeKeys(self: *const TestingPage) historical_domain.Keys {
        return self.page.resumeKeys();
    }

    pub fn outstandingReaders(self: *const TestingPage) usize {
        return self.page.outstandingReaders();
    }

    pub fn isActive(self: *const TestingPage) bool {
        return self.page.isActive();
    }

    pub fn ownsContent(self: *TestingPage, content: historical_domain.HistoricalContent) bool {
        return self.page.ownsContent(content);
    }

    pub fn bindingMatches(self: *const TestingPage, expected: AttemptBinding) bool {
        return self.page.bindingMatches(expected);
    }

    pub fn ownsSettings(self: *TestingPage, frozen: *const historical_domain.HistoricalSettings) bool {
        return self.page.ownsSettings(frozen);
    }

    pub fn close(self: *TestingPage) void {
        self.page.close();
    }
};

pub const TestingReader = struct {
    reader: historical_domain.HistoricalReader,
    store: *Store,

    pub fn read(self: *TestingReader, start: u64, destination: []u8) !usize {
        while (true) return self.reader.read(start, destination) catch |err| {
            if (err != error.PageRead) return err;
            try self.store.readRequestPage(self.reader.view);
            continue;
        };
    }

    pub fn usable(self: *const TestingReader) bool {
        return self.reader.usable();
    }

    pub fn ownedBy(self: *const TestingReader, page: *TestingPage) bool {
        return self.reader.ownedBy(&page.page);
    }

    pub fn close(self: *TestingReader) void {
        self.reader.close();
    }
};
pub const offeredSetSql = @import("domain/tool_set.zig").offeredSetSql;

pub fn hostToolRecordsWith(comptime extra: []const tool_defs.Record) [tool_defs.built_in_tool_set.records.len + extra.len]tool_defs.Record {
    var records: [tool_defs.built_in_tool_set.records.len + extra.len]tool_defs.Record = undefined;
    @memcpy(records[0..tool_defs.built_in_tool_set.records.len], tool_defs.built_in_tool_set.records);
    @memcpy(records[tool_defs.built_in_tool_set.records.len..], extra);
    sortHostToolRecords(&records);
    return records;
}

pub fn sortHostToolRecords(records: []tool_defs.Record) void {
    std.mem.sort(tool_defs.Record, records, {}, struct {
        fn lessThan(_: void, left: tool_defs.Record, right: tool_defs.Record) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.lessThan);
}

pub fn hasHostTool(storage: *Store, name: []const u8) !bool {
    var saved = (try storage.readHostToolSet(std.testing.allocator)) orelse return false;
    defer saved.deinit(std.testing.allocator);
    return saved.toolSet().find(name) != null;
}

pub fn testingStoreToolSet(storage: *Store, tmp: *std.testing.TmpDir, io: std.Io, host_tool_set: ?*const tool_defs.HostToolSet) !void {
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    return opening.openTarget(storage, io, .{ .sqlite = database }, root, .{ .host_tool_set = host_tool_set });
}

pub fn testingSqliteStore(storage: *Store, tmp: *std.testing.TmpDir, io: std.Io) !void {
    return openSqlite(storage, tmp, io, .{});
}

fn defaultRoutes(served: *const protocol.Served) bool {
    const defaults = (TestingStoreOptions{}).served;
    if (served.configured.len != 0 or served.len != defaults.len) return false;
    for (served.items(), defaults.items()) |actual, expected| if (!std.meta.eql(actual, expected)) return false;
    return true;
}

fn openSqlite(storage: *Store, tmp: *std.testing.TmpDir, io: std.Io, options: TestingStoreOptions) !void {
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    const selector = options.identity orelse root;
    const default = options.host_tool_set == &tool_defs.built_in_tool_set and defaultRoutes(&options.served);
    if (default) if (tmp.dir.statFile(io, "store.sqlite3", .{})) |_| {} else |err| switch (err) {
        error.FileNotFound => try copyTemplate(tmp, io, database, selector),
        else => return err,
    };
    var mismatch: @import("schema.zig").IdentityMismatch = .{};
    return opening.openTarget(storage, io, .{ .sqlite = database }, selector, .{ .served = options.served, .host_tool_set = options.host_tool_set, .testing_fail_after = options.fail_after, .identity_mismatch = &mismatch }) catch |err| {
        std.debug.print("testing Store open failed: {s}, selector={s}, saved={s}\n", .{ @errorName(err), selector, mismatch.saved_selector.slice() });
        return err;
    };
}

const Template = struct {
    var state = std.atomic.Value(u8).init(0);
    var bytes: []const u8 = &.{};

    fn get(io: std.Io) ![]const u8 {
        while (true) switch (state.cmpxchgStrong(0, 1, .acquire, .acquire) orelse 0) {
            0 => break,
            1 => std.atomic.spinLoopHint(),
            else => return bytes,
        };
        errdefer state.store(0, .release);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
        var storage: Store = undefined;
        try opening.open(&storage, io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root}), root);
        try storage.close();
        bytes = try tmp.dir.readFileAlloc(io, "store.sqlite3", std.heap.page_allocator, .unlimited);
        state.store(2, .release);
        return bytes;
    }
};

fn copyTemplate(tmp: *std.testing.TmpDir, io: std.Io, database: []const u8, selector: []const u8) !void {
    try tmp.dir.writeFile(io, .{ .sub_path = "store.sqlite3", .data = try Template.get(io) });
    var path_buffer: [platform.max_database_path_bytes + 1]u8 = undefined;
    const path = (try std.fmt.bufPrint(&path_buffer, "{s}\x00", .{database}))[0..database.len :0];
    var connection: ?*sqlite.c.sqlite3 = null;
    defer _ = sqlite.c.sqlite3_close(connection);
    if (sqlite.c.sqlite3_open_v2(path, &connection, sqlite.c.SQLITE_OPEN_READWRITE, null) != sqlite.c.SQLITE_OK)
        return error.SqliteOpenFailed;
    const statement = try sqlite.prepare(connection.?, "UPDATE store SET store_selector=?1,store_id=lower(hex(randomblob(16)))");
    defer _ = sqlite.c.sqlite3_finalize(statement);
    try sqlite.bindText(statement, 1, selector);
    if (sqlite.c.sqlite3_step(statement) != sqlite.c.SQLITE_DONE or sqlite.c.sqlite3_changes(connection) != 1)
        return error.SqliteExecFailed;
}

pub const Engine = growth.Engine;

pub const SyncStall = @import("syncer.zig").Syncer.Stall;

pub const Case = struct {
    engine: Engine,
};

pub const history_rows = if (@import("unit_test_options").pr_ci) 512 else 10_000;

pub const HistoryStats = enum {
    stale,
    analyzed,

    pub fn beforeSeed(storage: *Store) !void {
        if (storage.kind() != .mysql) return;
        errdefer restore(storage);
        try mysql_testing.historyStatistics(storage, true);
        try mysql_testing.analyzeTables(storage);
    }

    pub const ActivityTables = mysql_testing.ActivityTables;

    pub fn restore(storage: *Store) void {
        if (storage.kind() == .mysql) mysql_testing.historyStatistics(storage, false) catch @panic("failed to restore table statistics defaults");
    }

    pub fn apply(stats: HistoryStats, storage: *Store) !void {
        if (stats == .stale) return;
        switch (storage.kind()) {
            .sqlite => try sqlite.exec(storage.sqliteDatabase(), "ANALYZE"),
            .mysql => try mysql_testing.analyzeTables(storage),
        }
    }
};

pub fn statisticsSay(storage: *Store, comptime table: []const u8, comptime said: mysql_testing.SaidStatistics) !void {
    if (storage.kind() == .mysql) try mysql_testing.statisticsSay(storage, table, said);
}

pub fn restoreStatistics(storage: *Store, comptime table: []const u8) void {
    if (storage.kind() == .mysql) mysql_testing.restoreStatistics(storage, table) catch @panic("failed to restore table statistics defaults");
}

pub const WorkBound = struct {
    ceiling: u64,
    allowance: u64,

    pub fn check(bound: WorkBound, case: *const Case, stats: HistoryStats, name: []const u8, small: u64, large: u64) !void {
        std.debug.print("work {s} {s} {s} {d} -> {d}\n", .{ @tagName(case.engine), @tagName(stats), name, small, large });
        try std.testing.expect(small > 0 and large > 0);
        try std.testing.expect(@max(small, large) <= bound.ceiling);
        try std.testing.expect(large <= small + bound.allowance);
    }
};

pub fn scopedPageSeeks(storage: *Store, args: @import("domain/session_list_read.zig").workspace_list_page.Args) !bool {
    const Page = @import("domain/session_list_read.zig").workspace_list_page;
    const c = sqlite.c;
    if (storage.kind() == .mysql) {
        var buffer: [8192]u8 = undefined;
        const plan = try mysql_testing.planStatement(storage, Page, .{ args.newest, Blob{ .bytes = &args.digest }, args.workspace, args.archive }, &buffer);
        return std.mem.indexOf(u8, plan, "Index range scan on o using session_workspace_list") != null and
            std.mem.indexOf(u8, plan, "0 < created_seq") != null and
            std.mem.indexOf(u8, plan, "Sort:") == null;
    }
    const statement = try sqlite.prepare(storage.sqliteDatabase(), "EXPLAIN QUERY PLAN " ++ Page.sql);
    defer _ = c.sqlite3_finalize(statement);
    try sqlite.bindArgs(statement, Page, &args, 0);
    var range = false;
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const detail = std.mem.span(c.sqlite3_column_text(statement, 3));
        if (std.mem.indexOf(u8, detail, "TEMP B-TREE") != null) return false;
        if (std.mem.indexOf(u8, detail, "session_workspace_list (workspace_digest=? AND created_seq>? AND created_seq<?)") != null) range = true;
    }
    return range;
}

pub const ReadWork = struct {
    storage: *Store = undefined,
    engine: Engine = undefined,
    before: u64 = 0,
    steps: u64 = 0,

    pub fn begin(self: *ReadWork, case: *const Case, storage: *Store) !void {
        self.* = .{ .storage = storage, .engine = case.engine };
        switch (self.engine) {
            .sqlite => sqlite.c.sqlite3_progress_handler(storage.sqliteDatabase(), 1, progress, self),
            .mysql => self.before = try mysql_testing.ActivityTables.reads(storage),
        }
    }

    pub fn finish(self: *ReadWork) !u64 {
        return switch (self.engine) {
            .sqlite => blk: {
                self.cancel();
                break :blk self.steps;
            },
            .mysql => try mysql_testing.ActivityTables.reads(self.storage) - self.before,
        };
    }

    pub fn cancel(self: *ReadWork) void {
        if (self.engine == .sqlite) sqlite.c.sqlite3_progress_handler(self.storage.sqliteDatabase(), 0, null, null);
    }

    fn progress(context: ?*anyopaque) callconv(.c) c_int {
        const self: *ReadWork = @ptrCast(@alignCast(context.?));
        self.steps += 1;
        return 0;
    }
};

pub const EngineName = required_engines.EngineName;
pub const parseRequiredEngines = required_engines.parse;

pub fn requiredEngines() !std.EnumSet(EngineName) {
    const Parsed = struct {
        var names: ?std.EnumSet(EngineName) = null;
    };
    if (Parsed.names) |names| return names;
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const names = try required_engines.fromEnviron(&environ);
    Parsed.names = names;
    return names;
}

pub fn forEachEngine(comptime run: anytype) !void {
    return forEachEngineWith(.{}, run);
}

pub fn forEachEngineWith(arguments: anytype, comptime run: anytype) !void {
    _ = try requiredEngines();
    inline for (comptime std.enums.values(Engine)) |engine| {
        if ((growth.engine == null or growth.engine.? == engine) and (engine != .mysql or try mysql_testing.available())) {
            var case: Case = .{ .engine = engine };
            @call(.auto, run, arguments ++ .{&case}) catch |err| {
                std.debug.print("conformance test failed on engine {s}\n", .{@tagName(engine)});
                return err;
            };
            if (engine == .mysql and growth.engine == null) mysql_dialect_check.conformancePassed();
        }
    }
}

pub fn testingStore(case: *const Case, storage: *Store, tmp: *std.testing.TmpDir, io: std.Io) !void {
    return testingStoreWith(case, storage, tmp, io, .{});
}

pub fn testingStoreLanes(case: *const Case, storage: *Store, tmp: *std.testing.TmpDir, io: std.Io) !void {
    return testingStoreWith(case, storage, tmp, io, .{ .lanes = switch (case.engine) {
        .mysql => store_core.compiled_lanes,
        .sqlite => 1,
    } });
}

pub const TestingStoreOptions = struct {
    fail_after: ?store_core.OpenOptions.Acquisition = null,
    host_tool_set: *const tool_defs.HostToolSet = &tool_defs.built_in_tool_set,
    identity: ?[]const u8 = null,
    served: protocol.Served = protocol.servedBuiltIns(.endpoint),
    lanes: u8 = 1,
};

pub const hostSchedule = mysql_testing.HostSchedule;
pub const openLiveMysql = mysql_testing.openLive;
pub const LaneMessage = store_core.LaneMessage;

pub const LaneStop = struct {
    command: command_input.SessionStopCommand = .{},
    cancelled: command_domain.CancellationBatch = undefined,
    job: store_core.Mutation(command_domain.StopSession) = undefined,

    pub fn enqueue(self: *LaneStop, lane: *store_core.Lane, session: []const u8) !void {
        try self.command.key.set("arriving-stop");
        try self.command.session.set(session);
        self.job = .{ .input = .ofStop(&self.command, &self.cancelled), .faults = .{}, .reply = .conflict };
        try std.testing.expect(try lane.enqueue(&self.job.loan, session, .fixture));
    }
};

pub fn openLiveMysqlLanes(storage: *Store, tmp: *std.testing.TmpDir) !void {
    if (store_core.compiled_lanes < 2 or !try mysql_testing.available()) return error.SkipZigTest;
    try testingStoreLanes(&.{ .engine = .mysql }, storage, tmp, std.testing.io);
}

pub fn interruptMysqlGroupOn(storage: *Store, lane: *store_core.Lane, id: u64) !void {
    try storage.queue().write(mysql_testing.insertHeld, lane, .{id});
    const engine = &engineOf(lane).mysql;
    try std.testing.expect(engine.inTransaction());
    try std.testing.expectEqual(.done, @import("os").socket.shutdown(engine.state.connection.fd, std.c.SHUT.RDWR));
}

pub fn openMysql(storage: *Store, tmp: *std.testing.TmpDir, io: std.Io, options: TestingStoreOptions) !void {
    var path_buffer: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const path = path_buffer[0..length];
    const name = try mysql_testing.acquireDatabase(path, io);
    return openMysqlDatabase(storage, io, std.mem.sliceTo(&name, 0), options.identity orelse path, options);
}

pub fn openMysqlDatabase(storage: *Store, io: std.Io, name: []const u8, selector: []const u8, options: TestingStoreOptions) !void {
    return openMysqlTarget(storage, io, try mysql_testing.target(name), selector, options);
}

pub fn openMysqlTarget(storage: *Store, io: std.Io, target: store_core.Target, selector: []const u8, options: TestingStoreOptions) !void {
    return opening.openTarget(storage, io, target, selector, .{ .served = options.served, .host_tool_set = options.host_tool_set, .testing_fail_after = options.fail_after, .testing_oracle = mysql_testing.touchOracle(), .lanes = options.lanes });
}

pub fn testingStoreWith(case: *const Case, storage: *Store, tmp: *std.testing.TmpDir, io: std.Io, options: TestingStoreOptions) !void {
    switch (case.engine) {
        .mysql => {
            try openMysql(storage, tmp, io, options);
            errdefer storage.close() catch unreachable;
            if (mysql_testing.neighbours != null) try mysql_testing.analyzeTables(storage);
        },
        .sqlite => return openSqlite(storage, tmp, io, options),
    }
}

pub const StoreFork = struct {
    mysql_name: Bounded(39) = .{},

    pub fn openForComparison(case: *const Case, source: *Store, source_tmp: *std.testing.TmpDir, dest: *Store, tmp: *std.testing.TmpDir) !void {
        try openCurrent(case, source, source_tmp, dest, tmp);
        errdefer dest.close() catch unreachable;
        try opening.deriveHeads(source);
    }

    pub fn openCurrent(case: *const Case, source: *Store, source_tmp: *std.testing.TmpDir, dest: *Store, tmp: *std.testing.TmpDir) !void {
        switch (case.engine) {
            .sqlite => _ = try open(case, source, source_tmp, dest, tmp),
            .mysql => {
                var root: [protocol.max_store_bytes]u8 = undefined;
                const selector = root[0..try source_tmp.dir.realPath(std.testing.io, &root)];
                const name = try mysql_testing.forkCurrent(source, tmp, std.testing.io);
                try openMysqlDatabase(dest, std.testing.io, std.mem.sliceTo(&name, 0), selector, .{});
            },
        }
    }

    pub fn open(case: *const Case, source: *Store, source_tmp: *std.testing.TmpDir, dest: *Store, tmp: *std.testing.TmpDir) !StoreFork {
        const io = std.testing.io;
        switch (case.engine) {
            .sqlite => {
                var path_buffer: [platform.max_database_path_bytes + 1]u8 = undefined;
                const prefix = try tmp.dir.realPath(io, &path_buffer);
                const suffix = "/store.sqlite3";
                const length = prefix + suffix.len;
                if (length >= path_buffer.len) return error.NameTooLong;
                @memcpy(path_buffer[prefix .. length + 1], suffix ++ "\x00");
                var database: ?*sqlite.c.sqlite3 = null;
                {
                    defer _ = sqlite.c.sqlite3_close(database);
                    if (sqlite.c.sqlite3_open_v2(path_buffer[0..length :0], &database, sqlite.c.SQLITE_OPEN_READWRITE | sqlite.c.SQLITE_OPEN_CREATE, null) != sqlite.c.SQLITE_OK)
                        return error.SqliteOpenFailed;
                    const backup = sqlite.c.sqlite3_backup_init(database, "main", source.sqliteDatabase(), "main") orelse return error.SqliteBackupFailed;
                    const copied = sqlite.c.sqlite3_backup_step(backup, -1);
                    if (sqlite.c.sqlite3_backup_finish(backup) != sqlite.c.SQLITE_OK or copied != sqlite.c.SQLITE_DONE)
                        return error.SqliteBackupFailed;
                }
                try openSqlite(dest, tmp, io, .{ .identity = source.storeId() });
                return .{};
            },
            .mysql => {
                var root: [protocol.max_store_bytes]u8 = undefined;
                const length = try tmp.dir.realPath(io, &root);
                var fork: StoreFork = .{};
                var buffer: [39]u8 = undefined;
                const name = try std.fmt.bufPrint(&buffer, "rui_history_{x:0>16}", .{std.hash.Wyhash.hash(0, root[0..length])});
                try fork.mysql_name.set(name);
                errdefer fork.remove();
                try mysql_dialect_check.cloneForTesting(mysql_testing.database(source), name);
                try mysql_testing.installBuiltFixture(io, name);
                const selector = root[0..try source_tmp.dir.realPath(io, &root)];
                try openMysqlDatabase(dest, io, name, selector, .{});
                return fork;
            },
        }
    }

    pub fn remove(self: StoreFork) void {
        if (self.mysql_name.slice().len != 0)
            mysql_dialect_check.dropCloneForTesting(self.mysql_name.slice()) catch @panic("remove MySQL test history");
    }
};

pub const baseline_sqlite_ddl: [:0]const u8 = @embedFile("migration_baseline.sqlite.sql");
pub const baseline_mysql_ddl: [:0]const u8 = @embedFile("migration_baseline.mysql.sql");
pub const baseline_rows: [:0]const u8 = @embedFile("migration_baseline_rows.sql");
pub const expected_rows: [:0]const u8 = @embedFile("migration_expected_rows.sql");
pub const expected_mysql_rows: [:0]const u8 = blk: {
    @setEvalBranchQuota(4 * expected_rows.len);
    const first = std.mem.indexOf(u8, expected_rows, ";\n").? + 2;
    if (!std.mem.startsWith(u8, expected_rows, "INSERT INTO content(")) @compileError("migration_expected_rows.sql starts with the content rows");
    break :blk @embedFile("migration_expected_content.mysql.sql") ++ expected_rows[first..];
};
comptime {
    if (rsql.fixtureTextError(baseline_rows)) |message| @compileError("migration_baseline_rows.sql: " ++ message);
    if (rsql.fixtureTextError(expected_rows)) |message| @compileError("migration_expected_rows.sql: " ++ message);
    if (rsql.fixtureTextError(expected_mysql_rows)) |message| @compileError("migration_expected_content.mysql.sql: " ++ message);
}

pub const fixture_text_cases = [_]struct { text: []const u8, refused: bool }{
    .{ .text = "SELECT count(*) FROM turn", .refused = false },
    .{ .text = "PRAGMA foreign_keys=OFF", .refused = true },
    .{ .text = "UPDATE turn SET note='PRAGMA temp VIEW sqlite_x AS TEXT'", .refused = false },
    .{ .text = "UPDATE turn SET note='it''s' WHERE pragma_count=1", .refused = true },
    .{ .text = "SELECT name FROM pragma_table_info('turn')", .refused = true },
    .{ .text = "SELECT count(*) FROM sqlite_schema", .refused = true },
    .{ .text = "DROP TABLE turn", .refused = true },
    .{ .text = "SELECT count(*) FROM content WHERE CAST(payload AS TEXT)='x'", .refused = true },
    .{ .text = "SELECT count(*) FROM content WHERE CAST(payload as text)='x'", .refused = true },
    .{ .text = "SELECT text AS label FROM turn", .refused = false },
    .{ .text = "SELECT temperature FROM turn", .refused = false },
    .{ .text = "SELECT a||b FROM turn", .refused = true },
    .{ .text = "SELECT a FROM turn -- note", .refused = true },
    .{ .text = "INSERT OR IGNORE INTO turn VALUES (1)", .refused = true },
    .{ .text = "SELECT unixepoch() FROM turn", .refused = true },
};

fn fixtureText(comptime text: [:0]const u8) [:0]const u8 {
    mysql_dialect_check.shadowPrepareFixture(comptime rsql.fixtureTemplate(text));
    return text;
}

pub fn expectApproval(expected: protocol.ActivityItem.ApprovalRequested, actual: protocol.ActivityItem.ApprovalRequested) !void {
    try std.testing.expectEqualStrings(expected.session.slice(), actual.session.slice());
    inline for (.{ "operation", "action", "call_ordinal" }) |name| try std.testing.expectEqual(@field(expected, name), @field(actual, name));
    inline for (.{ "tool", "server", "description" }) |name| {
        const left = @field(expected, name);
        const right = @field(actual, name);
        try std.testing.expectEqual(left == null, right == null);
        if (left) |text| try std.testing.expectEqualStrings(text.slice(), right.?.slice());
    }
}

pub fn attach(storage: *Store, parent: []const u8, child: []const u8) !void {
    const parent_birth = try queryU64(storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{parent});
    try exec(storage, "UPDATE session SET parent_ref=?1,parent_birth=?2 WHERE session_ref=?3", .{ parent, parent_birth, child });
    try exec(storage, "INSERT INTO session_child(sender_ref,sender_birth,child_ref,child_birth) SELECT p.session_ref,p.birth_id,c.session_ref,c.birth_id FROM session p JOIN session c ON c.parent_ref=p.session_ref WHERE p.session_ref=?1 AND c.session_ref=?2", .{ parent, child });
}

pub fn deliverChildEnding(storage: *Store, turn_id: u64, faults: store_core.Faults) !bool {
    return deliverChildEndingBound(storage, turn_id, null, faults);
}

pub fn deliverChildEndingBound(storage: *Store, turn_id: u64, captured: ?*const @import("domain/skills.zig").MessageCapture, faults: store_core.Faults) !bool {
    const positioned = "SELECT count(*) FROM session_inbox WHERE source_id=?1 AND kind='ending'";
    const before = try queryU64(storage, positioned, .{turn_id});
    try deliverMail(storage, captured, faults);
    return before < try queryU64(storage, positioned, .{turn_id});
}

const MessageCapture = @import("domain/skills.zig").MessageCapture;
const testing_live = @import("testing_live.zig");
pub const recoverOnRestart = testing_live.recoverOnRestart;

pub fn sendMessage(storage: *Store, binding: action_domain.ActionAttemptBinding, target: []const u8, captured: ?*const MessageCapture) !bool {
    const sent = try storage.sendAgentMessage(binding, target, .{});
    if (sent != .queued) return false;
    try deliverMail(storage, captured, .{});
    return 1 == try queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='succeeded'", .{binding.action_id});
}

pub fn deliverMail(storage: *Store, captured: ?*const MessageCapture, faults: store_core.Faults) !void {
    return testing_live.deliverCaptured(std.testing.allocator, storage, captured, faults);
}

pub fn deliverMailReading(storage: *Store, files: @import("domain/mail_capture.zig").Files, faults: store_core.Faults) !void {
    return testing_live.deliverMail(std.testing.allocator, storage, files, faults);
}

pub fn drainNoticedMail(storage: *Store) !void {
    return testing_live.deliverNoticedMail(std.testing.allocator, storage);
}

pub fn drainPeerMail(storage: *Store) !void {
    return deliverMail(storage, null, .{});
}

pub fn exec(storage: *Store, comptime sql: [:0]const u8, args: anytype) !void {
    _ = fixtureText(sql);
    if (storage.kind() == .mysql) try mysql_testing.exec(storage, sql, args) else try sqliteExec(storage.sqliteDatabase(), sql, args);
    if (comptime editsItems(sql)) try syncItemEntries(storage);
    if (comptime !std.mem.startsWith(u8, sql, "SELECT")) {
        storage.peerCommitted();
        try rederiveHeads(storage);
    }
}

fn editsItems(comptime sql: []const u8) bool {
    @setEvalBranchQuota(100 * sql.len + 10_000);
    if (std.mem.startsWith(u8, sql, "SELECT")) return false;
    for ([_][]const u8{ "INSERT INTO conversation_entry", "UPDATE conversation_entry", "DELETE FROM conversation_entry" }) |write| if (std.mem.startsWith(u8, sql, write)) return false;
    for ([_][]const u8{ "model_output_item", "action_operation" }) |table| if (std.mem.find(u8, sql, table) != null) return true;
    return false;
}

const item_entry_sync = [_][:0]const u8{
    "DELETE FROM conversation_entry WHERE entry_kind IN (3,6) AND NOT EXISTS(SELECT 1 FROM model_output_item i WHERE i.operation_id=conversation_entry.source_operation_id " ++
        "AND i.item_ordinal=conversation_entry.source_item_ordinal AND i.session_ref=conversation_entry.session_ref AND i.session_position=conversation_entry.session_position)",
    "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_operation_id,source_item_ordinal,recorded_at,item_omits_reasoning_text,item_part_count) " ++
        "SELECT i.session_ref,NULL,i.session_position,6,o.turn_id,i.operation_id,i.item_ordinal,1,0,0 " ++
        "FROM model_output_item i JOIN model_call o ON o.operation_id=i.operation_id WHERE NOT EXISTS(SELECT 1 FROM conversation_entry e " ++
        "WHERE e.session_ref=i.session_ref AND e.session_position=i.session_position)",
    "DELETE FROM conversation_entry WHERE entry_kind=7 AND NOT EXISTS(SELECT 1 FROM model_call o WHERE o.operation_id=conversation_entry.source_operation_id)",
    "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_operation_id,recorded_at) " ++
        "SELECT o.session_ref,NULL," ++ group_position ++ ",7,o.turn_id,o.operation_id,1 FROM model_call o WHERE o.resolution_code='tool_proposals' AND " ++ group_unplaced ++ " " ++
        "AND EXISTS(SELECT 1 FROM model_output_item c WHERE c.operation_id=o.operation_id AND c.item_kind=3) " ++
        "AND NOT EXISTS(SELECT 1 FROM conversation_entry e WHERE e.session_ref=o.session_ref AND e.session_position=" ++ group_position ++ ") " ++
        "AND NOT EXISTS(SELECT 1 FROM conversation_entry e WHERE e.source_operation_id=o.operation_id AND e.entry_kind=7)",
};

const group_calls_from = "FROM model_output_item c LEFT JOIN action_operation a ON a.parent_operation_id=c.operation_id AND a.call_ordinal=c.call_ordinal WHERE c.operation_id=o.operation_id AND c.item_kind=3";
const group_position = "(SELECT max(coalesce(c.acceptance_position,a.background_position,a.acceptance_position)) " ++ group_calls_from ++ ")";
const group_unplaced = "NOT EXISTS(SELECT 1 " ++ group_calls_from ++ " AND coalesce(c.acceptance_position,a.background_position,a.acceptance_position) IS NULL)";

pub fn syncItemEntries(storage: *Store) !void {
    inline for (item_entry_sync) |sql| {
        if (storage.kind() == .mysql) try mysql_testing.execWithoutForeignKeys(storage, sql, .{}) else try sqliteExec(storage.sqliteDatabase(), sql, .{});
    }
}

pub fn writeHeadForTesting(storage: *Store, session: []const u8, text: []const u8) !void {
    const sql = "UPDATE session_state SET detail=?1 WHERE session_ref=?2";
    const args = .{ text, session };
    if (storage.kind() == .mysql) try mysql_testing.exec(storage, sql, args) else try sqliteExec(storage.sqliteDatabase(), sql, args);
}

pub fn headForTesting(storage: *Store, arena: std.mem.Allocator, session: []const u8) !?[]const u8 {
    const table = try tableRows(storage, arena, "session_state");
    const ref_at = columnIndex(table.names, "session_ref");
    const detail_at = columnIndex(table.names, "detail");
    for (table.rows) |row| if (std.mem.eql(u8, row[ref_at].?, session)) return row[detail_at];
    return error.TestUnexpectedResult;
}

pub fn reloadIdentities(storage: *Store) !void {
    for (storage.lanes()) |*lane| try store_core.reloadIdentitiesForTesting(lane);
    try rederiveHeads(storage);
}

const history_totals_backfill = "UPDATE session_state SET " ++
    "history_entry_bytes=(SELECT coalesce(sum(c.byte_length),0) " ++ entry_totals_from ++ ")," ++
    "history_entry_parts=(SELECT count(*) " ++ entry_totals_from ++ " AND c.form<>0)," ++
    "history_item_bytes=(" ++ @import("domain/history_floor.zig").item_bytes_sql ++ " WHERE i.session_ref=session_state.session_ref)," ++
    "history_result_bytes=(SELECT coalesce(sum(c.byte_length),0) FROM model_call o JOIN model_output_item i ON i.operation_id=o.operation_id AND i.session_ref=o.session_ref AND i.item_kind=3 " ++
    "JOIN content c ON c.content_id=i.rejection_content_id WHERE o.session_ref=session_state.session_ref AND o.resolution_code IN ('answer','compacted','tool_proposals') AND i.acceptance_position IS NOT NULL)" ++
    "+(SELECT coalesce(sum(c.byte_length),0) " ++ background_totals_from ++ ")+(SELECT coalesce(sum(c.byte_length),0) " ++ result_totals_from ++ ")," ++
    "history_result_parts=(SELECT count(*) " ++ background_totals_from ++ " AND c.form<>0)+(SELECT count(*) " ++ result_totals_from ++ " AND c.form<>0)";

const entry_totals_from = "FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=session_state.session_ref AND e.entry_kind IN (1,2,4,5)";
const background_totals_from = "FROM action_operation a JOIN content c ON c.content_id=a.background_content_id WHERE a.session_ref=session_state.session_ref AND a.background_position IS NOT NULL";
const result_totals_from = "FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.session_ref=session_state.session_ref AND a.background_position IS NULL AND a.acceptance_position IS NOT NULL";

const first_parts_backfill = "UPDATE session_state SET first_parts_position=(SELECT min(p) FROM (" ++
    "SELECT e.session_position AS p FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=session_state.session_ref AND e.entry_kind=1 AND c.form<>0 " ++
    "UNION ALL SELECT a.background_position " ++ background_totals_from ++ " AND c.form<>0 UNION ALL SELECT a.acceptance_position " ++ result_totals_from ++ " AND c.form<>0) parts)";

const base_operation_backfill = "UPDATE session_state SET context_base_operation=(SELECT min(m.operation_id) FROM model_call m WHERE m.session_ref=session_state.session_ref " ++
    "AND m.admission_position=session_state.context_base_position AND m.purpose=1 AND m.resolution_code='compacted') WHERE context_base_position IS NOT NULL AND context_base_operation IS NULL";

fn rederiveHeads(storage: *Store) !void {
    if (storage.queue().lockedForTesting() or storage.isFenced()) return;
    const active = storage.lanes();
    var seen: [store_core.compiled_lanes]?i64 = undefined;
    for (active, seen[0..active.len]) |*lane, *saved| {
        saved.* = lane.hand_edits.seen;
        lane.hand_edits.left(engineOf(lane).totalChanges());
    }
    defer for (active, seen[0..active.len]) |*lane, saved| {
        lane.hand_edits.seen = saved;
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try rawExec(storage, "INSERT INTO session_state(session_ref,next_position,open_turn_id,open_operation_id,detail) " ++
        "SELECT s.session_ref,COALESCE((SELECT max(e.session_position) FROM conversation_entry e WHERE e.session_ref=s.session_ref),0)+1,NULL,NULL,?1 FROM session s WHERE NOT EXISTS(SELECT 1 FROM session_state x WHERE x.session_ref=s.session_ref)", .{session_state.detail.idle_text});
    const states = try tableRows(storage, arena, "session_state");
    const turns = try tableRows(storage, arena, "turn");
    const admissions = try tableRows(storage, arena, "admission");
    const input_ref_at = columnIndex(admissions.names, "session_ref");
    const bound_at = columnIndex(admissions.names, "turn_id");
    const ref_at = columnIndex(states.names, "session_ref");
    const detail_at = columnIndex(states.names, "detail");
    const turn_ref_at = columnIndex(turns.names, "session_ref");
    const outcome_at = columnIndex(turns.names, "outcome_code");
    const sessions = try tableRows(storage, arena, "session");
    const session_ref_at = columnIndex(sessions.names, "session_ref");
    const parent_at = columnIndex(sessions.names, "parent_ref");
    var ids: std.ArrayList(change_ring.Id) = .empty;
    var stored: std.ArrayList(?[]const u8) = .empty;
    for (states.rows) |row| {
        const ref = row[ref_at].?;
        const open_state = if (row[detail_at]) |text| !std.mem.eql(u8, text, session_state.detail.idle_text) else true;
        const open_turn = for (turns.rows) |turn| {
            if (turn[outcome_at] == null and std.mem.eql(u8, turn[turn_ref_at].?, ref)) break true;
        } else false;
        const waiting = for (admissions.rows) |input| {
            if (input[bound_at] == null and std.mem.eql(u8, input[input_ref_at].?, ref)) break true;
        } else false;
        const in_tree = for (sessions.rows) |session| {
            const parent = session[parent_at] orelse continue;
            if (std.mem.eql(u8, parent, ref) or std.mem.eql(u8, session[session_ref_at].?, ref)) break true;
        } else false;
        if (!open_state and !open_turn and !waiting and !in_tree) continue;
        try ids.append(arena, ref[0..change_ring.id_bytes].*);
        try stored.append(arena, row[detail_at]);
    }
    var start: usize = 0;
    while (start < ids.items.len) : (start += 8) {
        const stop = @min(ids.items.len, start + 8);
        var heads: [8]?session_state.State = undefined;
        try store_core.deriveHeadsForTesting(storage, ids.items[start..stop], heads[0 .. stop - start]);
        for (ids.items[start..stop], heads[0 .. stop - start], stored.items[start..stop]) |*id, head, was| {
            const text = session_state.detail.encode(head orelse return error.CorruptStore);
            if (was) |old| if (std.mem.eql(u8, old, text.slice())) continue;
            try writeHeadForTesting(storage, id, text.slice());
        }
    }
    try syncStates(storage, arena);
    try rawExec(storage, history_totals_backfill, .{});
    try rawExec(storage, first_parts_backfill, .{});
    try rawExec(storage, base_operation_backfill, .{});
}

fn syncStates(storage: *Store, arena: std.mem.Allocator) !void {
    const states = try tableRows(storage, arena, "session_state");
    const state_ref_at = columnIndex(states.names, "session_ref");
    const detail_at = columnIndex(states.names, "detail");
    const kept_names = [_][]const u8{ "open_turn_id", "open_operation_id", "turn_continues", "queue_first" };
    var kept_at: [kept_names.len]usize = undefined;
    for (kept_names, &kept_at) |name, *at| at.* = columnIndex(states.names, name);
    for (states.rows) |state| {
        const ref = state[state_ref_at].?;
        const head = session_state.detail.decode(state[detail_at] orelse continue) orelse continue;
        const open = session_state.openOf(head);
        const want = [kept_names.len]?u64{ open.turn_id, open.call_id, @intFromBool(open.continues), open.queue_first };
        const same = for (kept_at, want) |at, value| {
            const stored = if (state[at]) |text| try std.fmt.parseInt(u64, text, 10) else null;
            if (stored != value) break false;
        } else true;
        if (same) continue;
        try rawExec(storage, "UPDATE session_state SET open_turn_id=?1,open_operation_id=?2,turn_continues=?3,queue_first=?4 WHERE session_ref=?5", .{ want[0], want[1], want[2].?, want[3], ref });
    }
}

fn rawExec(storage: *Store, comptime sql: [:0]const u8, args: anytype) !void {
    if (storage.kind() == .mysql) try mysql_testing.exec(storage, sql, args) else try sqliteExec(storage.sqliteDatabase(), sql, args);
}

pub const head_settings = "WITH head_settings AS (SELECT s.session_ref,s.parent_ref,r.revision,r.model,r.instructions_content_id,r.tool_set_id,r.loaded_tool_set_id,r.permission_mode,r.output_schema_content_id,r.compaction_trigger,r.output_reservation,r.reasoning_effort,r.app_tool_set_id " ++
    "FROM session s JOIN session_revision r ON r.session_ref=s.session_ref AND r.revision=s.revision) ";

pub fn setLoadedToolsForTesting(storage: *Store, session: []const u8, source: []const u8) !void {
    const set = try queryU64(storage, head_settings ++ "SELECT tool_set_id FROM head_settings session WHERE session_ref=?1", .{source});
    try exec(storage, "UPDATE session_revision SET loaded_tool_set_id=?1 WHERE session_ref=?2", .{ set, session });
}

pub fn setLegacyNullEffortForTesting(storage: *Store, session: []const u8) !void {
    try exec(storage, "UPDATE session_revision SET reasoning_effort=NULL WHERE session_ref=?1", .{session});
    try exec(storage, "UPDATE model_call SET previous_effort_override=NULL WHERE session_ref=?1", .{session});
}

pub fn setRevisionProviderForTesting(storage: *Store, session: []const u8, revision: u64, provider: []const u8) !void {
    try exec(storage, "UPDATE session_revision SET provider=?3 WHERE session_ref=?1 AND revision=?2", .{ session, revision, provider });
}

pub fn expectActionEvidence(storage: *Store, session: []const u8, id: u64, edge: @import("../diagnostic_read.zig").ActionEdge, expected: ?@import("../diagnostic.zig").Evidence) !void {
    const api = @import("../diagnostic_read.zig");
    var request: api.Request = .{ .selector = .{ .one = .{ .action = .{ .id = id, .occurrence = @intFromBool(edge == .attempted), .edge = edge } } } };
    try request.session.set(session);
    var page: api.Page = undefined;
    try storage.readDiagnostics(&request, &page);
    try std.testing.expectEqual(@as(u8, @intFromBool(expected != null)), page.count);
    if (expected) |evidence| try std.testing.expectEqualDeep(evidence, page.rows[0].evidence.?);
}

pub fn queryU64(storage: *Store, comptime sql: [:0]const u8, args: anytype) !u64 {
    _ = fixtureText(sql);
    if (storage.kind() == .mysql) return mysql_testing.queryU64(storage, sql, args);
    return sqliteQueryU64(storage.sqliteDatabase(), sql, args);
}

pub fn queryText(comptime max: usize, storage: *Store, comptime sql: [:0]const u8, args: anytype) !Bounded(max) {
    _ = fixtureText(sql);
    if (storage.kind() == .mysql) return mysql_testing.queryValue(Bounded(max), storage, sql, args);
    const statement = try sqlite.prepare(storage.sqliteDatabase(), sql);
    defer _ = sqlite.c.sqlite3_finalize(statement);
    try bindFixtureArgs(statement, args);
    if (sqlite.c.sqlite3_step(statement) != sqlite.c.SQLITE_ROW) return error.QueryFailed;
    return .from(try sqlite.columnText(statement, 0));
}

pub fn fixtureRevisions(database: *sqlite.c.sqlite3, comptime model: []const u8, comptime tool_set: []const u8) !void {
    const foreign_keys = try sqlite.pragmaInt(database, "PRAGMA foreign_keys");
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF");
    defer sqlite.exec(database, if (foreign_keys == 0) "PRAGMA foreign_keys=OFF" else "PRAGMA foreign_keys=ON") catch @panic("foreign keys stayed off");
    try sqlite.exec(database, "INSERT INTO session_revision(session_ref,revision,command_key,provider,codec,model,instructions_content_id," ++
        "instructions_updated,tool_set_id,permission_mode,effort_source_revision) " ++
        "SELECT s.session_ref,s.revision,'fixture-'||s.session_ref||'-'||s.revision,s.provider,'openai-responses/1','" ++ model ++ "',1," ++
        "0," ++ tool_set ++ ",0,s.revision FROM session s WHERE NOT EXISTS(SELECT 1 FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision)");
    try sqlite.exec(database, "INSERT INTO session_state(session_ref,next_position,open_turn_id,open_operation_id,detail) " ++
        "SELECT s.session_ref,COALESCE((SELECT max(e.session_position) FROM conversation_entry e WHERE e.session_ref=s.session_ref),0)+1,NULL,NULL,'{\"v\":3}' FROM session s WHERE NOT EXISTS(SELECT 1 FROM session_state x WHERE x.session_ref=s.session_ref)");
    try sqlite.exec(database, "UPDATE session_state SET detail='{\"v\":3,\"tree\":true}' WHERE detail='{\"v\":3}' AND session_ref IN " ++
        "(SELECT session_ref FROM session WHERE parent_ref IS NOT NULL UNION SELECT parent_ref FROM session WHERE parent_ref IS NOT NULL)");
}

pub fn sqliteExec(database: *sqlite.c.sqlite3, sql: [:0]const u8, args: anytype) !void {
    if (args.len == 0) return sqlite.exec(database, sql);
    const statement = try sqlite.prepare(database, sql);
    defer _ = sqlite.c.sqlite3_finalize(statement);
    try bindFixtureArgs(statement, args);
    try sqlite.expectDone(statement);
}

pub fn sqliteQueryU64(database: *sqlite.c.sqlite3, sql: [:0]const u8, args: anytype) !u64 {
    const statement = try sqlite.prepare(database, sql);
    defer _ = sqlite.c.sqlite3_finalize(statement);
    try bindFixtureArgs(statement, args);
    if (sqlite.c.sqlite3_step(statement) != sqlite.c.SQLITE_ROW) return error.QueryFailed;
    const value = sqlite.c.sqlite3_column_int64(statement, 0);
    if (value < 0) return error.CorruptStore;
    return @intCast(value);
}

pub fn zeroContent(storage: *Store, comptime ids: [:0]const u8) !void {
    _ = fixtureText("UPDATE content_chunk SET bytes=zeroblob(length(bytes)) WHERE content_id IN (" ++ ids ++ ")");
    const sql = "UPDATE content SET payload=zeroblob(byte_length) WHERE content_id IN (" ++ ids ++ ")";
    if (comptime rsql.fixtureTextError(sql)) |message| @compileError(message ++ ": " ++ sql);
    _ = fixtureText("UPDATE content SET head=zeroblob(length(head)) WHERE content_id IN (" ++ ids ++ ")");
    if (storage.kind() == .mysql) {
        try mysql_testing.exec(storage, "UPDATE content SET head=zeroblob(length(head)) WHERE content_id IN (" ++ ids ++ ")", .{});
        return mysql_testing.exec(storage, "UPDATE content_chunk SET bytes=zeroblob(length(bytes)) WHERE content_id IN (" ++ ids ++ ")", .{});
    }
    return sqliteExec(storage.sqliteDatabase(), sql, .{});
}

pub fn deleteActionArguments(storage: *Store, action_id: u64) !void {
    const content_id = try queryU64(storage, "SELECT t.arguments_content_id FROM model_output_item t " ++
        "JOIN action_operation a ON a.parent_operation_id=t.operation_id AND a.call_ordinal=t.call_ordinal " ++
        "WHERE a.action_id=?1", .{action_id});
    try withoutForeignKeys(storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
}

pub fn withoutForeignKeys(storage: *Store, comptime sql: [:0]const u8, args: anytype) !void {
    if (storage.kind() == .mysql) {
        _ = fixtureText(sql);
        try mysql_testing.execWithoutForeignKeys(storage, sql, args);
        if (comptime editsItems(sql)) try syncItemEntries(storage);
        return rederiveHeads(storage);
    }
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    defer sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON") catch @panic("foreign keys stayed off");
    try exec(storage, sql, args);
}

pub fn expectChecks(storage: *Store) !void {
    if (storage.kind() == .mysql) return mysql_testing.expectChecks(storage);
    var breaking: usize = 0;
    for (comptime store_check.checks(.sqlite)) |check| {
        const statement = try sqlite.prepare(storage.sqliteDatabase(), check.sql);
        defer _ = sqlite.c.sqlite3_finalize(statement);
        try std.testing.expectEqual(sqlite.c.SQLITE_ROW, sqlite.c.sqlite3_step(statement));
        const rows = try sqlite.readCount(statement, 0);
        if (rows == 0) continue;
        std.debug.print("{s}\t{d}\n", .{ check.name, rows });
        breaking += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), breaking);
}

pub fn handDelete(storage: *Store, comptime sql: [:0]const u8, args: anytype) !void {
    if (storage.kind() == .mysql) return mysql_testing.execWithoutForeignKeys(storage, sql, args);
    const database = storage.sqliteDatabase();
    try sqlite.exec(database, "PRAGMA ignore_check_constraints=ON");
    defer sqlite.exec(database, "PRAGMA ignore_check_constraints=OFF") catch @panic("check constraints stayed off");
    return sqlite_only.withoutForeignKeys(storage, sql, args);
}

pub fn refusesDamage(storage: *Store, comptime sql: [:0]const u8) bool {
    if (storage.kind() == .sqlite) return false;
    return comptime for ([_][]const u8{
        "UPDATE session SET provider='",
        "UPDATE session SET session_ref='",
        "UPDATE session_state SET detail='",
        "UPDATE model_output_item SET field_metadata=",
        "UPDATE content SET digest=",
        "UPDATE session SET label='",
        "UPDATE session_revision SET reasoning_effort='",
        "UPDATE session_mail SET target_ref='é",
        "UPDATE action_operation SET sender_handle=",
        "UPDATE session_mail SET target_ref='000000",
        "UPDATE session_mail SET target_ref=?2",
        "UPDATE session_mail SET kind=",
        "INSERT INTO pending_child_result",
        "UPDATE action_operation SET action_id=0",
        "UPDATE action_operation SET action_id=-1",
        "UPDATE model_call SET resolved_at=",
    }) |refused| {
        if (std.mem.startsWith(u8, sql, refused)) break true;
    } else false;
}

pub const unwritten_call_set: []const u8 = "call_ordinal=NULL,name_content_id=NULL,call_id_content_id=NULL," ++
    "arguments_content_id=NULL,call_label=NULL,call_subject=NULL,field_metadata=NULL,rejection_code=NULL," ++
    "rejection_content_id=NULL,acceptance_position=NULL,action_kind=NULL";

pub const sqlite_only = struct {
    pub fn restoreLegacyPullRequestWatch(storage: *Store) !void {
        const name = "watch_github_pr";
        var record = tool_defs.record(.watch_github).*;
        record.name = name;
        var selection: tool_defs.SetDigest = .init();
        selection.add(&tool_defs.recordDigest(&record));
        const offered = "(SELECT tool_set_id FROM model_call)";
        try sqlite_only.exec(storage, "INSERT INTO tool_record(name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) " ++
            "SELECT ?1,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id FROM tool_record WHERE owner='rui' AND name='watch_github'", .{name});
        try sqlite_only.exec(storage, "UPDATE tool_set_member SET tool_record_id=(SELECT tool_record_id FROM tool_record WHERE owner='rui' AND name=?1) WHERE tool_set_id=" ++ offered, .{name});
        try sqlite_only.exec(storage, "UPDATE tool_set SET digest=?1,detail=replace(detail,'watch_github',?2) WHERE tool_set_id=" ++ offered ++ " AND member_count=1", .{ Blob{ .bytes = &selection.final() }, name });
        try sqlite_only.exec(storage, "UPDATE session_state SET offer_key=NULL", .{});

        const digest = protocol.contentDigest(name);
        const Certificate = @import("../activity_read.zig").FieldCertificate;
        var fields: Certificate.Bytes = undefined;
        Certificate.write(&fields, 0, .{ .length = name.len, .digest = digest });
        try sqlite_only.exec(storage, "UPDATE content SET digest=?1,byte_length=?2,payload=?3 WHERE content_id=(SELECT name_content_id FROM model_output_item WHERE call_ordinal=0)", .{ Blob{ .bytes = &digest }, name.len, Blob{ .bytes = name } });
        try sqlite_only.exec(storage, "UPDATE model_output_item SET field_metadata=CAST(?1||substr(field_metadata,41) AS BLOB) WHERE call_ordinal=0", .{Blob{ .bytes = fields[0..40] }});
        try reloadIdentities(storage);
    }

    pub fn exec(storage: *Store, sql: [:0]const u8, args: anytype) !void {
        try sqliteExec(storage.sqliteDatabase(), sql, args);
        if (std.mem.indexOf(u8, sql, "SET parent_ref") != null) try rederiveHeads(storage);
    }

    pub fn queryU64(storage: *Store, sql: [:0]const u8, args: anytype) !u64 {
        return sqliteQueryU64(storage.sqliteDatabase(), sql, args);
    }

    pub fn withoutForeignKeys(storage: *Store, sql: [:0]const u8, args: anytype) !void {
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        defer sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON") catch @panic("foreign keys stayed off");
        try sqliteExec(storage.sqliteDatabase(), sql, args);
    }
};

pub const TestingWalSyncFault = struct {
    const c = sqlite.c;

    wal: *c.sqlite3_file,
    original: [*c]const c.sqlite3_io_methods,
    methods: c.sqlite3_io_methods,
    thread_fault: *std.atomic.Value(bool),

    pub fn arm(self: *TestingWalSyncFault, storage: *Store) !void {
        var file: ?*c.sqlite3_file = null;
        const result = c.sqlite3_file_control(storage.sqliteDatabase(), "main", c.SQLITE_FCNTL_JOURNAL_POINTER, @ptrCast(&file));
        try std.testing.expectEqual(@as(c_int, c.SQLITE_OK), result);
        const wal = file orelse return error.MissingTestWal;
        if (wal.pMethods == null) return error.MissingTestWal;
        self.* = .{ .wal = wal, .original = wal.pMethods, .methods = wal.pMethods.*, .thread_fault = undefined };
        self.methods.xSync = failSync;
        wal.pMethods = &self.methods;
        self.thread_fault = &storage.syncerForTesting().testing_fault;
        self.thread_fault.store(true, .release);
    }

    pub fn disarm(self: *TestingWalSyncFault) void {
        self.wal.pMethods = self.original;
        self.thread_fault.store(false, .release);
    }

    fn failSync(_: [*c]c.sqlite3_file, _: c_int) callconv(.c) c_int {
        return c.SQLITE_IOERR_FSYNC;
    }
};

pub const TestingStatementFault = struct {
    const c = sqlite.c;

    sql: [:0]const u8,
    running: bool = false,
    failed: u64 = 0,

    pub fn arm(self: *TestingStatementFault, database: *c.sqlite3) void {
        _ = c.sqlite3_trace_v2(database, c.SQLITE_TRACE_STMT, traced, self);
        c.sqlite3_progress_handler(database, 1, progress, self);
    }

    pub fn disarm(_: *const TestingStatementFault, database: *c.sqlite3) void {
        _ = c.sqlite3_trace_v2(database, 0, null, null);
        c.sqlite3_progress_handler(database, 0, null, null);
    }

    pub fn traced(_: c_uint, context: ?*anyopaque, statement: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *TestingStatementFault = @ptrCast(@alignCast(context.?));
        self.running = std.mem.eql(u8, std.mem.span(c.sqlite3_sql(@ptrCast(statement))), self.sql);
        return 0;
    }

    pub fn progress(context: ?*anyopaque) callconv(.c) c_int {
        const self: *TestingStatementFault = @ptrCast(@alignCast(context.?));
        if (!self.running) return 0;
        self.failed += 1;
        return 1;
    }
};

const failing_read = "rui_disk_failure() IS NOT NULL";

fn sqlFor(comptime view: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, view, failing_read) orelse return view;
    return view[0..at] ++ "regexp_like('a','[')" ++ view[at + failing_read.len ..];
}

pub fn allowFailingStatements(storage: *Store) !void {
    const failure = struct {
        fn run(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
            sqlite.c.sqlite3_result_error_code(context, sqlite.c.SQLITE_IOERR);
        }
    }.run;
    try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(storage.sqliteDatabase(), "rui_disk_failure", 0, sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DETERMINISTIC | sqlite.c.SQLITE_INNOCUOUS, null, failure, null, null, null));
}

pub fn failReadsOf(storage: *Store, comptime table: []const u8) !void {
    return failReadsExcept(storage, table, null);
}

pub fn failReadsExcept(storage: *Store, comptime table: []const u8, comptime column: ?[]const u8) !void {
    const hidden = table ++ "_unreadable";
    const view = "CREATE VIEW " ++ table ++ " AS SELECT " ++ (column orelse "*") ++ " FROM " ++ hidden ++
        (if (column == null) " WHERE " ++ failing_read else "");
    if (storage.kind() == .mysql) return mysql_testing.rawExec(storage, "RENAME TABLE " ++ table ++ " TO " ++ hidden ++ ";" ++ comptime sqlFor(view));
    try allowFailingStatements(storage);
    try sqlite.exec(storage.sqliteDatabase(), "ALTER TABLE " ++ table ++ " RENAME TO " ++ hidden);
    try sqlite.exec(storage.sqliteDatabase(), view);
}

pub fn restoreReadsOf(storage: *Store, comptime table: []const u8) !void {
    const sql = "DROP VIEW " ++ table ++ ";ALTER TABLE " ++ table ++ "_unreadable RENAME TO " ++ table;
    if (storage.kind() == .mysql) return mysql_testing.rawExec(storage, sql);
    try sqlite.exec(storage.sqliteDatabase(), sql);
}

pub fn failCommits(storage: *Store, armed: bool) void {
    const hook: ?*const fn (?*anyopaque) callconv(.c) c_int = if (armed) refuseCommit else null;
    _ = sqlite.c.sqlite3_commit_hook(storage.sqliteDatabase(), hook, null);
}

fn refuseCommit(_: ?*anyopaque) callconv(.c) c_int {
    return 1;
}

pub const TableRows = @import("loop_plans.zig").TableRows;

pub fn tableRows(storage: *Store, arena: std.mem.Allocator, table: []const u8) !TableRows {
    if (storage.kind() == .mysql) return mysql_testing.tableRows(storage, arena, table);
    return sqliteTableRows(storage.sqliteDatabase(), arena, table);
}

fn sqliteTableRows(database: *sqlite.c.sqlite3, arena: std.mem.Allocator, table: []const u8) !TableRows {
    const text = try std.fmt.allocPrintSentinel(arena, "SELECT * FROM \"{s}\"", .{table}, 0);
    const statement = try sqlite.prepare(database, text);
    defer _ = sqlite.c.sqlite3_finalize(statement);
    const count: usize = @intCast(sqlite.c.sqlite3_column_count(statement));
    const names = try arena.alloc([]const u8, count);
    for (names, 0..) |*name, i| name.* = try arena.dupe(u8, std.mem.span(sqlite.c.sqlite3_column_name(statement, @intCast(i))));
    var rows: std.ArrayList([]const ?[]const u8) = .empty;
    while (true) switch (sqlite.c.sqlite3_step(statement)) {
        sqlite.c.SQLITE_ROW => {
            const fields = try arena.alloc(?[]const u8, count);
            for (fields, 0..) |*field, i| field.* = try sqliteField(statement, @intCast(i), arena);
            try rows.append(arena, fields);
        },
        sqlite.c.SQLITE_DONE => break,
        else => return error.SqliteExecFailed,
    };
    return .{ .names = names, .rows = try rows.toOwnedSlice(arena) };
}

fn sqliteField(statement: *sqlite.c.sqlite3_stmt, column: c_int, arena: std.mem.Allocator) !?[]const u8 {
    return switch (sqlite.c.sqlite3_column_type(statement, column)) {
        sqlite.c.SQLITE_NULL => null,
        sqlite.c.SQLITE_INTEGER => try std.fmt.allocPrint(arena, "{d}", .{sqlite.c.sqlite3_column_int64(statement, column)}),
        sqlite.c.SQLITE_FLOAT => try std.fmt.allocPrint(arena, "{x}", .{@as(u64, @bitCast(sqlite.c.sqlite3_column_double(statement, column)))}),
        sqlite.c.SQLITE_TEXT, sqlite.c.SQLITE_BLOB => blk: {
            const len: usize = @intCast(sqlite.c.sqlite3_column_bytes(statement, column));
            if (len == 0) break :blk "";
            const bytes: [*]const u8 = if (sqlite.c.sqlite3_column_type(statement, column) == sqlite.c.SQLITE_BLOB)
                @ptrCast(sqlite.c.sqlite3_column_blob(statement, column))
            else
                @ptrCast(sqlite.c.sqlite3_column_text(statement, column));
            break :blk try arena.dupe(u8, bytes[0..len]);
        },
        else => error.CorruptStore,
    };
}

pub fn samePlanState(left: *Store, right: *Store) !bool {
    const dialect: catalog.Dialect = if (left.kind() == .mysql) .mysql else .sqlite;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (&catalog.tables) |*table| {
        if (!table.engines.on(dialect)) continue;
        defer _ = arena.reset(.retain_capacity);
        const a = try planRows(left, arena.allocator(), table, dialect);
        const b = try planRows(right, arena.allocator(), table, dialect);
        if (a.len != b.len) return false;
        for (a, b) |first, second| if (!std.mem.eql(u8, first, second)) return false;
    }
    return std.meta.eql(left.identities().next, right.identities().next);
}

fn planRows(storage: *Store, arena: std.mem.Allocator, definition: *const catalog.Table, dialect: catalog.Dialect) ![]const []const u8 {
    const table = try tableRows(storage, arena, definition.name);
    const rows = try arena.alloc([]const u8, table.rows.len);
    for (rows, table.rows) |*encoded, row| {
        var bytes: std.ArrayList(u8) = .empty;
        for (definition.columns) |*column| {
            if (!column.engines.on(dialect) or column.stamp or column.role == .clock or column.role == .commit_sequence) continue;
            const field = try comparisonField(arena, column, table.names, row);
            if (field) |value| {
                try appendLength(arena, &bytes, value.len);
                try bytes.appendSlice(arena, value);
            } else try appendLength(arena, &bytes, std.math.maxInt(usize));
        }
        encoded.* = bytes.items;
    }
    std.mem.sort([]const u8, rows, {}, lessBytes);
    return rows;
}

pub fn storeIdentity(storage: *Store, arena: std.mem.Allocator) ![32]u8 {
    const info = try tableRows(storage, arena, "store");
    if (info.rows.len != 1) return error.CorruptStore;
    const id = info.rows[0][columnIndex(info.names, "store_id")] orelse return error.CorruptStore;
    if (id.len != 32) return error.CorruptStore;
    return id[0..32].*;
}

pub fn comparisonClock() std.Io.VTable {
    var vtable = std.testing.io.vtable.*;
    vtable.now = struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .real) return .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s };
            return std.testing.io.vtable.now(userdata, clock);
        }
    }.now;
    return vtable;
}

pub fn logicalDigest(storage: *Store) ![32]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ordinals = try sessionOrdinals(storage, arena);
    var payloads = try contentPayloads(storage, arena);
    var content_digests = try contentDigests(storage, arena, &ordinals, &payloads);
    const store_id = try storeIdentity(storage, arena);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (&catalog.tables) |*definition| {
        if (definition.engines != .all) continue;
        const table = try tableRows(storage, arena, definition.name);
        const encoded = try arena.alloc([]const u8, table.rows.len);
        for (encoded, table.rows) |*bytes, row| bytes.* = try logicalRow(arena, &ordinals, &content_digests, &store_id, definition, table.names, row);
        std.mem.sort([]const u8, encoded, {}, lessBytes);
        hasher.update(definition.name);
        hashLength(&hasher, encoded.len);
        for (encoded) |row| {
            hashLength(&hasher, row.len);
            hasher.update(row);
        }
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn lessBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn hashLength(hasher: *std.crypto.hash.sha2.Sha256, length: usize) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, length, .little);
    hasher.update(&bytes);
}

pub const ReplyDigest = struct {
    gpa: std.mem.Allocator,
    stream: std.ArrayList(u8) = .empty,
    six: std.AutoHashMapUnmanaged([6]u8, u64) = .empty,

    pub fn init(gpa: std.mem.Allocator) ReplyDigest {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ReplyDigest) void {
        self.stream.deinit(self.gpa);
        self.six.deinit(self.gpa);
    }

    pub fn keep(self: *ReplyDigest, value: anytype) @TypeOf(value) {
        self.write(value);
        return value;
    }

    fn write(self: *ReplyDigest, value: anytype) void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .void => {},
            .bool => self.put(&.{@intFromBool(value)}),
            .int => {
                var bytes: [16]u8 = undefined;
                std.mem.writeInt(u128, &bytes, @bitCast(@as(i128, value)), .little);
                self.put(&bytes);
            },
            .@"enum" => self.write(@as(@typeInfo(T).@"enum".tag_type, @backingInt(value))),
            .optional => if (value) |inner| {
                self.put(&.{1});
                self.write(inner);
            } else self.put(&.{0}),
            .error_union => if (value) |ok| {
                self.put(&.{1});
                self.write(ok);
            } else |err| {
                self.put(&.{0});
                self.name(@errorName(err));
            },
            .error_set => self.name(@errorName(value)),
            .@"union" => {
                self.name(@tagName(std.meta.activeTag(value)));
                switch (value) {
                    inline else => |payload| self.write(payload),
                }
            },
            .@"struct" => {
                if (comptime isBounded(T)) {
                    if (comptime isSessionText(T)) self.sessionText(value.slice()) else self.text(value.slice());
                    return;
                }
                const counted = comptime countedArray(T);
                const commit_counter = comptime isCommitCounter(T);
                inline for (@typeInfo(T).@"struct".field_names) |field_name| {
                    const field_value = @field(value, field_name);
                    if (comptime commit_counter and (std.mem.eql(u8, field_name, "generation") or std.mem.eql(u8, field_name, "staged"))) continue;
                    if (comptime maskedField(T, field_name)) {
                        self.put(&.{@intFromBool(field_value.len != 0)});
                        continue;
                    }
                    if (comptime isClockField(field_name)) {
                        self.put(&.{@intFromBool(clockSet(field_value))});
                    } else if (comptime counted != null and std.mem.eql(u8, field_name, counted.?)) {
                        self.write(field_value[0..@as(usize, @intCast(value.count))]);
                    } else {
                        self.write(field_value);
                    }
                }
            },
            .array => |info| {
                if (info.child != u8) {
                    for (value) |item| self.write(item);
                } else if (T == change_ring.Id) self.sessionText(&value) else self.text(&value);
            },
            .pointer => |info| switch (info.size) {
                .one => if (info.child == store_core.Store) self.name("store") else if (info.child == store_core.Lane) self.name("lane") else if (info.child == historical_domain.RequestPage) self.name("view") else self.write(value.*),
                .slice => if (info.child == u8) self.text(value) else {
                    self.length(value.len);
                    for (value) |item| self.write(item);
                },
                else => @compileError("reply digest cannot keep " ++ @typeName(T)),
            },
            else => @compileError("reply digest cannot keep " ++ @typeName(T)),
        }
    }

    fn maskedField(comptime T: type, comptime field_name: []const u8) bool {
        if (T == historical_domain.HistoricalSettings) return std.mem.eql(u8, field_name, "store") or std.mem.eql(u8, field_name, "session_affinity");
        if (T == action_domain.ActionExecutionInput) return std.mem.eql(u8, field_name, "sender_handle");
        return false;
    }

    fn isCommitCounter(comptime T: type) bool {
        return T == change_ring.Token or T == change_ring.SessionToken or T == @import("../attempt.zig").MessageCutoff or T == @import("../attempt.zig").Watch;
    }

    fn isSessionText(comptime T: type) bool {
        return T == Bounded(session_id.bytes) or T == Bounded(session_id.max_reference_bytes);
    }

    fn countedArray(comptime T: type) ?[]const u8 {
        if (!@hasField(T, "count")) return null;
        for (@typeInfo(T).@"struct".field_names) |field_name| {
            if (std.mem.eql(u8, field_name, "count")) continue;
            if (@typeInfo(@FieldType(T, field_name)) == .array) return field_name;
        }
        return null;
    }

    fn isClockField(comptime field_name: []const u8) bool {
        @setEvalBranchQuota(100_000);
        for (catalog.tables) |table| for (table.columns) |column| {
            if (std.mem.eql(u8, field_name, column.name)) return column.stamp or column.role == .clock;
        };
        return std.mem.endsWith(u8, field_name, "_at") or std.mem.endsWith(u8, field_name, "_at_ms") or
            std.mem.eql(u8, field_name, "now_ms") or std.mem.eql(u8, field_name, "at");
    }

    fn clockSet(value: anytype) bool {
        return switch (@typeInfo(@TypeOf(value))) {
            .optional => value != null,
            .int => value != 0,
            else => @compileError("reply digest cannot mask a clock " ++ @typeName(@TypeOf(value))),
        };
    }

    fn sessionText(self: *ReplyDigest, bytes: []const u8) void {
        self.length(bytes.len);
        if (bytes.len != session_id.bytes) return self.put(bytes);
        const gop = self.six.getOrPut(self.gpa, bytes[0..session_id.bytes].*) catch |err| @panic(@errorName(err));
        if (!gop.found_existing) gop.value_ptr.* = self.six.count() - 1;
        var number: [8]u8 = undefined;
        std.mem.writeInt(u64, &number, gop.value_ptr.*, .little);
        self.put(&number);
    }

    fn text(self: *ReplyDigest, bytes: []const u8) void {
        self.length(bytes.len);
        self.put(bytes);
    }

    fn name(self: *ReplyDigest, bytes: []const u8) void {
        self.text(bytes);
    }

    fn length(self: *ReplyDigest, count: usize) void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, count, .little);
        self.put(&bytes);
    }

    fn put(self: *ReplyDigest, bytes: []const u8) void {
        self.stream.appendSlice(self.gpa, bytes) catch |err| @panic(@errorName(err));
    }

    pub fn finish(self: *const ReplyDigest, storage: *Store) ![32]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var ordinals = try sessionOrdinals(storage, arena);
        var payloads = try contentPayloads(storage, arena);
        var content_digests = try contentDigests(storage, arena, &ordinals, &payloads);
        const canon: Canon = .{ .store_id = try storeIdentity(storage, arena), .gpa = self.gpa, .sessions = &ordinals, .digests = &content_digests, .instance = &storage.instance };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try canon.apply(self.stream.items, &out);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(out.items, &digest, .{});
        return digest;
    }

    const Canon = struct {
        gpa: std.mem.Allocator,
        sessions: *const Ordinals,
        digests: *const Digests,
        instance: *const [16]u8,
        store_id: [32]u8,

        fn apply(self: Canon, bytes: []const u8, out: *std.ArrayList(u8)) !void {
            const instance_hex = std.fmt.bytesToHex(self.instance.*, .lower);
            var i: usize = 0;
            while (i < bytes.len) {
                if (std.mem.startsWith(u8, bytes[i..], &self.store_id)) {
                    try out.appendSlice(self.gpa, "store");
                    i += self.store_id.len;
                    continue;
                }
                if (i + 16 <= bytes.len and std.mem.eql(u8, bytes[i..][0..16], self.instance)) {
                    try out.appendSlice(self.gpa, "instance");
                    i += 16;
                    continue;
                }
                if (i + 32 <= bytes.len and std.mem.eql(u8, bytes[i..][0..32], &instance_hex)) {
                    try out.appendSlice(self.gpa, "instance");
                    i += 32;
                    if (i < bytes.len and bytes[i] == '.') {
                        i += 1;
                        while (i < bytes.len and std.ascii.isDigit(bytes[i])) i += 1;
                    }
                    continue;
                }
                if (i + 32 <= bytes.len) if (self.digests.get(bytes[i..][0..32].*)) |canonical| {
                    try out.appendSlice(self.gpa, "content");
                    try out.appendSlice(self.gpa, &canonical);
                    i += 32;
                    continue;
                };
                if (std.ascii.isDigit(bytes[i]) and (i == 0 or !std.ascii.isDigit(bytes[i - 1]))) {
                    var end = i;
                    while (end < bytes.len and std.ascii.isDigit(bytes[end])) end += 1;
                    if (end - i == 10 and bytes[i] == '1') {
                        try out.appendSlice(self.gpa, "clock");
                        i = end;
                        continue;
                    }
                }
                if (i + 6 <= bytes.len) if (self.sessions.get(bytes[i..][0..6].*)) |ordinal| {
                    var number: [8]u8 = undefined;
                    std.mem.writeInt(u64, &number, ordinal, .little);
                    try out.appendSlice(self.gpa, "session");
                    try out.appendSlice(self.gpa, &number);
                    i += 6;
                    continue;
                };
                try out.append(self.gpa, bytes[i]);
                i += 1;
            }
        }
    };
};

const Ordinals = std.AutoHashMap([6]u8, u64);

fn sessionOrdinals(storage: *Store, arena: std.mem.Allocator) !Ordinals {
    const sessions = try tableRows(storage, arena, "session");
    const ref_at = columnIndex(sessions.names, "session_ref");
    const seq_at = columnIndex(sessions.names, "created_seq");
    const Pair = struct { ref: []const u8, seq: u64 };
    const pairs = try arena.alloc(Pair, sessions.rows.len);
    for (sessions.rows, pairs) |row, *pair| {
        const ref = row[ref_at] orelse return error.CorruptStore;
        if (ref.len != 6) return error.CorruptStore;
        pair.* = .{ .ref = ref, .seq = try std.fmt.parseInt(u64, row[seq_at] orelse return error.CorruptStore, 10) };
    }
    std.mem.sort(Pair, pairs, {}, struct {
        fn lessThan(_: void, a: Pair, b: Pair) bool {
            return a.seq < b.seq;
        }
    }.lessThan);
    var ordinals: Ordinals = .init(arena);
    for (pairs, 1..) |pair, ordinal| try ordinals.put(pair.ref[0..6].*, ordinal);
    return ordinals;
}

fn contentPayloads(storage: *Store, arena: std.mem.Allocator) !std.AutoHashMap(i64, []const u8) {
    var payloads: std.AutoHashMap(i64, []const u8) = .init(arena);
    if (storage.kind() != .mysql) {
        const content = try tableRows(storage, arena, "content");
        const id_at = columnIndex(content.names, "content_id");
        const payload_at = columnIndex(content.names, "payload");
        for (content.rows) |row| try payloads.put(try std.fmt.parseInt(i64, row[id_at] orelse return error.CorruptStore, 10), row[payload_at] orelse return error.CorruptStore);
        return payloads;
    }
    const heads = try tableRows(storage, arena, "content");
    const head_id_at = columnIndex(heads.names, "content_id");
    const head_at = columnIndex(heads.names, "head");
    const chunks = try tableRows(storage, arena, "content_chunk");
    const id_at = columnIndex(chunks.names, "content_id");
    const index_at = columnIndex(chunks.names, "chunk_index");
    const bytes_at = columnIndex(chunks.names, "bytes");
    const Chunk = struct { id: i64, index: u64, bytes: []const u8 };
    const ordered = try arena.alloc(Chunk, chunks.rows.len + heads.rows.len);
    var filled: usize = 0;
    for (heads.rows) |row| if (row[head_at]) |bytes| {
        ordered[filled] = .{ .id = try std.fmt.parseInt(i64, row[head_id_at] orelse return error.CorruptStore, 10), .index = 0, .bytes = bytes };
        filled += 1;
    };
    for (chunks.rows) |row| {
        ordered[filled] = .{
            .id = try std.fmt.parseInt(i64, row[id_at] orelse return error.CorruptStore, 10),
            .index = try std.fmt.parseInt(u64, row[index_at] orelse return error.CorruptStore, 10),
            .bytes = row[bytes_at] orelse return error.CorruptStore,
        };
        filled += 1;
    }
    const ordered_rows = ordered[0..filled];
    std.mem.sort(Chunk, ordered_rows, {}, struct {
        fn lessThan(_: void, a: Chunk, b: Chunk) bool {
            return a.id < b.id or (a.id == b.id and a.index < b.index);
        }
    }.lessThan);
    var index: usize = 0;
    while (index < ordered_rows.len) {
        const id = ordered_rows[index].id;
        var joined: std.ArrayList(u8) = .empty;
        while (index < ordered_rows.len and ordered_rows[index].id == id) : (index += 1) try joined.appendSlice(arena, ordered_rows[index].bytes);
        try payloads.put(id, try joined.toOwnedSlice(arena));
    }
    return payloads;
}

fn columnIndex(names: []const []const u8, name: []const u8) usize {
    for (names, 0..) |column, i| if (std.mem.eql(u8, column, name)) return i;
    @panic("logicalDigest: a table lost a column the digest names");
}

fn comparisonField(arena: std.mem.Allocator, column: *const catalog.Column, names: []const []const u8, row: []const ?[]const u8) !?[]const u8 {
    const bytes = row[columnIndex(names, column.name)] orelse return null;
    if (column.role != .engine_rendered_json) return bytes;
    var value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    sortJsonKeys(&value);
    return try std.json.Stringify.valueAlloc(arena, value, .{});
}

fn sortJsonKeys(value: *std.json.Value) void {
    switch (value.*) {
        .object => |*object| {
            const ByKey = struct {
                keys: []const []const u8,

                pub fn lessThan(self: @This(), a: usize, b: usize) bool {
                    return std.mem.lessThan(u8, self.keys[a], self.keys[b]);
                }
            };
            object.sort(ByKey{ .keys = object.keys() });
            for (object.values()) |*child| sortJsonKeys(child);
        },
        .array => |array| for (array.items) |*child| sortJsonKeys(child),
        else => {},
    }
}

fn canonicalText(arena: std.mem.Allocator, ordinals: *const Ordinals, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        if (i + 6 <= bytes.len) if (ordinals.get(bytes[i..][0..6].*)) |ordinal| {
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "#{d}", .{ordinal}));
            i += 6;
            continue;
        };
        try out.append(arena, bytes[i]);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

fn logicalRow(arena: std.mem.Allocator, ordinals: *const Ordinals, content_digests: *const Digests, store_id: *const [32]u8, table: *const catalog.Table, names: []const []const u8, row: []const ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const is_content = std.mem.eql(u8, table.name, "content");
    for (table.columns) |*column| {
        if (column.engines != .all or column.stamp) continue;
        const field = try comparisonField(arena, column, names, row);
        const value: ?[]const u8 = switch (column.role) {
            .sqlite_search => continue,
            .clock, .store_instance, .commit_sequence, .random_handle, .session_digest => if (field == null) null else "masked",
            .engine_rendered_json => field,
            .value => if (is_content and std.mem.eql(u8, column.name, "digest"))
                try canonicalDigest(arena, content_digests, field)
            else if (field) |bytes| blk: {
                if (std.mem.eql(u8, column.name, "field_metadata")) {
                    const copy = try arena.dupe(u8, bytes);
                    var at: usize = 0;
                    while (at + 40 <= copy.len) : (at += 40) {
                        if (content_digests.get(copy[at + 8 ..][0..32].*)) |canonical| @memcpy(copy[at + 8 ..][0..32], &canonical);
                    }
                    break :blk copy;
                }
                break :blk try canonicalText(arena, ordinals, try std.mem.replaceOwned(u8, arena, bytes, store_id, "store"));
            } else null,
        };
        if (value) |bytes| {
            try out.append(arena, 1);
            try appendLength(arena, &out, bytes.len);
            try out.appendSlice(arena, bytes);
        } else try out.append(arena, 0);
    }
    return out.toOwnedSlice(arena);
}

fn appendLength(arena: std.mem.Allocator, out: *std.ArrayList(u8), length: usize) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, length, .little);
    try out.appendSlice(arena, &bytes);
}

const Digests = std.AutoHashMap([32]u8, [32]u8);

fn contentDigests(storage: *Store, arena: std.mem.Allocator, ordinals: *const Ordinals, payloads: *const std.AutoHashMap(i64, []const u8)) !Digests {
    const content = try tableRows(storage, arena, "content");
    const id_at = columnIndex(content.names, "content_id");
    const length_at = columnIndex(content.names, "byte_length");
    const digest_at = columnIndex(content.names, "digest");
    var digests: Digests = .init(arena);
    for (content.rows) |row| {
        const raw = row[digest_at] orelse return error.CorruptStore;
        if (raw.len != 32) return error.CorruptStore;
        const id = try std.fmt.parseInt(i64, row[id_at] orelse return error.CorruptStore, 10);
        const length = try std.fmt.parseInt(usize, row[length_at] orelse return error.CorruptStore, 10);
        const bytes = payloads.get(id) orelse if (length == 0) "" else return error.CorruptStore;
        if (bytes.len != length) return error.CorruptStore;
        const canonical = try canonicalText(arena, ordinals, bytes);
        var hashed: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(canonical, &hashed, .{});
        try digests.put(raw[0..32].*, hashed);
    }
    return digests;
}

fn canonicalDigest(arena: std.mem.Allocator, digests: *const Digests, field: ?[]const u8) ![]const u8 {
    const raw = field orelse return error.CorruptStore;
    if (raw.len != 32) return error.CorruptStore;
    const canonical = digests.get(raw[0..32].*) orelse return error.CorruptStore;
    return arena.dupe(u8, &canonical);
}

pub const Blob = struct { bytes: []const u8 };

fn bindFixtureArgs(statement: *sqlite.c.sqlite3_stmt, args: anytype) !void {
    inline for (args, 1..) |value, index| {
        if (@TypeOf(value) == Blob) {
            try sqlite.bindBlob(statement, index, value.bytes);
        } else switch (@typeInfo(@TypeOf(value))) {
            .int, .comptime_int => try sqlite.bindI64(statement, index, value),
            .optional => if (value) |found| try sqlite.bindI64(statement, index, found) else if (sqlite.c.sqlite3_bind_null(statement, index) != sqlite.c.SQLITE_OK) return error.BindFailed,
            else => try sqlite.bindText(statement, index, value),
        }
    }
}

pub fn completeConfiguration(key: []const u8, session_ref: []const u8, workspace: []const u8, model: []const u8) !wire_request.ConfigureCommand {
    var command = try sessionConfiguration(key, session_ref, model);
    command.configuration.workspace.state = .value;
    try command.configuration.workspace.value.set(workspace);
    return command;
}

pub fn sessionConfiguration(key: []const u8, session_ref: []const u8, model: []const u8) !wire_request.ConfigureCommand {
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set(key);
    try command.session.set(session_ref);
    command.configuration.provider.state = .value;
    try command.configuration.provider.value.set("codex");
    command.configuration.model.state = .value;
    try command.configuration.model.value.set(model);
    if (session_ref.len == 0) {
        command.configuration.tools = try .of(if (@import("build_options").bundled_tools) &.{ "bash", "web_search" } else &.{"web_search"});
        command.configuration.permission_mode.state = .value;
        try command.configuration.permission_mode.value.set("bypass");
        command.configuration.compaction_trigger.state = .value;
        try command.configuration.compaction_trigger.value.set("115200");
        const low_models = [_][]const u8{ "gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-sol", "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5" };
        const effort: ?[]const u8 = for (low_models) |name| {
            if (std.mem.eql(u8, model, name)) break "low";
        } else null;
        if (effort) |value| {
            command.configuration.reasoning_effort.state = .value;
            try command.configuration.reasoning_effort.value.set(value);
        } else command.configuration.reasoning_effort.state = .explicit_null;
    }
    return command;
}

pub fn completeMessage(
    key: []const u8,
    session_ref: []const u8,
    file: std.Io.File,
    text: []const u8,
) !wire_request.MessageCommand {
    var command: wire_request.MessageCommand = .{};
    try command.key.set(key);
    try command.session.set(session_ref);
    command.text = .{
        .state = .value,
        .file = file,
        .length = text.len,
        .digest = protocol.contentDigest(text),
    };
    return command;
}

pub fn canonicalCwd(io: std.Io, buffer: []u8) ![]const u8 {
    var directory = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer directory.close(io);
    const length = try directory.realPath(io, buffer);
    return buffer[0..length];
}

pub const testing_absent_model_evidence: protocol.Bounded(775) = .{
    .bytes = .{1} ++ @as([774]u8, @splat(0)),
    .len = 7,
};

pub fn expectNoOrigins(storage: *Store) !void {
    try std.testing.expectEqual(0, try queryU64(storage, "SELECT count(*) FROM session_origin", .{}));
}

pub fn configureTestSession(
    storage: *Store,
    key: []const u8,
) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    return createSession(storage, &try completeConfiguration(key, "", workspace, "model-a"));
}

pub fn createSession(storage: *Store, command: *const wire_request.ConfigureCommand) !protocol.Bounded(protocol.max_session_bytes) {
    const reply = try storage.configure(command, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

pub fn forkWhole(storage: *Store, source: []const u8, message: ?u64, window: u32) !change_ring.Id {
    const forking = @import("forking.zig");
    const fork = (try forking.openFork(storage, std.testing.io, source, message, .{})).opened;
    while (try forking.forkPage(storage, std.testing.io, &fork, window, .{}) == .more) {}
    try std.testing.expectEqual(.sealed, try forking.sealFork(storage, &fork, .{}));
    expectChecks(storage) catch |err| {
        std.debug.print("fork of {s} at {?d}, window {d}\n", .{ source, message, window });
        return err;
    };
    return fork;
}

pub fn homeDraws(count: u8) usize {
    return 64 * @as(usize, count);
}

pub fn pickHomeTool(unit: *@import("lane_unit.zig").Unit) !?action_domain.CoreWork {
    const capacity = action_domain.Capacity.fromFree(1, true);
    try std.testing.expect(try unit.submit(.{ .survey = .{ .paused = false, .capacity = capacity } }));
    while (!unit.advance()) unit.awaitForTesting();
    try unit.completion().survey;
    try std.testing.expect(try unit.submit(.{ .pick_core = capacity }));
    while (!unit.advance()) unit.awaitForTesting();
    return unit.completion().core_pick;
}

pub fn configureTestSessionHomedOn(storage: *Store, home: u8, count: u8, prefix: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var key: [64]u8 = undefined;
    for (0..homeDraws(count)) |index| {
        const name = try std.fmt.bufPrint(&key, "{s}-{d}", .{ prefix, index });
        if (count == storage.lanes().len and storage.bindRoot(name).index != home) continue;
        const candidate = try configureTestSession(storage, name);
        const id: change_ring.Id = candidate.slice()[0..change_ring.id_bytes].*;
        if (store_slice.home(&id, count) == home) return candidate;
    }
    return error.TestUnexpectedResult;
}

pub fn submitTestMessage(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    file_name: []const u8,
    key: []const u8,
    session_ref: []const u8,
    text: []const u8,
) !void {
    const file = try tmp.dir.createFile(std.testing.io, file_name, .{ .read = true });
    try file.writeStreamingAll(std.testing.io, text);
    try file.sync(std.testing.io);
    var command = try completeMessage(key, session_ref, file, text);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(storage.submitMessageWithModel(&command, null, .{}) == .accepted);
}

const HistoricalSeed = struct {
    const fixtures = @import("tests.zig");
    const content = @import("domain/content.zig");
    const Capture = @import("domain/creation.zig").Capture;
    const Target = union(enum) {
        metadata,
        instruction: struct { metadata: u64, ordinal: u64 },
        skill: struct { name: []const u8, admission: u64, position: u64 },
        agents_md: []const u8,
    };

    pub const Guards = error{CorruptStore};
    session: []const u8,
    target: Target,
    bytes: []const u8,
    body: content.Import,
    loaded: fixtures.TestingRound.head.Result = undefined,
    saved: ?u64 = null,
    derived: @import("domain/session_facts.zig").Derived(1) = undefined,

    fn insert(storage: *Store, session: []const u8, target: Target, bytes: []const u8) !u64 {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        var seed: HistoricalSeed = .{ .session = session, .target = target, .bytes = bytes, .body = .ofBytes(bytes, false) };
        try @import("transition.zig").apply(storage.bindToRef(session), fixtures.TestingScript(HistoricalSeed), &seed, .{});
        return seed.saved.?;
    }

    pub fn step(self: *HistoricalSeed, r: anytype, ran: u32) !fixtures.TestingAsk {
        if (ran == 0) {
            r.read(fixtures.TestingRound.head, .{ .session_ref = self.session }, &self.loaded);
            content.lookup(r, &self.body);
            return .round;
        }
        const head = self.loaded.head;
        if (self.saved != null) {
            (try r.positions(head)).derived(self.derived.head(0) orelse return error.CorruptStore);
            return .commit;
        }
        const id = try content.ContentCopy.saveBytes(r, &self.body, self.bytes) orelse return .round;
        self.saved = id;
        switch (self.target) {
            .metadata => {},
            .instruction => |source| {
                const entry: @import("domain/skills.zig").Entry = .{ .catalog_content_id = source.metadata, .content_id = id, .text = self.body.sized() };
                try entry.insert(r, head, source.ordinal);
            },
            .agents_md => |directory| {
                const record: Capture = .{ .kind = .agents_md, .name_or_directory = directory, .content_id = id, .bytes = self.body.length };
                try record.append(r, head, null);
            },
            .skill => |skill| {
                const record: Capture = .{ .kind = .skill, .name_or_directory = skill.name, .content_id = id, .bytes = self.body.length };
                try record.append(r, head, .{ .admission = skill.admission, .position = skill.position });
                self.derived.queue(r, &.{head.ref});
                return .round;
            },
        }
        return .commit;
    }
};

pub fn seedCatalog(storage: *Store, session: []const u8, encoded: []const u8, instruction: []const u8) !void {
    const metadata = try HistoricalSeed.insert(storage, session, .metadata, encoded);
    const ordinal = try queryU64(storage, "SELECT coalesce(max(entry_ordinal),0)+1 FROM conversation_entry WHERE session_ref=?1", .{session});
    _ = try HistoricalSeed.insert(storage, session, .{ .instruction = .{ .metadata = metadata, .ordinal = ordinal } }, instruction);
}

pub fn captureAgentsMd(storage: *Store, session: []const u8, directory: []const u8, text: []const u8) !void {
    _ = try HistoricalSeed.insert(storage, session, .{ .agents_md = directory }, text);
}

pub fn seedBound(storage: *Store, session: []const u8, admission_id: u64, bound: @import("domain/skills.zig").Bound) !void {
    for (bound.skills, 1..) |skill, position| {
        _ = try HistoricalSeed.insert(storage, session, .{ .skill = .{ .name = skill.name, .admission = admission_id, .position = position } }, skill.bytes);
    }
    for (bound.agents_md) |file| try captureAgentsMd(storage, session, file.directory, file.text);
}

pub fn submitTestMessageBound(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    file_name: []const u8,
    key: []const u8,
    session_ref: []const u8,
    text: []const u8,
    bound: @import("domain/skills.zig").Bound,
) !void {
    const file = try tmp.dir.createFile(std.testing.io, file_name, .{ .read = true });
    try file.writeStreamingAll(std.testing.io, text);
    try file.sync(std.testing.io);
    var command = try completeMessage(key, session_ref, file, text);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    const capture: @import("domain/skills.zig").MessageCapture = .{ .bound = bound };
    try std.testing.expect(storage.submitMessageCapturedSkills(&command, null, null, &capture, .{}) == .accepted);
}

pub const TestingAnswerPart = struct { encoded: []const u8, decoded: []const u8 };

pub const MessagePart = struct {
    bytes: []const u8,
    kind: @import("../InputCapture.zig").Incoming = .text,
};

pub fn submitTestMessageParts(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, session: []const u8, parts: []const MessagePart) !void {
    return submitTestMessagePartsWithSkills(storage, tmp, key, session, parts, null);
}

pub fn captureTestParts(tmp: *std.testing.TmpDir, capture: *@import("../InputCapture.zig"), used: *std.atomic.Value(u64), parts: []const MessagePart) !@import("../InputCapture.zig").Loan {
    const spool = try tmp.dir.createFile(std.testing.io, "test-parts-spool", .{ .read = true });
    errdefer spool.close(std.testing.io);
    const index = try tmp.dir.createFile(std.testing.io, "test-parts-index", .{ .read = true });
    errdefer index.close(std.testing.io);
    try tmp.dir.deleteFile(std.testing.io, "test-parts-spool");
    try tmp.dir.deleteFile(std.testing.io, "test-parts-index");
    capture.init(std.testing.io, spool, index, .{ .used = used, .limit = 4 * 1024 * 1024 });
    errdefer capture.close();
    for (parts) |part| {
        try capture.begin(part.kind, part.bytes.len);
        var at: usize = 0;
        while (at < part.bytes.len) {
            var allowance = part.bytes.len - at;
            at += try capture.append(part.bytes[at..], &allowance, false);
        }
        try capture.end();
    }
    return capture.seal();
}

pub fn submitTestMessagePartsWithSkills(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, session: []const u8, parts: []const MessagePart, captured: ?*const @import("domain/skills.zig").MessageCapture) !void {
    const custody = @import("../content_custody.zig");
    var used: std.atomic.Value(u64) = .init(0);
    var capture: @import("../InputCapture.zig") = undefined;
    const loan = try captureTestParts(tmp, &capture, &used, parts);
    defer capture.close();
    var command: custody.MessageCommand = .{};
    try command.key.set(key);
    try command.session.set(session);
    const reply = if (captured) |skills|
        try storage.submitMessagePartsCapturedSkillsForTesting(&command, loan, null, skills)
    else
        try storage.submitMessageParts(&command, loan, null, .{});
    try std.testing.expect(reply == .accepted);
}

pub fn settleTestActionParts(storage: *Store, tmp: *std.testing.TmpDir, binding: @import("domain/action.zig").ActionAttemptBinding, parts: []const MessagePart) !void {
    var used: std.atomic.Value(u64) = .init(0);
    var capture: @import("../InputCapture.zig") = undefined;
    const loan = try captureTestParts(tmp, &capture, &used, parts);
    defer capture.close();
    const reply = (try storage.settleActionAttemptParts(binding, .succeeded, loan, .{})).outcome;
    try std.testing.expectEqual(@import("domain/action.zig").ActionSettlement.Outcome.effect, reply);
}

pub const ConversationRows = struct {
    session: Bounded(session_id.max_reference_bytes) = .{},
    end: u64 = 0,
    before_position: u64 = 0,
    before_ordinal: u64 = 0,
};

pub fn conversationRows(storage: *Store, request: ConversationRows) !@import("../activity_facts.zig").Page {
    return store_core.activityPageForTesting(storage, .{
        .session = request.session,
        .direction = .backward,
        .kinds = .initMany(&.{ .user, .assistant, .tool_result, .hosted_call }),
        .end = if (request.end == 0) null else request.end,
        .position = request.before_position,
        .ordinal = if (request.before_position == 0) null else request.before_ordinal,
    });
}

pub fn testingPublicProjection(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    parts: []const TestingAnswerPart,
) !protocol.ReadActivityContent {
    const session = try configureTestSession(storage, "projection-config");
    try answerTestTurn(storage, tmp, session.slice(), "projection", parts);
    const page = try store_core.activityPageForTesting(storage, .{ .session = session, .direction = .backward, .kinds = .initOne(.assistant) });
    try std.testing.expect(page.items[0].value == .assistant);
    return .{ .session = session, .position = page.items[0].position };
}

pub fn answerTestTurn(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    session: []const u8,
    comptime name: []const u8,
    parts: []const TestingAnswerPart,
) !void {
    try submitTestMessage(storage, tmp, name ++ "-input", name ++ "-key", session, "input");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleAnswerTestTurn(storage, tmp, binding, name, parts);
}

pub fn settleAnswerTestTurn(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    comptime name: []const u8,
    parts: []const TestingAnswerPart,
) !void {
    return settleAnswerForTesting(storage, tmp, binding, name, parts, null);
}

pub fn settleImportedAnswerForTesting(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    comptime name: []const u8,
    parts: []const TestingAnswerPart,
    item: @import("domain/model_settlement.zig").ImportedItem,
) !void {
    return settleAnswerForTesting(storage, tmp, binding, name, parts, item);
}

fn settleAnswerForTesting(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    comptime name: []const u8,
    parts: []const TestingAnswerPart,
    imported: ?@import("domain/model_settlement.zig").ImportedItem,
) !void {
    var capacity: usize = 128;
    for (parts) |part| capacity += part.encoded.len + ",{\"type\":\"output_text\",\"text\":\"\"}".len;
    const source_buffer = try std.testing.allocator.alloc(u8, capacity);
    defer std.testing.allocator.free(source_buffer);
    var writer = std.Io.Writer.fixed(source_buffer);
    var digest = protocol.contentHasher();
    var decoded_length: u64 = 0;
    try writer.writeAll("{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[");
    for (parts, 0..) |part, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print("{{\"type\":\"output_text\",\"text\":\"{s}\"}}", .{part.encoded});
        digest.update(part.decoded);
        decoded_length += part.decoded.len;
    }
    try writer.writeAll("]}");
    const bytes = writer.buffered();
    const source = try tmp.dir.createFile(std.testing.io, name ++ "-source", .{ .read = true });
    defer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, bytes);
    try source.sync(std.testing.io);
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    var metadata_used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var metadata = try OutputMetadataWriter.init(std.testing.io, root_buffer[0..root_length], name ++ "-metadata", .{ .used = &metadata_used, .limit = 1 << 20 }, .{}, &retained);
    defer metadata.deinit();
    _ = try output_decode.recordItemForTesting(&metadata, source, 0, bytes.len, 0, .assistant_response);
    try metadata.sealForRead();
    const output = ValidatedOutput{
        .source = source,
        .source_length = bytes.len,
        .metadata = metadata.file,
        .item_count = 1,
        .call_count = 0,
        .answer_item_ordinal = 0,
        .answer_length = decoded_length,
        .answer_digest = digest.finalResult(),
        .ending = .whole,
        .model_evidence = testing_absent_model_evidence,
        .request_id = .{},
    };
    if (imported) |item| return storage.settleImportedOperation(binding, &output, item, .{});
    try storage.settleModelSuccess(binding, &output, .{});
}

pub fn setHistoryFloorForTesting(storage: *Store, operation: u64, text: []const u8, level: u64) !void {
    if (!@import("builtin").is_test) @compileError("test-only Store fixture");
    const digest = protocol.contentDigest(text);
    try exec(storage, "UPDATE model_call SET history_floor=(SELECT e.session_position FROM conversation_entry e " ++
        "LEFT JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal " ++
        "JOIN content c ON c.content_id=" ++ @import("domain/content.zig").entryContentSql("e", "i") ++ " " ++
        "WHERE e.session_ref=model_call.session_ref AND c.digest=?2 AND c.private=0),history_level=?3,history_dropped=0 WHERE operation_id=?1", .{ operation, Blob{ .bytes = &digest }, level });
}

pub fn turnEndedForTesting(storage: *Store, turn: u64, outcome: []const u8) !bool {
    if (!@import("builtin").is_test) @compileError("test-only Store fixture");
    return try queryU64(storage, "SELECT count(*) FROM turn WHERE turn_id=?1 AND outcome_code=?2", .{ turn, outcome }) == 1;
}

pub fn settleStreamForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, name: []const u8, sse: []const u8, codec: protocol.Codec, operation: output_format.ModelOperationKind) !void {
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const source = try tmp.dir.createFile(std.testing.io, name, .{ .read = true });
    defer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, sse);
    try source.sync(std.testing.io);
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, root, "stream-metadata", .{ .used = &used, .limit = 1 << 20 }, .{}, &retained);
    defer metadata.deinit();
    var event_data: output_decode.EventData = undefined;
    try event_data.init(std.testing.io, root, "stream-event-data", .{ .used = &used, .limit = 1 << 20 }, false, &retained);
    defer event_data.deinit();
    var interpreted: output_decode.Interpretation = undefined;
    output_decode.interpret(output_decode.testingInterpret(), codec, std.testing.io, source, sse.len, &metadata, &event_data, operation, .{}, output_decode.testingProviderFailure(), &interpreted);
    const accepted = switch (interpreted) {
        .accepted => |*value| value,
        .rejected => |*rejected| return rejected.reason,
    };
    const result = accepted.output;
    try storage.settleModelSuccess(binding, &.{
        .source = result.source,
        .source_length = result.source_length,
        .metadata = metadata.file,
        .item_count = result.item_count,
        .call_count = result.call_count,
        .returned_effort = result.returned_effort,
        .answer_item_ordinal = result.answer_item_ordinal,
        .answer_length = result.answer_length,
        .answer_digest = result.answer_digest,
        .ending = result.ending,
        .model_evidence = accepted.model_evidence,
        .request_id = .{},
    }, .{});
}

pub fn settleCompactionForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, kinds: []const OutputItemKind) !void {
    if (!@import("builtin").is_test) @compileError("test-only Store fixture");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = try arena.allocator().alloc([]const u8, kinds.len);
    for (kinds, items, 0..) |kind, *item, ordinal| {
        const fields: []const u8 = switch (kind) {
            .reasoning => ",\"summary\":[],\"encrypted_content\":\"opaque\"",
            .function_call => ",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\"",
            .compaction => ",\"encrypted_content\":\"opaque\"",
            .web_search_call => ",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\"}",
            .reasoning_deadline => ",\"deadline\":\"2026-12-13T01:41:46Z\",\"reason\":\"activated\"",
            .current_time_reminder => ",\"current_time\":\"2026-12-12T02:07:50Z\"",
            .clock_call => ",\"call_id\":\"k\"",
            .configuration_update => ",\"reasoning\":{\"effort\":\"high\"}",
            .clock_call_output => ",\"call_id\":\"k\",\"output\":\"2026-12-12T02:07:51Z\"",
            .message => ",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\"}]",
        };
        item.* = try std.fmt.allocPrint(arena.allocator(), "{{\"type\":\"{s}\",\"id\":\"{s}-{d}\"{s}}}", .{ @tagName(kind), @tagName(kind), ordinal, fields });
    }
    if (std.mem.indexOfScalar(OutputItemKind, kinds, .compaction) == null) return settleItemsForTesting(storage, tmp, binding, items, "");
    var stream: std.Io.Writer.Allocating = .init(arena.allocator());
    for (items, 0..) |item, ordinal| try stream.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}}}\n\n", .{ ordinal, item });
    try stream.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n");
    try settleStreamForTesting(storage, tmp, binding, "compaction-output", stream.written(), .@"openai-responses/1", .compaction);
}

pub fn settleItemsForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, items: []const []const u8, answer: []const u8) !void {
    return settleSelectedItemsForTesting(storage, tmp, binding, items, null, answer);
}

pub fn settleItemsForTestingWithUsage(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, items: []const []const u8, answer: []const u8, usage: []const u8) !void {
    return settleSelectedItemsAndUsageForTesting(storage, tmp, binding, items, null, answer, usage);
}

pub fn settleSelectedItemsForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, items: []const []const u8, selected: ?u64, answer: []const u8) !void {
    return settleSelectedItemsAndUsageForTesting(storage, tmp, binding, items, selected, answer, null);
}

fn settleSelectedItemsAndUsageForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, items: []const []const u8, selected: ?u64, answer: []const u8, usage: ?[]const u8) !void {
    if (!@import("builtin").is_test) @compileError("test-only Store fixture");
    const source = try tmp.dir.createFile(std.testing.io, "items-output", .{ .read = true, .truncate = true });
    defer source.close(std.testing.io);
    var root: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root);
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var metadata = try OutputMetadataWriter.init(std.testing.io, root[0..root_length], "items-metadata", .{ .used = &used, .limit = 1 << 20 }, .{}, &retained);
    defer metadata.deinit();
    var offset: u64 = 0;
    var answer_item: ?u64 = null;
    var calls: u64 = 0;
    for (items, 0..) |bytes, ordinal| {
        try source.writeStreamingAll(std.testing.io, bytes);
        try source.sync(std.testing.io);
        const record = try output_decode.recordItemForTesting(&metadata, source, offset, bytes.len, ordinal, .assistant_response);
        if (record.kind == .message) answer_item = ordinal;
        if (record.kind == .function_call) calls += 1;
        offset += bytes.len;
    }
    if (usage) |bytes| {
        try source.writeStreamingAll(std.testing.io, bytes);
        try source.sync(std.testing.io);
        try metadata.append(&.{
            .tag = .usage,
            .start = offset,
            .length = bytes.len,
            .content_digest = protocol.contentDigest(bytes),
            .usage = try output_decode.readUsageForTesting(std.testing.io, source, offset, bytes.len),
        });
        offset += bytes.len;
    }
    try metadata.sealForRead();
    try storage.settleModelSuccess(binding, &.{
        .source = source,
        .source_length = offset,
        .metadata = metadata.file,
        .item_count = items.len,
        .call_count = calls,
        .answer_item_ordinal = selected orelse answer_item,
        .answer_length = answer.len,
        .answer_digest = protocol.contentDigest(answer),
        .ending = .whole,
        .model_evidence = testing_absent_model_evidence,
        .request_id = .{},
    }, .{});
}

pub const content_beside_tools = "SELECT count(*) FROM content WHERE (content_id NOT IN (SELECT description_content_id FROM tool_record) " ++
    "AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record)) OR content_id IN (SELECT instructions_content_id FROM session_revision) " ++
    "OR content_id IN (SELECT output_schema_content_id FROM session_revision WHERE output_schema_content_id IS NOT NULL)";

pub fn observeCommandForTesting(storage: *Store, key: []const u8) !command_domain.CommandObservation {
    var out: store_core.Observed = undefined;
    try storage.observeCommand(key, null, &out);
    return out.full.observation;
}

pub const operation_offer_migration_seed: [:0]const u8 =
    "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) " ++
    "SELECT 'offer-migration-update',1,'d8mv7p',input_digest,1,'',2,0,100 FROM core_command WHERE command_key='fixture-answer-config';" ++
    "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label) " ++
    "SELECT session_ref,2,'offer-migration-update',workspace,provider,model,instructions_content_id,0,tool_set_id,2,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label FROM session_revision WHERE session_ref='d8mv7p' AND revision=1;" ++
    "UPDATE session SET revision=2,loaded_tool_set_id=2,next_position=100 WHERE session_ref='d8mv7p';" ++
    "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at) " ++
    "VALUES(99,1,'d8mv7p',2,1,99,0,1,'failed',1)";

pub const operation_effort_migration_seed: [:0]const u8 =
    "UPDATE session SET codec='openai-responses/2' WHERE session_ref='d8mv7p';" ++
    "UPDATE session SET revision=3,reasoning_effort='high',next_position=16,label='unrelated' WHERE session_ref='d8mv7p';" ++
    "UPDATE model_operation SET reasoning_effort='low' WHERE operation_id=1;" ++
    "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) SELECT 'effort-migration-high',1,'d8mv7p',input_digest,1,'',2,0,100 FROM core_command WHERE command_key='fixture-answer-config';" ++
    "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) SELECT 'effort-migration-last',1,'d8mv7p',input_digest,1,'',3,0,101 FROM core_command WHERE command_key='fixture-answer-config';" ++
    "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label) " ++
    "SELECT session_ref,2,'effort-migration-high',workspace,provider,model,instructions_content_id,0,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,'high',label FROM session_revision WHERE session_ref='d8mv7p' AND revision=1;" ++
    "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label) " ++
    "SELECT session_ref,3,'effort-migration-last',workspace,provider,model,instructions_content_id,0,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,'high','unrelated' FROM session_revision WHERE session_ref='d8mv7p' AND revision=1;" ++
    "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at) VALUES('d8mv7p',6,0,2,'reasoning_effort',1793781800),('d8mv7p',14,0,3,'label',1793781801);" ++
    "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,resolution_code,resolved_at,tool_set_id) " ++
    "VALUES(99,1,'d8mv7p',2,1,7,0,0,'high',0,1,'answer',1793781800,4),(100,1,'d8mv7p',2,1,11,1,0,'high',1,1,'compacted',1793781800,4);" ++
    "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count) " ++
    "SELECT 100,0,'d8mv7p',12,4,1,item_id_digest,0,0,4,0 FROM model_output_item WHERE operation_id=1 AND item_ordinal=0;" ++
    "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,reasoning_effort,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id) " ++
    "VALUES(101,1,'d8mv7p',3,1,15,0,'high',1,0,1793781801,4)";

pub const EffortMigrationChoice = enum {
    retained,
    back_to_top,
    new_choice,
    legacy_new_choice,

    pub fn sql(choice: EffortMigrationChoice) [:0]const u8 {
        return switch (choice) {
            .retained => "UPDATE session SET label=label WHERE session_ref='d8mv7p'",
            .back_to_top => "UPDATE session_revision SET reasoning_effort='low' WHERE session_ref='d8mv7p' AND revision=3;UPDATE session SET reasoning_effort='low' WHERE session_ref='d8mv7p';UPDATE model_operation SET reasoning_effort='low' WHERE operation_id=101;UPDATE session_change SET field='reasoning_effort' WHERE session_ref='d8mv7p' AND revision=3",
            .new_choice => "UPDATE session_revision SET reasoning_effort='xhigh' WHERE session_ref='d8mv7p' AND revision=3;UPDATE session SET reasoning_effort='xhigh' WHERE session_ref='d8mv7p';UPDATE model_operation SET reasoning_effort='xhigh' WHERE operation_id=101;UPDATE session_change SET field='reasoning_effort' WHERE session_ref='d8mv7p' AND revision=3",
            .legacy_new_choice => "UPDATE session_revision SET reasoning_effort='xhigh' WHERE session_ref='d8mv7p' AND revision=3;UPDATE session SET reasoning_effort='xhigh' WHERE session_ref='d8mv7p';UPDATE model_operation SET reasoning_effort='xhigh' WHERE operation_id=101",
        };
    }
};

pub fn timingSource(values: *@import("../model_timing.zig").Values) @import("../model_timing.zig").Source {
    return .{ .context = values, .read = struct {
        fn read(raw: *anyopaque, _: u64, _: std.Io) @import("../model_timing.zig").Values {
            return @as(*@import("../model_timing.zig").Values, @ptrCast(@alignCast(raw))).*;
        }
    }.read };
}

pub fn settleModelFailureWithTimings(storage: *Store, binding: AttemptBinding, failure: @import("domain/model_settlement.zig").ModelFailure, disposition: @import("domain/model_settlement.zig").ModelFailureClass, timings: @import("../model_timing.zig").Values, faults: @import("Store.zig").Faults) !void {
    var values = timings;
    const original = storage.modelTimingSource().*;
    storage.modelTimingSource().* = timingSource(&values);
    defer storage.modelTimingSource().* = original;
    return storage.settleModelAttemptFailure(binding, failure, disposition, faults);
}

pub fn fenceForTesting(storage: *Store, err: anyerror) void {
    store_core.fence(storage, err) catch {};
}

const growth = @import("work_meter.zig");
pub const self_checks = @import("self_checks.zig");

pub fn replay(engine: Engine, mixed: bool, n: usize, cases: []const std.builtin.TestFn) !void {
    const helpers = @import("tests.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const Peers = struct {
        var ids: std.Random.DefaultPrng = undefined;
        fn draw(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            if (bytes.len != protocol.session_id_bytes) return std.testing.io.randomSecure(bytes);
            ids.random().bytes(bytes);
        }
    };
    Peers.ids = .init(4881);
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.randomSecure = Peers.draw;
    io.vtable = &vtable;
    try testingStore(&.{ .engine = engine }, &storage, &tmp, io);
    {
        errdefer storage.close() catch unreachable;
        var key: [64]u8 = undefined;
        const width = if (mixed) n / 8 else 0;
        const Session = protocol.Bounded(protocol.max_session_bytes);
        const sessions = try std.testing.allocator.alloc(Session, n);
        defer std.testing.allocator.free(sessions);
        for (sessions, 0..) |*ref, i| {
            const name = try std.fmt.bufPrint(&key, "peer-{d}", .{i});
            ref.* = if (i >= width and i < 2 * width) try helpers.configurePeerSender(&storage, name) else try configureTestSession(&storage, name);
        }
        if (mixed) {
            for (0..n) |i| {
                const input = try std.fmt.bufPrint(&key, "history-{d}", .{i});
                try submitTestMessage(&storage, &tmp, input, input, sessions[0].slice(), "old");
                const turn = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                try settleAnswerTestTurn(&storage, &tmp, turn, "peer-answer", &.{.{ .encoded = "ok", .decoded = "ok" }});
            }
            for (sessions[width .. 2 * width]) |sender| {
                const binding = try helpers.proposeMessageAgent(&storage, &tmp, sender.slice(), sessions[0].slice(), "hello");
                try std.testing.expect(try storage.sendAgentMessage(binding, sessions[0].slice(), .{}) == .queued);
            }
        }
        for (sessions[2 * width ..], 2 * width..) |ref, i| {
            if (i < 3 * width) {
                var archive: protocol.SessionArchiveCommand = .{ .session = ref };
                try archive.key.set(try std.fmt.bufPrint(&key, "archive-{d}", .{i}));
                try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
                continue;
            }
            const input = try std.fmt.bufPrint(&key, "message-{d}", .{i});
            try submitTestMessage(&storage, &tmp, input, input, ref.slice(), "run");
            if (mixed and i >= 7 * width) continue;
            const turn = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            if (i < 4 * width) {
                const stop = try helpers.completeSessionStop(try std.fmt.bufPrint(&key, "stop-{d}", .{i}), ref.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            } else if (i >= 5 * width) try helpers.settleTwoActionsForTesting(&storage, &tmp, turn, try std.fmt.bufPrint(&key, "calls-{d}", .{i}));
        }
        try std.testing.expectEqual(n, try queryU64(&storage, "SELECT count(*) FROM session", .{}));
        try std.testing.expectEqual(if (mixed) n / 8 else 0, try queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
    }
    const saved = Template.bytes;
    defer Template.bytes = saved;
    if (engine == .sqlite) {
        try storage.close();
        Template.bytes = try tmp.dir.readFileAlloc(io, "store.sqlite3", std.testing.allocator, .unlimited);
    } else mysql_testing.neighbours = &storage;
    defer if (engine == .sqlite) std.testing.allocator.free(Template.bytes) else {
        mysql_testing.neighbours = null;
        storage.close() catch unreachable;
    };
    for (cases) |scenario| {
        std.debug.print("CASE {d} {s} {s}\n", .{ n, if (mixed) "mixed" else "waiting", scenario.name });
        try growth.measure(scenario.func);
    }
}
