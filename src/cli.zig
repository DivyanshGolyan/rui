const credential_location = @import("credential_location.zig");
const std = @import("std");
const terminal = @import("terminal.zig");
const provider_route = @import("provider_route.zig");
const host_endpoint = @import("host_endpoint.zig");
const utf8_validation = @import("utf8_validation.zig");
const TerminalEditor = @import("TerminalEditor.zig");
const TerminalText = @import("TerminalText.zig");
const stderr = @import("stderr.zig");
const AnswerRenderer = @import("AnswerRenderer.zig");
const Overview = @import("Overview.zig");
const session_reads = @import("session_reads.zig");
const overview_view = @import("overview_view.zig");
const caller_error = @import("caller_error.zig");
const caller_exit = @import("caller_exit.zig");
const caller_rejection = @import("caller_rejection.zig");

var exit_status: caller_exit.Status = .done;

fn recordExit(status: caller_exit.Status) void {
    exit_status = exit_status.merge(status);
}
const cli_value = @import("cli_value.zig");
const cli_args = @import("cli_args.zig");
const cli_invocation = @import("cli_invocation.zig");
const store_target = @import("store_target.zig");
const configure_outcome = @import("configure_outcome.zig");
const configure_input = @import("configure_input.zig");
const json_ascii = @import("json_ascii.zig");
const client = @import("client.zig");
const HostStartupWait = @import("HostStartupWait.zig");
const protocol_reply = @import("protocol_reply.zig");
const codex_auth = @import("codex_auth.zig");
const provider_login = @import("provider_login.zig");
const codex_credentials = @import("codex_credentials.zig");
const chatgpt_plan_login = @import("chatgpt_plan_login.zig");
const mcp_commands = @import("mcp_commands.zig");
const model_adapter = @import("model_adapter.zig");
const providers = @import("providers.zig");
const api_key = @import("api_key.zig");
const host_start = @import("host_start.zig");
const host_serve_runtime = @import("host_serve_runtime.zig");
const host_settings = @import("host_settings.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const launch_transfer = @import("host_launch_transfer.zig");
const start_report = @import("start_report.zig");
const new_session_selection = @import("new_session_selection.zig");
const platform = @import("platform.zig");
const host_drain = @import("host_drain.zig");
const preferences = @import("preferences.zig");
const defaults_report = @import("defaults_report.zig");
const status_page = @import("status_page.zig");
const ChatInfo = @import("chat_info.zig");
const model_capability = @import("model_capability.zig");
const slash_commands = @import("slash_commands.zig").conversation;
const session_view = @import("session_view.zig");
const provider_selection = @import("provider_selection.zig");
const protocol = @import("protocol.zig");
const request_record = @import("request_record.zig");
const signal_stack = @import("signal_stack.zig");
const product_defaults = @import("product_defaults.zig");
const test_poll = @import("test_poll");
const fixture_reach = @import("fixture_reach.zig");

pub const std_options = @import("runtime_options.zig").options;

extern "c" fn rui_launch_detached(executable: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, argc: usize) c_int;
extern "c" fn rui_launch_detached_observed(executable: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, argc: usize, startup_read: *c_int) c_int;

test "detached launcher reports exec failure before claiming Host readiness" {
    const argv = [_:null]?[*:0]const u8{"/rui-no-such-executable"};
    try std.testing.expectEqual(@as(c_int, 2), rui_launch_detached(argv[0].?, &argv, argv.len));
}

pub fn main(init: std.process.Init) !void {
    {
        var recording: fixture_reach.Recording = .{};
        try recording.start(init.io);
        defer recording.finish(init.io);
        if (run(init)) |_| return else |err| settleFailure(.of(err));
    }
    std.process.exit(@backingInt(exit_status));
}

fn settleFailure(failure: caller_exit.FinalFailure) void {
    switch (failure) {
        .report => |code| reportCallerCode(code),
        .record_if_done => |status| if (exit_status == .done) recordExit(status),
        .restart_unconfirmed => recordExit(.unconfirmed),
    }
}

test "CLI-34 reported restart uncertainty retains its exit status" {
    const saved_status = exit_status;
    defer exit_status = saved_status;
    exit_status = .done;
    try std.testing.expectEqual(.report, std.meta.activeTag(caller_exit.FinalFailure.of(error.HostRestartFailed)));
    settleFailure(.of(error.HostRestartUnconfirmed));
    try std.testing.expectEqual(caller_exit.Status.unconfirmed, exit_status);
}

var failure_held: caller_error.Held = .{ .resource = "session", .operation = "start", .not_sent = false };
var failure_store: [protocol.max_store_bytes]u8 = undefined;

noinline fn reportCallerCode(code: caller_error.Code) void {
    var buffer: [4 * protocol.max_store_bytes + 2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    caller_error.writeLine(&writer, code, failure_held) catch {
        stderr.diagnosticBytes("rui: internal diagnostic could not be rendered. Report this to the Rui maintainer. [internal_unexpected]\n");
        recordExit(.unclassified);
        return;
    };
    stderr.diagnosticBytes(writer.buffered());
    recordExit(caller_exit.forCode(.not_sent, code));
}

fn run(init: std.process.Init) !void {
    try signal_stack.attachMain();
    try @import("self_executable.zig").pin(init.io);
    const allocator = std.heap.c_allocator;
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args = try allocator.alloc([]const u8, raw_args.len);
    defer allocator.free(args);
    for (raw_args, args) |raw, *arg| arg.* = raw;
    var facts: cli_invocation.Facts = .{ .args = args };
    while (true) switch (cli_invocation.next(facts, init.arena.allocator())) {
        .host_coordinator => return @import("host_coordinator.zig").run(init, allocator),
        .host_check_connection => return @import("host_start.zig").runDraftConnectionCheck(init),
        .root_help => return std.Io.File.stdout().writeStreamingAll(init.io, usage_text),
        .version => return std.Io.File.stdout().writeStreamingAll(init.io, @import("build_identity.zig").versionLine()),
        .profile => |request| return runProfile(init, request),
        .upgrade => |request| return runUpgrade(init, request),
        .publish_install => |tail| return publishInstall(init, tail),
        .installation => |kind| switch (kind) {
            .path => {
                const advice = @import("installation_path.zig");
                const home = init.environ_map.get("HOME") orelse return error.HomeUnavailable;
                var observed = try advice.inspect(allocator, init.io, home, init.environ_map.get("PATH") orelse "");
                defer observed.deinit(allocator);
                var output: std.Io.Writer.Allocating = .init(allocator);
                defer output.deinit();
                const shell = std.fs.path.basename(init.environ_map.get("SHELL") orelse "");
                const dialect: advice.Dialect = if (std.mem.eql(u8, shell, "fish")) .fish else .bourne;
                try advice.writeForShell(&output.writer, &observed, home, dialect);
                return std.Io.File.stdout().writeStreamingAll(init.io, output.written());
            },
            .state => {
                const advice = @import("installation_path.zig");
                const home = init.environ_map.get("HOME") orelse return error.HomeUnavailable;
                var observed = try advice.inspect(allocator, init.io, home, init.environ_map.get("PATH") orelse "");
                defer observed.deinit(allocator);
                var line: [16]u8 = undefined;
                return std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "{s}\n", .{@tagName(observed.state)}));
            },
            .facts => |fields| {
                var output: [160]u8 = undefined;
                return std.Io.File.stdout().writeStreamingAll(init.io, try installationFacts(&output, fields));
            },
        },
        .new_session => |tail| return @call(.never_inline, newSession, .{ init, tail }) catch |err| return if (caller_exit.reportedByOwner(err)) reportedFailure(err) else err,
        .resource_help => |resource| return printHelp(init.io, .{ .resource = resource }),
        .command_help => |definition| {
            failure_held.resource = @tagName(definition.resource);
            failure_held.operation = definition.name;
            return printHelp(init.io, .{ .command = definition });
        },
        .refused => |refused| {
            switch (refused) {
                .syntax => |syntax| {
                    failure_held.resource = @tagName(syntax.resource);
                    failure_held.operation = syntax.operation;
                },
                .missing => |missing| {
                    failure_held.resource = @tagName(missing.resource);
                    failure_held.operation = missing.definition.name;
                },
                else => {},
            }
            var buffer: [4096]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            cli_invocation.writeRefusal(&writer, refused) catch unreachable;
            stderr.diagnosticBytes(writer.buffered());
            return error.InvalidInvocation;
        },
        .stat_record => |record| {
            failure_held.resource = @tagName(record.resource);
            failure_held.operation = record.operation;
            _ = std.Io.Dir.cwd().statFile(init.io, record.path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    facts.record_exists = false;
                    continue;
                },
                else => return err,
            };
            facts.record_exists = true;
        },
        .dispatch => |route| {
            failure_held.resource = @tagName(route.parsed.definition.resource);
            failure_held.operation = route.parsed.definition.name;
            dispatch(init, route.command, &route.parsed, args) catch |err| {
                if (err == error.EnvironmentTooLarge) reportEnvironmentTooLarge(.{ .map = init.environ_map });
                return err;
            };
            try postCommandHold(init);
            return;
        },
    };
}

fn installationFacts(output: []u8, fields: ?cli_invocation.SqliteHeader) ![]const u8 {
    const schema = @import("store.zig");
    var writer = std.Io.Writer.fixed(output);
    try writer.print("{{\"schema_version\":{d},\"minimum_schema_version\":{d}", .{ schema.schema_version, schema.minimum_schema_version });
    if (fields) |header| {
        if (schema.sqliteHeaderOpening(header.application_id, header.user_version)) |opening| {
            try writer.print(",\"saved_version\":{d},\"opening\":\"{s}\"", .{ header.user_version, @tagName(opening) });
        }
    }
    try writer.writeAll("}\n");
    return writer.buffered();
}

fn reportedFailure(err: anyerror) anyerror {
    if (err != error.CallerFailure) recordExit(caller_exit.knownError(err));
    return error.Reported;
}

noinline fn printHelp(io: std.Io, topic: union(enum) { resource: cli_args.Resource, command: cli_args.Definition }) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    switch (topic) {
        .resource => |resource| try cli_args.resourceHelp(resource, &writer.interface),
        .command => |definition| try definition.help(&writer.interface),
    }
    return writer.flush();
}

noinline fn reportEnvironmentTooLarge(environment: client.Environment) void {
    const advice = " Unset or shorten them, then recover the saved request with rui request recover.\n";
    var buffer: ["rui: ".len + client.Environment.too_large_bytes + advice.len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.writeAll("rui: ") catch unreachable;
    environment.describeTooLarge(&writer) catch unreachable;
    writer.writeAll(advice) catch unreachable;
    stderr.diagnostic("{s}", .{writer.buffered()});
}

noinline fn reportParseProblem(problem: cli_args.Refusal, resource: ?[]const u8, operation: ?[]const u8, unchanged: ?[]const u8) void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    cli_invocation.writeParseProblem(&writer, problem, resource, operation, unchanged) catch unreachable;
    stderr.diagnosticBytes(writer.buffered());
}

fn dispatch(init: std.process.Init, command: cli_args.Command, parsed: *const cli_args.Parsed, args: []const []const u8) !void {
    if (parsed.get("session")) |id| {
        if (!protocol.validSessionId(id)) {
            return error.InvalidSession;
        }
    }
    if (command == .session_resume) if (parsed.positional) |id| {
        if (!protocol.validSessionId(id)) return error.InvalidSession;
    };
    if (command == .host_serve) {
        try @import("os/process.zig").applyHostMallocDefaults(init, args);
        return serve(init, parsed);
    }
    return clientCommand(init, command, parsed);
}

noinline fn clientCommand(init: std.process.Init, command: cli_args.Command, parsed: *const cli_args.Parsed) !void {
    switch (command) {
        .session_start => _ = try configure(init, .{ .io = init.io }, parsed, null, true, null),
        .session_configure => _ = try configure(init, .{ .io = init.io }, parsed, null, false, null),
        .session_send => try message(init, parsed, null),
        .session_inspect => try inspect(init, parsed),
        .session_list => try sessions(init, parsed),
        .session_search => try searchSessions(init, parsed),
        .diagnostics_show, .diagnostics_list => try readDiagnostics(init, command, parsed),
        .session_stop => try stopSession(init, parsed),
        .session_archive => try archiveSession(init, parsed, true),
        .session_unarchive => try archiveSession(init, parsed, false),
        .session_pin => try pinSession(init, parsed, true),
        .session_unpin => try pinSession(init, parsed, false),
        .session_interrupt_model => try interruptModel(init, parsed),
        .session_read_content => try readContent(init, parsed),
        .session_list_parts => try readPublicParts(init, parsed, .message, false),
        .session_read_part => try readPublicParts(init, parsed, .message, true),
        .session_resume => try resumeSession(init, parsed),
        .request_inspect => try observe(init, parsed),
        .request_wait => try waitRequest(init, parsed),
        .request_recover => try recover(init, parsed),
        .request_read_result => try readResult(init, parsed),
        .request_list => try requests(init),
        .action_read => try readAction(init, parsed),
        .action_background => try backgroundAction(init, parsed),
        .action_stop => try requestActionStop(init, parsed),
        .action_publish => try publishAction(init, parsed),
        .action_inspect => try inspectAction(init, .{ .io = init.io }, parsed.get("store"), parsed.get("session").?, (try parsed.number(u64, "action")).?),
        .action_allow => try decideAction(init, parsed, .allow_once),
        .action_deny => try decideAction(init, parsed, .deny),
        .action_read_call_id => try readActionContent(init, parsed, .call_id),
        .action_read_arguments => try readActionContent(init, parsed, .arguments),
        .action_list_parts => try readPublicParts(init, parsed, .action, false),
        .action_read_part => try readPublicParts(init, parsed, .action, true),
        .store_schema => {
            if (!std.mem.eql(u8, parsed.get("engine").?, "mysql")) return error.InvalidArguments;
            const store_schema = @import("store.zig");
            const parts = store_schema.mysqlSchemaExport(try parsed.number(u64, "from")) orelse {
                reportParseProblem(.{
                    .code = .count_malformed,
                    .token = "from",
                    .value = parsed.get("from"),
                    .accepted = .{ .grammar = std.fmt.comptimePrint("a decimal from {d} to {d}", .{ store_schema.minimum_schema_version, store_schema.schema_version }) },
                }, "store", "schema", null);
                return error.InvalidInvocation;
            };
            for (parts) |part| try std.Io.File.stdout().writeStreamingAll(init.io, part);
        },
        .store_check => if (parsed.get("engine")) |engine| {
            if (!std.mem.eql(u8, engine, "mysql")) return error.InvalidArguments;
            var buffer: [4096]u8 = undefined;
            var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
            try @import("store.zig").check_run.writeStatements(.mysql, &out.interface);
            try out.interface.flush();
        } else try checkStore(init, parsed.get("store")),
        .host_start, .host_pause, .host_status => try host(init, command, parsed),
        .mcp_list => try manageMcp(init, .list, parsed),
        .mcp_get => try manageMcp(init, .get, parsed),
        .mcp_add => try manageMcp(init, .add, parsed),
        .mcp_update => try manageMcp(init, .update, parsed),
        .mcp_enable => try manageMcp(init, .enable, parsed),
        .mcp_disable => try manageMcp(init, .disable, parsed),
        .mcp_remove => try manageMcp(init, .remove, parsed),
        .mcp_sign_in => try manageMcp(init, .sign_in, parsed),
        .mcp_sign_out => try manageMcp(init, .sign_out, parsed),
        .mcp_reload => {
            var fallback: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try reloadTools(init.io, init.gpa, try selectedStore(init, parsed.get("store"), &fallback), parsed.positional);
        },
        .host_restart => try @import("host_coordinator.zig").restartAll(init),
        .host_serve => unreachable,
        .host_set, .host_unset, .host_settings => try hostSettings(init, command, parsed),
        .defaults_inspect, .defaults_configure => try setup(init, parsed, .command_line),
        .auth_login => login(init, parsed.positional.?, parsed.has("device-code"), parsed.get("connection"), parsed.get("test-chatgpt-fixture-endpoint"), codex_auth.login) catch |err|
            return if (err == error.LoginInterrupted) loginCancelled() else err,
        .auth_logout => try planLogout(init, parsed.positional.?, parsed.get("connection"), parsed.get("test-chatgpt-fixture-endpoint")),
        .auth_status => {
            const readiness = localReadiness(init);
            try writeSignIns(init, &readiness);
        },
    }
}

const post_command_ready_fd_environment = "RUI_TEST_POST_COMMAND_READY_FD";
const post_command_release_fd_environment = "RUI_TEST_POST_COMMAND_RELEASE_FD";

fn postCommandHold(init: std.process.Init) !void {
    const ready_text = init.environ_map.get(post_command_ready_fd_environment);
    const release_text = init.environ_map.get(post_command_release_fd_environment);
    if (ready_text == null and release_text == null) return;
    if (ready_text == null or release_text == null) return error.IncompletePostCommandHold;
    const ready = try std.fmt.parseInt(std.posix.fd_t, ready_text.?, 10);
    const release = try std.fmt.parseInt(std.posix.fd_t, release_text.?, 10);
    try postCommandHoldDescriptors(ready, release);
}

fn postCommandHoldDescriptors(ready: std.posix.fd_t, release: std.posix.fd_t) !void {
    defer closeDescriptor(ready);
    defer closeDescriptor(release);
    const signal = [_]u8{1};
    if (std.c.write(ready, &signal, signal.len) != 1) return error.PostCommandHoldSignalFailed;
    var acknowledgment: [1]u8 = undefined;
    if (std.c.read(release, &acknowledgment, acknowledgment.len) != 1) return error.PostCommandHoldClosed;
}

fn signInPath(init: std.process.Init, comptime provider: protocol.Provider, buffer: []u8) ![]const u8 {
    return credential_location.default(init.environ_map, provider, buffer) catch |err| {
        if (err == error.HomeRequired) return homeRequired("the " ++ (comptime provider.facts().shown) ++ " credential is HOME/.config/rui/" ++ @tagName(provider) ++ ".json unless " ++ comptime credential_location.variable(provider) ++ " names it");
        return err;
    };
}

const SetupReader = defaults_report.Reader;

fn setup(init: std.process.Init, parsed: *const cli_args.Parsed, reader: SetupReader) !void {
    const home = init.environ_map.get("HOME") orelse {
        stderr.diagnostic("rui: setup needs an absolute HOME; no preferences saved.\n", .{});
        return error.HomeUnavailable;
    };
    const edit = try @import("setup_input.zig").edit(parsed);
    const changed = edit.changes();
    const local = localReadiness(init);
    const saved = if (edit.store == .set) preferences.Values{} else preferences.load(home) catch |err| return setupFailure(edit, err);
    var fallback_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const fallback = preferences.defaultStore(home, &fallback_buffer);
    const store = if (edit.store == .set) edit.store.set else saved.chosenStore(fallback);
    const paths: ?platform.Paths = if (store) |path| platform.resolveClientPaths(init.io, path) catch null else null;
    const overlay = if (paths != null) storeReadiness(init, store.?, local) else defaults_report.overlayStore(local, null);
    const readiness = overlay.readiness;
    const report_host: defaults_report.Host = if (paths) |*destination| switch (client.hostStatus(init.io, .{ .bound = destination }, null)) {
        .ready => |current| .{ .ready = current.capabilities },
        .unavailable => .unavailable,
        .fenced, .owned_unavailable => .owned_unavailable,
        .incompatible => .incompatible,
        .access_failure => .access_failure,
    } else .store_unavailable;
    const values = if (changed) preferences.updateForStore(home, edit, .{
        .providers = report_host.providers(readiness),
        .expected_store = if (edit.store == .keep) saved.store.slice() else if (paths) |*p| p.selector() else null,
    }) catch |err| return setupFailure(edit, err) else saved;
    if (parsed.get("model")) |model| try admitModel(model);
    var shown: [2]codex_auth.Shown = undefined;
    const accounts: defaults_report.Accounts = if (reader != .command_line) accountsOf(init, &readiness, &shown) else .{};
    const facts: defaults_report.Facts = .{
        .changed = changed,
        .values = values,
        .store = values.chosenStore(fallback),
        .saved_store = values.store.len != 0,
        .store_available = paths != null,
        .readiness = &readiness,
        .host = report_host,
        .accounts = accounts,
        .openai_key = overlay.key_source,
        .reader = reader,
        .names = signInNames(),
        .defaults = .{ .permission_mode = product_defaults.permission_mode },
    };
    if (reader == .command_line and edit.store != .keep) notice: {
        var bytes: [4 * std.Io.Dir.max_path_bytes + 256]u8 = undefined;
        var notice = std.Io.Writer.fixed(&bytes);
        defaults_report.writeStoreNotice(&notice, &facts) catch break :notice;
        stderr.diagnostic("{s}", .{notice.buffered()});
    }
    if (defaults_report.wantsJson(&facts)) return writeDefaultsJson(init.io, &facts);
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try defaults_report.writeText(&output.interface, &facts);
    try output.flush();
}

fn setupFailure(edit: preferences.Edit, err: anyerror) anyerror {
    if (err == error.InvalidPreferenceStore and edit.store == .set) holdStore(edit.store.set);
    const failure = preferenceFailure(err);
    stderr.diagnostic("{f}", .{preferences.failure(err).setupReport(edit.changes(), @tagName(caller_error.of(failure)))});
    return failure;
}

fn accountsOf(init: std.process.Init, readiness: *const provider_selection.Readinesses, shown: *[2]codex_auth.Shown) defaults_report.Accounts {
    return .{
        .plan = if (readiness.get(provider_route.nameOf(.chatgpt)).usable()) accountDetails(init, .chatgpt, &shown[0]) else null,
        .device = if (readiness.get(provider_route.nameOf(.codex)).usable()) accountDetails(init, .codex, &shown[1]) else null,
    };
}

fn accountDetails(init: std.process.Init, comptime provider: protocol.Provider, shown: *codex_auth.Shown) ?defaults_report.Account {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = signInPath(init, provider, &path_buffer) catch return null;
    codex_auth.localSignIn(path, codex_auth.nowSeconds(init.io), shown) catch return null;
    if (!shown.status.usable()) return null;
    var result: defaults_report.Account = .{ .email = shown.email.slice() };
    if (shown.expires_at > 0) {
        const day = (std.time.epoch.EpochSeconds{ .secs = @intCast(shown.expires_at) }).getEpochDay();
        const year_day = day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const seconds = @as(u64, @intCast(shown.expires_at)) % std.time.s_per_day;
        result.expiry = .{ .year = @intCast(year_day.year), .month = @intCast(month_day.month.numeric()), .day = @intCast(month_day.day_index + 1), .hour = @intCast(seconds / 3600), .minute = @intCast(seconds % 3600 / 60) };
    }
    return result;
}

fn signInNames() defaults_report.Names {
    var names: defaults_report.Names = .{ .shown = undefined, .login = undefined, .choices = comptime joinedProviders("|") };
    for (std.enums.values(protocol.Provider)) |provider| {
        names.shown[@backingInt(provider)] = provider.facts().shown;
        names.login[@backingInt(provider)] = provider.facts().login;
    }
    return names;
}

fn writeSignIns(init: std.process.Init, readiness: *const provider_selection.Readinesses) !void {
    var shown: [2]codex_auth.Shown = undefined;
    const accounts = accountsOf(init, readiness, &shown);
    var buffer: [1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const names = signInNames();
    try defaults_report.writeSignIns(&output.interface, readiness, accounts, &names, null);
    try output.flush();
}

fn planLogin(init: std.process.Init, record: credential_location.Record, fixture_endpoint: ?[]const u8) !void {
    var interrupt = LoginInterrupt.init();
    defer interrupt.deinit();
    const issuer = try planIssuer(init, record, fixture_endpoint);
    provider_login.chatgpt(init, record, issuer, planDisplay, .{ .fd = std.Io.File.stdin().handle, .read = readStdin }, loginInterrupted, struct {
        fn publish() bool {
            return login_state.cmpxchgStrong(.cancellable, .publishing, .acq_rel, .acquire) == null;
        }
    }.publish) catch |err| return switch (err) {
        error.HomeRequired => homeRequired("the ChatGPT credential and host id are in HOME/.config/rui unless " ++ comptime credential_location.variable(.chatgpt) ++ " names the credential"),
        error.SignInKindMismatch => crossKind(record),
        else => err,
    };
    if (record == .connection) return namedLoginReceipt(init, record.connection, .browser);
    const outcome = try finishLogin(init, .chatgpt, "Rui: Signed in to ChatGPT.\n") orelse return;
    try std.Io.File.stdout().writeStreamingAll(init.io, "A running Host that serves ChatGPT uses this sign-in from its next request; one started before you signed in needs a restart to serve it.\n");
    try std.Io.File.stdout().writeStreamingAll(init.io, conversationStart(.chatgpt, outcome));
}

fn crossKind(record: credential_location.Record) error{InvalidArguments} {
    const name = switch (record) {
        .connection => |named| named,
        .provider => |provider| provider.facts().shown,
    };
    stderr.diagnostic("rui auth login: {s} already holds the other kind of ChatGPT sign-in (browser or device code); run rui auth logout chatgpt --connection {s} first. Nothing was changed.\n", .{ name, name });
    return usage();
}

fn planDisplay(shown: chatgpt_plan_login.Shown) !void {
    std.debug.print("{f}", .{PlanShown{ .shown = shown }});
}

const PlanShown = struct {
    shown: chatgpt_plan_login.Shown,

    pub fn format(self: PlanShown, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const again = " Nothing was saved; run rui auth login chatgpt again.\n";
        switch (self.shown) {
            .link => |link| try writer.print(
                \\Sign in with ChatGPT. First sign in at https://chatgpt.com in your browser, then open this link in that browser:
                \\
                \\{s}
                \\
                \\If the page says your session has ended or is no longer valid, sign in at https://chatgpt.com, then open the link again.
                \\If the browser ends on a page that cannot load, copy its address and paste it here, then press enter.
                \\Waiting for the browser (ctrl+c cancels)...
                \\
            , .{link}),
            .stray_paste => |port| try writer.print("rui: that is not the address the browser ended on. Paste the whole address, which starts with http://127.0.0.1:{d}/auth/callback\n", .{port}),
            .failed => |failure| switch (failure) {
                .invalid_host_id => |path| try writer.print("rui: {s} does not hold a host id Rui wrote; move it aside and sign in again.\n", .{path}),
                .refused => |code| try writer.print("rui: ChatGPT did not grant the sign-in ({s}). Nothing was saved.\n", .{code}),
                .timed_out => try writer.print("rui: no sign-in answer arrived in {d} minutes." ++ again, .{chatgpt_plan_login.wait_minutes}),
                .no_answer_source => try writer.writeAll("rui: input ended and Rui could not listen for the browser, so no sign-in answer can arrive. Nothing was saved.\n"),
                .callback => |cause| try writer.print("rui: {s}" ++ again, .{switch (cause) {
                    .state_mismatch => "That answer is not from this sign-in.",
                    .client_id_mismatch => "ChatGPT answered for another app registration than the one Rui saved.",
                    .missing_client_id => "ChatGPT's answer did not name Rui's app registration.",
                    .damaged => "The sign-in answer was incomplete or damaged.",
                }}),
                .unreachable_service => |cause| try writer.print("rui: could not reach ChatGPT's sign-in service ({s})." ++ again, .{cause}),
                .exchange => |cause| try writer.print("rui: {s} Nothing was saved.\n", .{switch (cause) {
                    .plan_scope_missing => "You signed in, but ChatGPT did not let Rui use your plan. Allow it on the ChatGPT page, then run rui auth login chatgpt again.",
                    .code_refused => "ChatGPT refused the sign-in code. Run rui auth login chatgpt again for a new link.",
                    .not_for_this_sign_in => "ChatGPT's answer was not for this sign-in.",
                    .unreadable => "ChatGPT's answer could not be read.",
                }}),
            },
        }
    }
};

test "the terminal shows each plan sign-in value in the words the login printed before it took a display" {
    for ([_]struct { chatgpt_plan_login.Shown, []const u8 }{
        .{ .{ .link = "https://example.test/x" }, "Sign in with ChatGPT. First sign in at https://chatgpt.com in your browser, then open this link in that browser:\n\nhttps://example.test/x\n\nIf the page says your session has ended or is no longer valid, sign in at https://chatgpt.com, then open the link again.\nIf the browser ends on a page that cannot load, copy its address and paste it here, then press enter.\nWaiting for the browser (ctrl+c cancels)...\n" },
        .{ .{ .stray_paste = 1455 }, "rui: that is not the address the browser ended on. Paste the whole address, which starts with http://127.0.0.1:1455/auth/callback\n" },
        .{ .{ .failed = .{ .invalid_host_id = "/h/host-id" } }, "rui: /h/host-id does not hold a host id Rui wrote; move it aside and sign in again.\n" },
        .{ .{ .failed = .{ .refused = "access_denied" } }, "rui: ChatGPT did not grant the sign-in (access_denied). Nothing was saved.\n" },
        .{ .{ .failed = .timed_out }, "rui: no sign-in answer arrived in 30 minutes. Nothing was saved; run rui auth login chatgpt again.\n" },
        .{ .{ .failed = .no_answer_source }, "rui: input ended and Rui could not listen for the browser, so no sign-in answer can arrive. Nothing was saved.\n" },
        .{ .{ .failed = .{ .callback = .state_mismatch } }, "rui: That answer is not from this sign-in. Nothing was saved; run rui auth login chatgpt again.\n" },
        .{ .{ .failed = .{ .callback = .client_id_mismatch } }, "rui: ChatGPT answered for another app registration than the one Rui saved. Nothing was saved; run rui auth login chatgpt again.\n" },
        .{ .{ .failed = .{ .callback = .missing_client_id } }, "rui: ChatGPT's answer did not name Rui's app registration. Nothing was saved; run rui auth login chatgpt again.\n" },
        .{ .{ .failed = .{ .callback = .damaged } }, "rui: The sign-in answer was incomplete or damaged. Nothing was saved; run rui auth login chatgpt again.\n" },
        .{ .{ .failed = .{ .unreachable_service = "TransportFailed" } }, "rui: could not reach ChatGPT's sign-in service (TransportFailed). Nothing was saved; run rui auth login chatgpt again.\n" },
        .{ .{ .failed = .{ .exchange = .plan_scope_missing } }, "rui: You signed in, but ChatGPT did not let Rui use your plan. Allow it on the ChatGPT page, then run rui auth login chatgpt again. Nothing was saved.\n" },
        .{ .{ .failed = .{ .exchange = .code_refused } }, "rui: ChatGPT refused the sign-in code. Run rui auth login chatgpt again for a new link. Nothing was saved.\n" },
        .{ .{ .failed = .{ .exchange = .not_for_this_sign_in } }, "rui: ChatGPT's answer was not for this sign-in. Nothing was saved.\n" },
        .{ .{ .failed = .{ .exchange = .unreadable } }, "rui: ChatGPT's answer could not be read. Nothing was saved.\n" },
    }) |case| {
        var bytes: [1024]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&bytes, "{f}", .{PlanShown{ .shown = case[0] }}));
    }
}

fn readStdin(buffer: []u8) ?usize {
    return std.posix.read(std.Io.File.stdin().handle, buffer) catch 0;
}

const LogoutTarget = union(enum) {
    other_provider,
    bad_name,
    named: []const u8,
    default,

    fn of(provider: []const u8, connection_name: ?[]const u8) LogoutTarget {
        if (!std.mem.eql(u8, provider, "chatgpt")) return .other_provider;
        const given = connection_name orelse return .default;
        return if (@import("connection.zig").signInName(given)) .{ .named = given } else .bad_name;
    }
};

test "logout ends chatgpt sign-ins only, a named account when the name is valid" {
    const Row = struct { provider: []const u8, name: ?[]const u8, want: LogoutTarget };
    for ([_]Row{
        .{ .provider = "chatgpt", .name = null, .want = .default },
        .{ .provider = "chatgpt", .name = "work", .want = .{ .named = "work" } },
        .{ .provider = "chatgpt", .name = "Work", .want = .bad_name },
        .{ .provider = "chatgpt", .name = "", .want = .bad_name },
        .{ .provider = "chatgpt", .name = "codex", .want = .bad_name },
        .{ .provider = "chatgpt", .name = "chatgpt", .want = .bad_name },
        .{ .provider = "openai", .name = null, .want = .other_provider },
        .{ .provider = "openai", .name = "Bad Name", .want = .other_provider },
        .{ .provider = "", .name = "work", .want = .other_provider },
    }) |row| {
        const got = LogoutTarget.of(row.provider, row.name);
        try std.testing.expectEqual(std.meta.activeTag(row.want), std.meta.activeTag(got));
        if (row.want == .named) try std.testing.expectEqualStrings(row.want.named, got.named);
    }
}

fn planLogout(init: std.process.Init, provider: []const u8, connection_name: ?[]const u8, fixture_endpoint: ?[]const u8) !void {
    switch (LogoutTarget.of(provider, connection_name)) {
        .other_provider => {
            stderr.diagnostic("rui: rui auth logout signs out of chatgpt only; Rui keeps no sign-in to end for another provider.\n", .{});
            return usage();
        },
        .bad_name => {
            stderr.diagnostic("rui auth logout: --connection names an account: a lowercase letter then lowercase letters, digits and '-', at most {d} bytes, and not codex or chatgpt. Nothing was changed.\n", .{@import("connection.zig").max_name_bytes});
            return usage();
        },
        .named => |given| return namedLogout(init, given, fixture_endpoint),
        .default => {},
    }
    const issuer = try planIssuer(init, .{ .provider = .chatgpt }, fixture_endpoint);
    var browser_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const browser_path = credential_location.default(init.environ_map, .chatgpt, &browser_buffer) catch null;
    var device_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const device_path = credential_location.default(init.environ_map, .codex, &device_buffer) catch null;
    const receipt = logoutReceipt(chatgpt_plan_login.logout(init.io, browser_path, device_path, issuer));
    if (receipt.done) |line| try std.Io.File.stdout().writeStreamingAll(init.io, line);
    if (receipt.browser) |line| stderr.diagnosticBytes(line);
    if (receipt.device_code) |line| stderr.diagnosticBytes(line);
    if (receipt.failed()) {
        recordExit(.unclassified);
        return error.Reported;
    }
}

fn namedLogout(init: std.process.Init, name: []const u8, fixture_endpoint: ?[]const u8) !void {
    const record: credential_location.Record = .{ .connection = name };
    const issuer = try planIssuer(init, record, fixture_endpoint);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = credential_location.recordFile(init.environ_map, record, &buffer) catch {
        stderr.diagnostic("rui: could not end the ChatGPT sign-in {s}: Rui could not find its credential. Set RUI_<NAME>_CREDENTIAL_FILE for it to an absolute path, or leave it unset with HOME absolute, then run rui auth logout chatgpt --connection {s} again.\n", .{ name, name });
        recordExit(.unclassified);
        return error.Reported;
    };
    var text: [768]u8 = undefined;
    const said = namedLogoutText(&text, name, chatgpt_plan_login.logoutRecord(init.io, path, issuer));
    if (said.ok) try std.Io.File.stdout().writeStreamingAll(init.io, said.text) else {
        stderr.diagnosticBytes(said.text);
        recordExit(.unclassified);
        return error.Reported;
    }
}

const NamedLogout = struct { ok: bool, text: []const u8 };

fn namedLogoutText(buffer: []u8, name: []const u8, ended: chatgpt_plan_login.Ended) NamedLogout {
    const unconfirmed = "Rui deleted its tokens, but ChatGPT did not confirm it ended the browser sign-in. To end it there too, disconnect Rui in ChatGPT's settings.";
    const text = switch (ended) {
        .browser => |browser| switch (browser) {
            .revoked => std.fmt.bufPrint(buffer, "Rui: Signed out of ChatGPT as {s} in the browser.\n", .{name}),
            .unconfirmed => std.fmt.bufPrint(buffer, "Rui: Signed out of ChatGPT as {s} in the browser: " ++ unconfirmed ++ "\n", .{name}),
            .absent => std.fmt.bufPrint(buffer, "Rui: Not signed in as {s}; nothing changed.\n", .{name}),
            .failed, .unlocated => return .{ .ok = false, .text = std.fmt.bufPrint(buffer, "rui: still signed in to ChatGPT as {s}: Rui could not read or change its private credential; inspect it, then run rui auth logout chatgpt --connection {s} again.\n", .{ name, name }) catch "rui: still signed in.\n" },
        },
        .device_code => |device| switch (device) {
            .removed => std.fmt.bufPrint(buffer, "Rui: Signed out of ChatGPT as {s} with a device code.\n", .{name}),
            .absent => std.fmt.bufPrint(buffer, "Rui: Not signed in as {s}; nothing changed.\n", .{name}),
            .failed, .unlocated => return .{ .ok = false, .text = std.fmt.bufPrint(buffer, "rui: still signed in to ChatGPT as {s}: Rui could not read or change its private credential; inspect it, then run rui auth logout chatgpt --connection {s} again.\n", .{ name, name }) catch "rui: still signed in.\n" },
        },
    };
    return .{ .ok = true, .text = text catch "Rui: Signed out.\n" };
}

test "auth logout refuses every provider but chatgpt before it reads any credential" {
    const init: std.process.Init = undefined;
    for ([_][]const u8{ "codex", "openai", "ChatGPT" }) |provider| {
        try std.testing.expectError(error.InvalidArguments, planLogout(init, provider, null, null));
    }
}

test "a named logout says how that one sign-in ended, and fails while it may remain" {
    var buffer: [768]u8 = undefined;
    const Case = struct { chatgpt_plan_login.Ended, bool, []const u8 };
    for ([_]Case{
        .{ .{ .browser = .revoked }, true, "Rui: Signed out of ChatGPT as work in the browser.\n" },
        .{ .{ .device_code = .removed }, true, "Rui: Signed out of ChatGPT as work with a device code.\n" },
        .{ .{ .browser = .absent }, true, "Rui: Not signed in as work; nothing changed.\n" },
        .{ .{ .device_code = .absent }, true, "Rui: Not signed in as work; nothing changed.\n" },
    }) |case| {
        const said = namedLogoutText(&buffer, "work", case[0]);
        try std.testing.expectEqual(case[1], said.ok);
        try std.testing.expectEqualStrings(case[2], said.text);
    }
    const unconfirmed = namedLogoutText(&buffer, "work", .{ .browser = .unconfirmed });
    try std.testing.expect(unconfirmed.ok and std.mem.indexOf(u8, unconfirmed.text, "as work in the browser") != null and std.mem.indexOf(u8, unconfirmed.text, "did not confirm") != null);
    for ([_]chatgpt_plan_login.Ended{ .{ .browser = .failed }, .{ .browser = .unlocated }, .{ .device_code = .failed }, .{ .device_code = .unlocated } }) |ended| {
        const said = namedLogoutText(&buffer, "work", ended);
        try std.testing.expect(!said.ok and std.mem.indexOf(u8, said.text, "--connection work again") != null);
    }
}

const LogoutReceipt = struct {
    done: ?[]const u8,
    browser: ?[]const u8,
    device_code: ?[]const u8,

    fn failed(self: LogoutReceipt) bool {
        return self.browser != null or self.device_code != null;
    }
};

fn logoutReceipt(ended: chatgpt_plan_login.Logout) LogoutReceipt {
    const again = "inspect it, then run rui auth logout chatgpt again.\n";
    const removed_browser = ended.browser == .revoked or ended.browser == .unconfirmed;
    const removed_device = ended.device_code == .removed;
    const partial = ended.browser == .failed or ended.browser == .unlocated or ended.device_code == .failed or ended.device_code == .unlocated;
    const unconfirmed = ": Rui deleted its tokens, but ChatGPT did not confirm it ended the browser sign-in. To end it there too, disconnect Rui in ChatGPT's settings.\n";
    const confirmed = ended.browser != .unconfirmed;
    return .{
        .done = if (partial)
            if (removed_browser)
                if (confirmed) "Rui: Signed out of ChatGPT in the browser.\n" else "Rui: Signed out of ChatGPT in the browser" ++ unconfirmed
            else if (removed_device) "Rui: Signed out of ChatGPT with a device code.\n" else null
        else if (!confirmed) "Rui: Signed out of ChatGPT" ++ unconfirmed else if (removed_browser or removed_device) "Rui: Signed out of ChatGPT.\n" else "Rui: Not signed in to ChatGPT; nothing changed.\n",
        .browser = switch (ended.browser) {
            .absent, .revoked, .unconfirmed => null,
            .failed => "rui: still signed in to ChatGPT in the browser: Rui could not read or change its private credential; " ++ again,
            .unlocated => unlocated("browser", .chatgpt),
        },
        .device_code = switch (ended.device_code) {
            .absent, .removed => null,
            .failed => "rui: still signed in to ChatGPT with a device code: Rui could not read or change its private credential; " ++ again,
            .unlocated => unlocated("device-code", .codex),
        },
    };
}

fn unlocated(comptime way: []const u8, comptime provider: protocol.Provider) []const u8 {
    return "rui: could not end the ChatGPT " ++ way ++ " sign-in: Rui could not find its credential. Set " ++
        comptime credential_location.variable(provider) ++ " to an absolute path, or leave it unset with HOME absolute, then run rui auth logout chatgpt again.\n";
}

test "logout says how it left each ChatGPT login, and fails while either may remain" {
    const Readiness = provider_selection.Readiness;
    const out = "Rui: Signed out of ChatGPT.\n";
    const nothing = "Rui: Not signed in to ChatGPT; nothing changed.\n";
    const out_browser = "Rui: Signed out of ChatGPT in the browser.\n";
    const out_device = "Rui: Signed out of ChatGPT with a device code.\n";
    const unconfirmed = "Rui: Signed out of ChatGPT: Rui deleted its tokens, but ChatGPT did not confirm it ended the browser sign-in. To end it there too, disconnect Rui in ChatGPT's settings.\n";
    const unconfirmed_browser = "Rui: Signed out of ChatGPT in the browser: Rui deleted its tokens, but ChatGPT did not confirm it ended the browser sign-in. To end it there too, disconnect Rui in ChatGPT's settings.\n";
    const browser_stays = "rui: still signed in to ChatGPT in the browser: Rui could not read or change its private credential; inspect it, then run rui auth logout chatgpt again.\n";
    const device_stays = "rui: still signed in to ChatGPT with a device code: Rui could not read or change its private credential; inspect it, then run rui auth logout chatgpt again.\n";
    const browser_unfound = "rui: could not end the ChatGPT browser sign-in: Rui could not find its credential. Set " ++ comptime credential_location.variable(.chatgpt) ++ " to an absolute path, or leave it unset with HOME absolute, then run rui auth logout chatgpt again.\n";
    const device_unfound = "rui: could not end the ChatGPT device-code sign-in: Rui could not find its credential. Set " ++ comptime credential_location.variable(.codex) ++ " to an absolute path, or leave it unset with HOME absolute, then run rui auth logout chatgpt again.\n";
    const B = chatgpt_plan_login.Browser;
    const D = chatgpt_plan_login.DeviceCode;
    const Row = struct { Readiness, Readiness, B, D, ?[]const u8, ?[]const u8, ?[]const u8, u8 };
    const rows = [_]Row{
        .{ .missing, .missing, .absent, .absent, nothing, null, null, 0 },
        .{ .missing, .configured, .absent, .removed, out, null, null, 0 },
        .{ .missing, .renewal_due, .absent, .removed, out, null, null, 0 },
        .{ .missing, .refresh_required, .absent, .removed, out, null, null, 0 },
        .{ .missing, .credential_error, .absent, .failed, null, null, device_stays, 1 },
        .{ .configured, .missing, .revoked, .absent, out, null, null, 0 },
        .{ .configured, .configured, .revoked, .removed, out, null, null, 0 },
        .{ .configured, .renewal_due, .revoked, .removed, out, null, null, 0 },
        .{ .configured, .refresh_required, .revoked, .removed, out, null, null, 0 },
        .{ .configured, .credential_error, .revoked, .failed, out_browser, null, device_stays, 1 },
        .{ .renewal_due, .missing, .revoked, .absent, out, null, null, 0 },
        .{ .renewal_due, .configured, .revoked, .removed, out, null, null, 0 },
        .{ .renewal_due, .renewal_due, .revoked, .removed, out, null, null, 0 },
        .{ .renewal_due, .refresh_required, .revoked, .removed, out, null, null, 0 },
        .{ .renewal_due, .credential_error, .revoked, .failed, out_browser, null, device_stays, 1 },
        .{ .refresh_required, .missing, .revoked, .absent, out, null, null, 0 },
        .{ .refresh_required, .configured, .revoked, .removed, out, null, null, 0 },
        .{ .refresh_required, .renewal_due, .revoked, .removed, out, null, null, 0 },
        .{ .refresh_required, .refresh_required, .revoked, .removed, out, null, null, 0 },
        .{ .refresh_required, .credential_error, .revoked, .failed, out_browser, null, device_stays, 1 },
        .{ .credential_error, .missing, .failed, .absent, null, browser_stays, null, 1 },
        .{ .credential_error, .configured, .failed, .removed, out_device, browser_stays, null, 1 },
        .{ .credential_error, .renewal_due, .failed, .removed, out_device, browser_stays, null, 1 },
        .{ .credential_error, .refresh_required, .failed, .removed, out_device, browser_stays, null, 1 },
        .{ .credential_error, .credential_error, .failed, .failed, null, browser_stays, device_stays, 1 },
        .{ .configured, .missing, .unconfirmed, .absent, unconfirmed, null, null, 0 },
        .{ .configured, .configured, .unconfirmed, .removed, unconfirmed, null, null, 0 },
        .{ .configured, .renewal_due, .unconfirmed, .removed, unconfirmed, null, null, 0 },
        .{ .configured, .refresh_required, .unconfirmed, .removed, unconfirmed, null, null, 0 },
        .{ .configured, .credential_error, .unconfirmed, .failed, unconfirmed_browser, null, device_stays, 1 },
        .{ .missing, .missing, .unlocated, .absent, null, browser_unfound, null, 1 },
        .{ .missing, .configured, .unlocated, .removed, out_device, browser_unfound, null, 1 },
        .{ .missing, .credential_error, .unlocated, .failed, null, browser_unfound, device_stays, 1 },
        .{ .missing, .missing, .absent, .unlocated, null, null, device_unfound, 1 },
        .{ .configured, .missing, .revoked, .unlocated, out_browser, null, device_unfound, 1 },
        .{ .configured, .missing, .unconfirmed, .unlocated, unconfirmed_browser, null, device_unfound, 1 },
        .{ .credential_error, .missing, .failed, .unlocated, null, browser_stays, device_unfound, 1 },
        .{ .missing, .missing, .unlocated, .unlocated, null, browser_unfound, device_unfound, 1 },
    };
    var seen = std.EnumArray(Readiness, std.EnumSet(Readiness)).initFill(.empty);
    for (rows[0..25]) |row| {
        try std.testing.expect(!seen.get(row[0]).contains(row[1]));
        seen.getPtr(row[0]).insert(row[1]);
    }
    const signInState = struct {
        fn includes(state: Readiness) bool {
            return switch (state) {
                .configured, .renewal_due, .missing, .refresh_required, .credential_error => true,
                .deferred_command => false,
            };
        }
    }.includes;
    for (std.enums.values(Readiness)) |browser| for (std.enums.values(Readiness)) |device| {
        try std.testing.expectEqual(signInState(browser) and signInState(device), seen.get(browser).contains(device));
    };
    for (rows) |row| {
        const said = logoutReceipt(.{ .browser = row[2], .device_code = row[3] });
        const lines = [_]?[]const u8{ said.done, said.browser, said.device_code };
        for (lines, [_]?[]const u8{ row[4], row[5], row[6] }) |actual, expected| {
            if (expected) |line| try std.testing.expectEqualStrings(line, actual.?) else try std.testing.expectEqual(@as(?[]const u8, null), actual);
        }
        try std.testing.expectEqual(row[7], @as(u8, @intFromBool(said.failed())));
        for (lines) |text| if (text) |line| try std.testing.expect(std.mem.indexOf(u8, line, "Codex") == null);
    }
}

fn planIssuer(init: std.process.Init, record: credential_location.Record, fixture_endpoint: ?[]const u8) !chatgpt_plan_login.Issuer {
    const endpoint = fixture_endpoint orelse return .openai;
    if (!credential_location.recordFileNamed(init.environ_map, record)) return error.FixtureCredentialPathRequired;
    const base = providers.responsesBase(endpoint) orelse return error.InvalidArguments;
    if (!std.mem.startsWith(u8, base, "http://127.0.0.1:")) return error.InvalidArguments;
    return .{ .fixture = base };
}

fn writeDefaultsJson(io: std.Io, facts: *const defaults_report.Facts) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, .stdout);
    try defaults_report.writeJson(writer, facts);
    try output.finish();
}

const profile_usage =
    \\Usage: rui profile status | enable [--limit-mib N | --memory] | disable | read [--last N] | memory [--last N] | clear
    \\       rui profile record (local SDK timing stream on stdin)
    \\Add --memory to record terminal and available Host samples in a separate 1 MiB history.
    \\Record local client timings and available Host timings until disabled.
    \\Enable before starting Rui or use Settings > Profiling in an open client.
    \\The oldest records expire first. Limit: 1-4096 MiB (default 256).
    \\Read the last 1-100000 records (default 100). Clear deletes recording history.
    \\
;

noinline fn runProfile(init: std.process.Init, request: cli_invocation.Profile) !void {
    failure_held.resource = "profile";
    failure_held.operation = @tagName(request);
    switch (request) {
        .help => return std.Io.File.stdout().writeStreamingAll(init.io, profile_usage),
        .invalid => {
            stderr.diagnosticBytes(profile_usage);
            return error.InvalidInvocation;
        },
        else => {},
    }
    const home = init.environ_map.get("HOME") orelse return error.HomeUnavailable;
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const profile = @import("profile.zig");
    var changes: ?profile.Changes = null;
    profileCommand(init.io, home, init.arena.allocator(), request, &output.interface, &changes) catch |err| {
        if (err == error.InvalidInvocation or err == error.Reported) return err;
        stderr.diagnostic("rui: profile {s} failed.{s} {s}\n", .{ @tagName(request), profile.outcome(.cli, changes), profile.advice(err) });
        return error.Reported;
    };
}

fn profileCommand(io: std.Io, home: []const u8, allocator: std.mem.Allocator, request: cli_invocation.Profile, writer: *std.Io.Writer, changes: *?@import("profile.zig").Changes) !void {
    const profile = @import("profile.zig");
    const action: ?profile.Action = switch (request) {
        .help, .invalid => unreachable,
        .enable => |limit| .{ .enable = limit },
        .enable_memory => .memory,
        .disable => .disable,
        .clear => .clear,
        .status, .read, .memory, .record => null,
    };
    if (action) |update| {
        changes.* = .{};
        try profile.configure(io, home, update, &changes.*.?);
    }
    switch (request) {
        .read => |count| try profile.writeRecent(io, home, allocator, count, writer),
        .memory => |count| try profile.writeMemory(io, home, allocator, count, writer),
        .record => switch (try recordProfile(io, home, writer)) {
            .finished => {},
            .disabled => {
                stderr.diagnosticBytes("rui: run rui profile enable before connecting the SDK.\n");
                return error.InvalidInvocation;
            },
            .malformed => {
                stderr.diagnosticBytes("rui: invalid timing stream. Use the matching Rui SDK.\n");
                return error.InvalidInvocation;
            },
        },
        else => try profile.writeStatus(io, home, allocator, writer),
    }
    try writer.flush();
}

const RecordingResult = enum { finished, disabled, malformed };

fn recordProfile(io: std.Io, home: []const u8, writer: *std.Io.Writer) !RecordingResult {
    const profile = @import("profile.zig");
    try profile.startPinned(io, home);
    const result = readProfileStream(writer);
    if (!profile.stopChecked()) return error.Reported;
    return result;
}

fn readProfileStream(writer: *std.Io.Writer) !RecordingResult {
    const profile = @import("profile.zig");
    if (!profile.enabled()) return .disabled;
    try writer.writeAll("1\n");
    try writer.flush();
    var input = [_]std.posix.pollfd{.{ .fd = std.Io.File.stdin().handle, .events = std.posix.POLL.IN, .revents = 0 }};
    var buffer: [4096]u8 = undefined;
    var line: [7 * 20 + 6]u8 = undefined;
    var len: usize = 0;
    while (profile.enabled() and !profile.writerFailed()) {
        if (try std.posix.poll(&input, 1000) == 0) continue;
        const n = try std.posix.read(input[0].fd, &buffer);
        if (n == 0) return if (len == 0) .finished else .malformed;
        for (buffer[0..n]) |byte| {
            if (byte == '\n') {
                if (!profile.enabled()) return .finished;
                if (!ingestTiming(line[0..len])) return .malformed;
                len = 0;
            } else {
                if (len == line.len) return .malformed;
                line[len] = byte;
                len += 1;
            }
        }
    }
    return .finished;
}

fn ingestTiming(line: []const u8) bool {
    const profile = @import("profile.zig");
    var fields: [7]u64 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, line, ',');
    while (parts.next()) |part| {
        if (count == fields.len or part.len == 0 or part.len > 20) return false;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
        fields[count] = std.fmt.parseInt(u64, part, 10) catch return false;
        count += 1;
    }
    const attempt = fields[0];
    if (count == 2 and attempt == 0 and fields[1] != 0) {
        profile.drop(fields[1]);
        return true;
    }
    if (attempt == 0 or (count != 4 and count != 7)) return false;
    const started = fields[1];
    const duration = fields[2];
    const retry = fields[3];
    if (started == 0 or retry > started or duration > std.math.maxInt(u64) - started) return false;
    if (count == 7 and fields[6] > fields[5]) return false;
    if (retry != 0) profile.span(retry, .client_retry, attempt, started - retry);
    profile.recordAttempt(.{
        .start = started,
        .elapsed = duration,
        .id = attempt,
        .timing = if (count == 7) .{
            .queue_ns = fields[4],
            .handler_ns = fields[5],
            .store_ns = fields[6],
        } else null,
    });
    return true;
}

test "profile record validates the entire timing tuple before recording any phases" {
    const profile = @import("profile.zig");
    profile.testStart();
    defer profile.testStop();
    for ([_][]const u8{
        "",                "1",             "0,0",              "1,2",      "0,1,2,0",                    "1,0,1,0",                    "1,2,3", "1,1,2,3", "1,1,2,0,4", "1,1,2,0,4,5",
        "1,1,2,0,4,5,6,7", "1,1,2,0,4,5,6", "1,2,3,0,4,5,text", "1,2,+3,0", "1,2,18446744073709551616,0", "1,2,18446744073709551615,0",
    }) |line| try std.testing.expect(!ingestTiming(line));
    try std.testing.expect(ingestTiming("0,3"));
    const start = profile.begin();
    var example: [146]u8 = undefined;
    try std.testing.expect(ingestTiming(try std.fmt.bufPrint(&example, "18446744073709551615,{d},42,0", .{start})));
    try std.testing.expect(ingestTiming(try std.fmt.bufPrint(&example, "2,{d},43,{d},5,7,6", .{ start + 50, start })));
    try std.testing.expectEqual(2, profile.testCount(.client_attempt));
    inline for (.{ .client_retry, .host_unavailable, .host_queue, .host_handler, .host_store }) |phase|
        try std.testing.expectEqual(1, profile.testCount(phase));
}

test "rui profile output keeps both committed results when only the final flush fails" {
    const profile = @import("profile.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var changes: ?profile.Changes = null;
    var buffer: [4096]u8 = undefined;
    var output: std.Io.Writer = .{
        .buffer = &buffer,
        .vtable = &.{ .drain = std.Io.Writer.fixedDrain, .flush = struct {
            fn fail(_: *std.Io.Writer) std.Io.Writer.Error!void {
                return error.WriteFailed;
            }
        }.fail },
    };
    try std.testing.expectError(error.WriteFailed, profileCommand(std.testing.io, home, std.testing.allocator, .enable_memory, &output, &changes));
    try std.testing.expectEqual(profile.Changes{ .timings = .committed, .memory = .committed }, changes.?);
    const report = try std.json.parseFromSlice(profile.Status, std.testing.allocator, output.buffered(), .{});
    defer report.deinit();
    try std.testing.expectEqual(profile.Mode.timings_memory, report.value.mode());
}

test "rui profile commands report persisted state and location in a temporary home" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Case = struct { request: cli_invocation.Profile, enabled: bool };
    for ([_]Case{
        .{ .request = .status, .enabled = false },
        .{ .request = .{ .enable = 1048576 }, .enabled = true },
        .{ .request = .status, .enabled = true },
        .{ .request = .disable, .enabled = false },
        .{ .request = .clear, .enabled = false },
    }) |case| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        var changes: ?@import("profile.zig").Changes = null;
        try profileCommand(std.testing.io, home, allocator, case.request, &output.writer, &changes);
        try std.testing.expectEqual(case.request != .status, changes != null);
        const Report = struct { enabled: bool, path: []const u8, limit_bytes: u64 };
        const report = try std.json.parseFromSliceLeaky(Report, allocator, output.written(), .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(case.enabled, report.enabled);
        try std.testing.expect(std.mem.startsWith(u8, report.path, home));
        if (case.enabled) try std.testing.expectEqual(1048576, report.limit_bytes);
    }
}

const upgrade_usage = "Usage: rui upgrade [--check] [--store PATH]\nInstall the latest published stable release in the managed user installation.\nRestart every running same-user Host with a supported launch; affects ALL Sessions across their Stores.\n--store selects the client context, not the restart scope.\n--check only observes, without installation, Host startup, restart or Store migration.\n";

noinline fn runUpgrade(init: std.process.Init, request: cli_invocation.Upgrade) !void {
    failure_held.resource = "upgrade";
    failure_held.operation = "install";
    const asked = switch (request) {
        .help => return std.Io.File.stdout().writeStreamingAll(init.io, upgrade_usage),
        .invalid => {
            stderr.diagnostic("rui: invalid upgrade arguments. Nothing installed or sent. {s}", .{upgrade_usage});
            return error.InvalidInvocation;
        },
        .run => |run_request| run_request,
    };
    const checking = asked.checking;
    const home = init.environ_map.get("HOME") orelse return error.HomeUnavailable;
    var fallback: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var saved: ?store_target.SavedStore = null;
    const store = while (true) switch (store_target.chosen(asked.store, init.environ_map.get("RUI_STORE"), saved)) {
        .load_saved => saved = savedStore(home, &fallback),
        .selected => |selected| break switch (selected.path) {
            .given => |given| given,
            .home_default => try preferences.defaultStore(home, &fallback),
        },
        .refused => |refused| return storeRefusal(refused),
    };
    try validateStoreSpelling(store);
    holdStore(store);
    const upgrade = @import("upgrade.zig");
    const allocator = std.heap.c_allocator;
    var download: upgrade.Download = .{};
    defer download.deinit(allocator);
    var checked = upgrade.check(init, allocator, store, null, &download) catch |err| {
        stderr.diagnostic("rui: upgrade check failed; no installation or Host was changed ({s}).\n", .{@tagName(caller_error.of(@as(anyerror, err)))});
        upgradeDownload(err, &download);
        recordExit(.environment);
        return error.Reported;
    };
    defer checked.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try upgrade.writeCheck(&output.interface, &checked);
    try output.flush();
    const upgrade_run = @import("upgrade_run.zig");
    const resumed = checked.facts(if (checking) .check else .install, true);
    if (upgrade_run.next(resumed) == .end) switch (upgrade_run.exit(resumed)) {
        .done => return,
        .not_installable => {
            recordExit(.environment);
            return error.Reported;
        },
        .check_failed, .install_failed, .restart_failed => unreachable,
    };
    var cleanup: upgrade.CleanupReceipts = .{};
    defer {
        var cleanup_buffer: [512]u8 = undefined;
        var cleanup_output = std.Io.File.stdout().writerStreaming(init.io, &cleanup_buffer);
        const written: anyerror!void = emitted: {
            cleanup.write(&cleanup_output.interface) catch |err| break :emitted err;
            break :emitted cleanup_output.flush();
        };
        written catch |err| stderr.diagnostic("rui: could not write the retained installation cleanup receipt ({s}).\n", .{@tagName(caller_error.of(@as(anyerror, err)))});
    }
    try upgrade.writeInstalling(&output.interface, &checked);
    try output.flush();
    var result = upgrade.install(init, allocator, &checked, null, null, &cleanup, &download, null) catch |err| {
        stderr.diagnostic("rui: upgrade failed before publication; the selected build and Host were not changed ({s}).\n", .{@tagName(caller_error.of(@as(anyerror, err)))});
        upgradeDownload(err, &download);
        recordExit(.environment);
        return error.Reported;
    };
    defer result.deinit(allocator);
    try upgrade.writeResult(&output.interface, &result);
    try output.flush();
    switch (upgrade_run.exit(result.facts(&checked))) {
        .done => {},
        .restart_failed => return error.HostRestartFailed,
        .check_failed, .not_installable, .install_failed => unreachable,
    }
}

noinline fn upgradeDownload(err: anyerror, download: *const @import("upgrade.zig").Download) void {
    if (caller_error.of(err) != .upgrade_download_failed) return;
    const facts = caller_error.facts(.upgrade_download_failed);
    stderr.diagnostic("{s} {s}\n", .{ facts.says, facts.next });
    var buffer: [32768]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    download.write(&writer) catch return;
    stderr.diagnosticBytes(writer.buffered());
}

fn publishInstall(init: std.process.Init, args: []const []const u8) !void {
    if (args.len != 3) return error.InvalidInvocation;
    const Installation = @import("Installation.zig");
    const intent: Installation.Intent = if (std.mem.eql(u8, args[2], "intentional-source")) .intentional_source else if (std.mem.eql(u8, args[2], "released-install")) .released_install else if (std.mem.eql(u8, args[2], "released-upgrade")) .released_upgrade else return error.InvalidInvocation;
    var outcome = try Installation.publishExisting(std.heap.c_allocator, init.io, args[0], args[1], intent, null);
    defer outcome.deinit(std.heap.c_allocator);
    var output: JsonOutput = undefined;
    const writer = output.init(init.io, .stdout);
    try writer.writeAll("{\"outcome\":");
    try std.json.Stringify.value(@tagName(outcome), .{}, writer);
    try writer.writeAll(",\"operation_build\":");
    try std.json.Stringify.value(outcome.receipt().operation_build, .{}, writer);
    try writer.writeAll(",\"selected_after\":");
    try std.json.Stringify.value(outcome.receipt().selected_after, .{}, writer);
    try writer.writeAll("}\n");
    try output.finish();
}

fn homeRequired(comptime _: []const u8) error{HomeUnavailable} {
    return error.HomeUnavailable;
}

fn selectedStore(init: std.process.Init, explicit: ?[]const u8, buffer: []u8) ![]const u8 {
    return selectedStoreWithDefaults(init, explicit, buffer, null);
}

fn selectedStoreWithDefaults(init: std.process.Init, explicit: ?[]const u8, buffer: []u8, defaults: ?*const preferences.Values) ![]const u8 {
    const home = init.environ_map.get("HOME");
    var saved: ?store_target.SavedStore = null;
    while (true) switch (store_target.next(.{
        .explicit = explicit,
        .env_store = init.environ_map.get("RUI_STORE"),
        .env_address = init.environ_map.get("RUI_ADDRESS"),
        .env_handle = init.environ_map.get("RUI_SENDER_HANDLE"),
        .home = home,
        .saved = saved,
    })) {
        .load_saved => saved = if (defaults) |values| storeFromDefaults(values, buffer) else savedStore(home.?, buffer),
        .selected => |selected| {
            const path = switch (selected.path) {
                .given => |given| given,
                .home_default => try preferences.defaultStore(home.?, buffer),
            };
            return rememberStore(init, path, selected.must_exist);
        },
        .refused => |refused| return storeRefusal(refused),
    };
}

fn storeRefusal(refused: store_target.Refusal) anyerror {
    return switch (refused) {
        .invalid_address => error.InvalidRuiAddress,
        .home_required => homeRequired("without --store the Store comes from saved defaults or HOME/.local/share/rui/store"),
        .preferences => |err| preferenceFailure(err),
    };
}

fn savedStore(home: []const u8, buffer: []u8) store_target.SavedStore {
    const defaults = preferences.load(home) catch |err| return .{ .failed = err };
    return storeFromDefaults(&defaults, buffer);
}

fn storeFromDefaults(defaults: *const preferences.Values, buffer: []u8) store_target.SavedStore {
    if (defaults.store.len == 0) return .none;
    @memcpy(buffer[0..defaults.store.len], defaults.store.slice());
    return .{ .path = buffer[0..defaults.store.len] };
}

fn rememberStore(init: std.process.Init, path: []const u8, require_existing: bool) ![]const u8 {
    holdStore(path);
    const requirement: store_target.Requirement = .{ .must_exist = require_existing, .resource = failure_held.resource, .operation = failure_held.operation };
    if (!requirement.checksPath()) return path;
    try validateStoreSpelling(path);
    const selection = platform.resolveClientSelection(path);
    _ = (switch (selection) {
        .directory => platform.sqliteClientPaths(init.io, path),
        .mysql => selection.paths(init.io),
    }) catch |err| {
        if (requirement.refuses(err)) return storeFailure(err);
    };
    return path;
}

fn validateStoreSpelling(path: []const u8) error{InvalidStorePath}!void {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidStorePath;
    for (path) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidStorePath;
}

fn holdStore(path: []const u8) void {
    const length = @min(path.len, failure_store.len);
    std.mem.copyForwards(u8, failure_store[0..length], path[0..length]);
    failure_held.store = failure_store[0..length];
}

fn storeFailure(err: anyerror) anyerror {
    return switch (err) {
        error.InvalidStore, error.InvalidStorePath, error.StorePathTooLong, error.NameTooLong, error.BadPathName => error.InvalidStorePath,
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.InsecureDirectoryPermissions, error.SymLinkLoop => error.StoreUnavailable,
        else => err,
    };
}

fn readTransportFailure(io: std.Io, store: []const u8, err: anyerror) anyerror {
    holdStore(store);
    if (!client.hostUnreachable(err)) return err;
    const paths = platform.resolveClientPaths(io, store) catch |store_err| return storeFailure(store_err);
    return readTransportFailureAt(io, &paths, err);
}

fn readTransportFailureAt(io: std.Io, paths: *const platform.Paths, err: anyerror) anyerror {
    holdStore(paths.selector());
    if (!client.hostUnreachable(err)) return err;
    return classifyHostTransportFailure(err, client.hostLockState(io, .{ .bound = paths }));
}

fn hostTransportFailure(io: std.Io, store: []const u8, err: anyerror) anyerror {
    if (!client.hostUnreachable(err)) return err;
    return classifyHostTransportFailure(err, client.hostLockState(io, .{ .selected = store }));
}

fn classifyHostTransportFailure(err: anyerror, lock: client.HostLockState) anyerror {
    if (!client.hostUnreachable(err)) return err;
    return switch (lock) {
        .free => error.HostNotServing,
        .held => switch (err) {
            error.FileNotFound, error.ConnectionRefused => error.HostStopping,
            else => err,
        },
        .failure => err,
    };
}

fn preferenceFailure(err: anyerror) anyerror {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.NotDir, error.ReadOnlyFileSystem, error.SymLinkLoop => error.PreferencesUnavailable,
        else => err,
    };
}

fn hostSettings(init: std.process.Init, command: cli_args.Command, parsed: *const cli_args.Parsed) !void {
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var failure: start_report.Failure = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &.{});
    switch (@import("host_settings_command.zig").of(command, parsed)) {
        .refuse_private_protocol => |attempt| {
            failure = .init(.settings_invalid, "private launch protocol requires its matching check or start entry");
            return writeAttemptRefusal(init.io, attempt, &failure, .invalid);
        },
        .edit_document => return editSettings(init, selected, &output.interface),
        .list_paths => return host_start.listPaths(&output.interface),
        .check => |check| {
            const settings = try std.heap.c_allocator.create(host_settings.Settings);
            defer std.heap.c_allocator.destroy(settings);
            settings.* = .{};
            defer settings.deinit();
            switch (check) {
                .frozen => {
                    var frozen = host_start.freezeStart(init, .{ .dir = selected, .settings_file = parsed.get("settings"), .assignments = parsed.all("set") }, settings, &failure) catch |err| {
                        if (err == error.SettingsInvalid) return writeAttemptRefusal(init.io, .check, &failure, .invalid);
                        return err;
                    };
                    defer frozen.deinit(init.gpa);
                    settings.deinit();
                    _ = try admitHost(init, .{ .frozen = frozen.bytes }, selected, settings, &failure, .detached, .check);
                    try std.Io.File.stdout().writeStreamingAll(init.io, frozen.bytes);
                },
                .layered => _ = try admitHost(init, .{ .layered = parsed }, selected, settings, &failure, .detached, .check),
            }
        },
        .saved => |saved| {
            const result = if (saved.edit) |edit|
                host_start.savedEdit(init, selected, edit.path, edit.value, &failure)
            else
                host_start.showSaved(init, selected, &output.interface, &failure);
            result catch |err| {
                if (err == error.SettingsInvalid) return writeAttemptRefusal(init.io, saved.attempt, &failure, caller_exit.knownError(err));
                return err;
            };
            if (saved.edit != null) switch (client.hostStatus(init.io, .{ .selected = selected }, null)) {
                .ready => |ready| diagnoseRetainedHost(selected, savedRetention(ready.settings_digest != null)),
                else => {},
            };
        },
    }
}

fn runSettingsEditor(io: std.Io, command: []const u8, path: []const u8) bool {
    var child = std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", command, "rui", path } }) catch return false;
    defer child.kill(io);
    return (child.wait(io) catch return false).success();
}

fn editSettings(init: std.process.Init, selected: []const u8, output: *std.Io.Writer) !void {
    const command = @import("host_settings_command.zig");
    const io = init.io;
    var wiping: @import("secret_value.zig").WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const arena = memory.allocator();
    const editor = command.editor(init.environ_map.get("VISUAL"), init.environ_map.get("EDITOR"));
    const invocation = try std.fmt.allocPrint(arena, "{s} \"$1\"", .{editor});
    const buffer = try arena.alloc(u8, host_settings.max_document_bytes + 1);
    const draft = try host_start.SettingsDraft.open(init, arena, selected);
    var errors: std.Io.File.Writer = .init(.stderr(), io, &.{});
    const notice = &errors.interface;
    const outcome: SettingsEditOutcome = done: {
        errdefer reportEditPath(notice, "Edit file: ", draft.path);
        var failure: start_report.Failure = undefined;
        const stdin = std.Io.File.stdin();
        next: switch (@as(command.Document.Effect, .open)) {
            .open => continue :next draft.document.step(.{ .editor_succeeded = runSettingsEditor(io, invocation, draft.path) }),
            .editor_failed => {
                recordExit(.environment);
                try notice.writeAll("rui: The editor failed. Settings were not saved.\n");
                const bytes = try host_start.readPrivateDocument(io, draft.path, buffer, &failure);
                if (draft.document.step(.{ .draft = bytes }) == .unchanged) break :done .editor_failed;
                return error.Reported;
            },
            .read => {
                const bytes = host_start.readPrivateDocument(io, draft.path, buffer, &failure) catch
                    continue :next draft.document.step(.{ .invalid = try stdin.isTty(io) });
                continue :next draft.document.step(.{ .draft = bytes });
            },
            .unchanged => break :done .unchanged,
            .validate => |bytes| {
                const result = draft.save(init, arena, bytes, &failure) catch |err| switch (err) {
                    error.SettingsInvalid => continue :next draft.document.step(.{ .invalid = try stdin.isTty(io) }),
                    error.ContentChanged => {
                        recordExit(.refused);
                        try notice.writeAll("rui: host.json changed while editing. Settings were not saved.\n");
                        return error.Reported;
                    },
                    else => return err,
                };
                switch (result) {
                    .committed => break :done .committed,
                    .unconfirmed => |cause| {
                        recordExit(.unconfirmed);
                        try notice.print("rui: host.json was replaced but the save could not be confirmed ({s}).\n", .{@tagName(caller_error.of(cause))});
                        return error.Reported;
                    },
                }
            },
            .ask => {
                try @import("host_launch.zig").writeSentence(notice, .save, &failure);
                try notice.writeAll("Edit again? [Y/n] ");
                var line: [128]u8 = undefined;
                var input = stdin.readerStreaming(io, &line);
                continue :next draft.document.step(.{ .answer = try input.interface.takeDelimiter('\n') });
            },
            .refuse => |sentence_for| return writeAttemptRefusal(io, sentence_for, &failure, .invalid),
        }
    };
    try outcome.finish(io, draft.path, output, notice);
}

fn reportEditPath(notice: *std.Io.Writer, comptime prefix: []const u8, path: []const u8) void {
    notice.print(prefix ++ "{f}\n", .{std.zig.fmtString(path)}) catch |err| stderr.diagnostic("Could not report the edit file ({s}).\n", .{@tagName(caller_error.of(err))});
}

const SettingsEditOutcome = enum {
    committed,
    unchanged,
    editor_failed,

    fn finish(self: SettingsEditOutcome, io: std.Io, path: []const u8, output: *std.Io.Writer, notice: *std.Io.Writer) !void {
        defer std.Io.Dir.cwd().deleteFile(io, path) catch reportEditPath(notice, "rui: Could not remove the edit file ", path);
        try output.writeAll(switch (self) {
            .committed => "Settings saved. They take effect the next time the Host starts.\n",
            .unchanged => "Settings unchanged. Nothing saved.\n",
            .editor_failed => return error.Reported,
        });
    }
};

test "settings edit cleanup failure preserves the outcome and reports the draft path" {
    for ([_]SettingsEditOutcome{ .committed, .unchanged }, [_][]const u8{ "Settings saved.", "Settings unchanged." }) |result, prefix| {
        var out_buffer: [128]u8 = undefined;
        var error_buffer: [128]u8 = undefined;
        var output = std.Io.Writer.fixed(&out_buffer);
        var notice = std.Io.Writer.fixed(&error_buffer);
        const path = "/store/.edit-test-host.json";
        try result.finish(std.Io.failing, path, &output, &notice);
        try std.testing.expect(std.mem.startsWith(u8, output.buffered(), prefix));
        try std.testing.expectEqualStrings("rui: Could not remove the edit file " ++ path ++ "\n", notice.buffered());
    }
}

fn host(init: std.process.Init, command: cli_args.Command, parsed: *const cli_args.Parsed) !void {
    var fallback: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, parsed.get("store"), &fallback);
    if (command == .host_start) {
        if (parsed.get(settings_handoff.input_option)) |descriptor| {
            var failure: start_report.Failure = undefined;
            const fd = std.fmt.parseInt(c_int, descriptor, 10) catch unreachable;
            if (fd != 0) {
                failure = .init(.settings_invalid, "private starter input must be its anonymous stdin descriptor");
                return writeRefusal(init.io, &failure, .invalid);
            }
            var frozen = launch_transfer.readHandoff(init.gpa, init.io, fd) catch {
                failure = .init(.settings_invalid, "missing, malformed or unsupported private settings handoff");
                return writeRefusal(init.io, &failure, .invalid);
            };
            defer frozen.deinit(init.gpa);
            _ = try startHostRequest(init, .{ .dir = selected, .settings_file = parsed.get("settings"), .assignments = parsed.all("set"), .frozen = frozen.bytes }, false, .{});
            return;
        }
        _ = try startHostRequest(init, .{ .dir = selected, .settings_file = parsed.get("settings"), .assignments = parsed.all("set") }, false, .{});
        return;
    }
    if (command == .host_pause) {
        const drain = host_drain.asked(parsed.has("drain"), try parsed.number(u32, "drain-seconds"));
        return pauseHost(init.io, selected, if (parsed.get("instance")) |instance| try protocol.parseInstanceId(instance) else null, drain);
    }
    const paths: ?platform.Paths = platform.resolveClientPaths(init.io, selected) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            try writeHostStatus(init.io, .access_failure, null);
            try validateStoreSpelling(selected);
            return error.StoreAccessFailed;
        },
    };
    const status = if (paths) |*location| client.hostStatus(init.io, .{ .bound = location }, null) else .unavailable;
    try writeHostStatus(init.io, status, if (paths) |*location| location.diagnosticsDirectory() else null);
    try validateStoreSpelling(selected);
    switch (status) {
        .incompatible => return error.IncompatibleHost,
        .access_failure => return error.StoreAccessFailed,
        else => {},
    }
}

fn writeHostStatus(io: std.Io, status: protocol_reply.HostStatus, diagnostics_directory: ?[]const u8) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, .stdout);
    try writer.print("{{\"version\":\"{s}\",\"type\":\"host_status\",\"status\":\"{s}\"", .{ protocol.wire_version, @tagName(status) });
    switch (status) {
        .fenced => |fence| {
            try writer.writeAll(",\"store\":");
            try std.json.Stringify.value(fence.store.slice(), .{}, writer);
            try writer.print(",\"instance\":\"{s}\",\"phase\":", .{&std.fmt.bytesToHex(fence.instance, .lower)});
            try std.json.Stringify.value(fence.cause.phase.slice(), .{}, writer);
            try writer.writeAll(",\"detail\":");
            try std.json.Stringify.value(fence.cause.detail.slice(), .{}, writer);
            try writer.writeAll(",\"next\":");
            try std.json.Stringify.value(fence.cause.next(), .{}, writer);
        },
        .ready => |ready| {
            try writer.writeAll(",\"store\":");
            try std.json.Stringify.value(ready.store.slice(), .{}, writer);
            const instance = std.fmt.bytesToHex(ready.instance, .lower);
            try writer.print(",\"instance\":\"{s}\",\"active_capacity\":\"{d}\",\"intake_capacity\":\"{d}\",\"descriptor_limit\":", .{ &instance, ready.active_capacity, ready.intake_capacity });
            if (ready.descriptor_limit) |limit| try writer.print("\"{d}\"", .{limit}) else try writer.writeAll("null");
            try writer.print(",\"started_at\":\"{d}\",\"custody_occupied\":\"{d}\",\"paused\":{}", .{ ready.started_at, ready.custody_occupied, ready.paused });
            if (ready.innodb_doublewrite) |value| {
                try writer.writeAll(",\"innodb_doublewrite\":");
                try std.json.Stringify.value(value.slice(), .{}, writer);
            }
            if (ready.settings_digest) |value| try writer.print(",\"settings_digest\":\"{s}\"", .{&std.fmt.bytesToHex(value, .lower)});
            try writer.writeAll(",\"capabilities\":");
            try std.json.Stringify.value(ready.capabilities, .{}, writer);
            var location: [protocol.max_store_bytes + "/diagnostics".len]u8 = undefined;
            try writer.writeAll(",\"diagnostics\":");
            const directory = diagnostics_directory.?;
            try std.json.Stringify.value(try std.fmt.bufPrint(&location, "{s}/diagnostics", .{directory}), .{}, writer);
        },
        else => {},
    }
    try writer.writeAll("}\n");
    try output.finish();
}

fn mcpSignIns(init: std.process.Init, words: []const u8, buffer: []u8) error{Reported}![]const u8 {
    return credential_location.mcpDirectory(init.environ_map, buffer) catch |err| {
        if (err == error.HomeRequired)
            stderr.diagnostic("{s}: HOME is not set, and sign-ins are kept in HOME/.config/rui/mcp unless " ++ credential_location.mcp_variable ++ " names a directory. Nothing was changed.\n", .{words})
        else
            stderr.diagnostic("{s}: " ++ credential_location.mcp_variable ++ " must name an absolute directory. Nothing was changed.\n", .{words});
        return error.Reported;
    };
}

fn manageMcp(init: std.process.Init, command: mcp_commands.Command, parsed: *const cli_args.Parsed) !void {
    var fallback: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, parsed.get("store"), &fallback);
    var wiping: @import("secret_value.zig").WipingAllocator = .{ .backing = init.gpa };
    var arena = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena.deinit();
    const gpa = arena.allocator();
    const config = try mcp_commands.configuration(init.io, gpa, command, parsed.positional_tail, parsed.all("arg"), parsed.get("config-file"));
    var body: std.Io.Writer.Allocating = .init(gpa);
    try mcp_commands.writeCommand(&body.writer, command, parsed.positional, config, parsed.get("scope"));
    const reply = @import("mcp_client.zig").request(init.io, wiping.allocator(), selected, body.written()) catch |err| switch (err) {
        error.HostAbsent => return offlineMcp(init, selected, command, parsed.positional, config, parsed.get("scope")),
        else => return err,
    };
    defer wiping.allocator().free(reply);
    const result = try std.json.parseFromSliceLeaky(struct { @"error": ?[]const u8 = null }, gpa, reply, .{ .ignore_unknown_fields = true });
    var output: JsonOutput = undefined;
    const writer = output.init(init.io, .stdout);
    try writer.writeAll(std.mem.trimEnd(u8, reply, "\r\n"));
    try writer.writeAll("\n");
    try output.finish();
    if (result.@"error") |detail| {
        stderr.diagnostic("{s}: {s}\n", .{ command.words(), detail });
        return error.Reported;
    }
}

fn offlineMcp(init: std.process.Init, selected: []const u8, command: mcp_commands.Command, server: ?[]const u8, config: ?[]const u8, scope: ?[]const u8) !void {
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    switch (command) {
        .add, .update, .enable, .disable, .remove => {
            var failure: start_report.Failure = undefined;
            mcp_commands.edit(init, command, selected, server.?, config, &failure) catch |err| {
                if (err == error.SettingsInvalid) return writeAttemptRefusal(init.io, .save, &failure, caller_exit.knownError(err));
                return err;
            };
            return;
        },
        .list, .get => {
            const directory = try mcpSignIns(init, command.words(), &directory_buffer);
            var output: JsonOutput = undefined;
            try mcp_commands.list(init, selected, directory, server, output.init(init.io, .stdout));
            return output.finish();
        },
        .sign_in, .sign_out => {},
    }
    const name = server.?;
    const directory = try mcpSignIns(init, command.words(), &directory_buffer);
    if (command == .sign_out) return mcp_commands.signOut(init, selected, name, directory);
    var interrupt = LoginInterrupt.init();
    defer interrupt.deinit();
    mcp_commands.signIn(init, selected, name, scope, directory, .{ .fd = std.Io.File.stdin().handle, .read = readStdin }, loginInterrupted) catch |err| {
        if (err != error.LoginInterrupted) return err;
        stderr.diagnostic("\nrui mcp sign-in: Sign-in cancelled. Nothing was saved.\n", .{});
        recordExit(.unclassified);
        return error.Reported;
    };
}

fn reloadTools(io: std.Io, gpa: std.mem.Allocator, selected: []const u8, name: ?[]const u8) !void {
    const sender: client.Requests = .{ .io = io };
    var asked = try sender.reloadTools(gpa, selected, name);
    defer asked.deinit(gpa);
    const end = awaitToolLists(sender, gpa, selected, &asked);
    writeToolsJson(io, asked.items) catch |err| {
        if (end == .landed) return err;
        stderr.diagnostic("rui: could not write the MCP reload results [{s}]\n", .{@tagName(caller_error.of(@as(anyerror, err)))});
    };
    switch (end) {
        .landed => {},
        .failed => |err| return err,
        .timed_out => {
            for (asked.items) |*ask| {
                if (ask.listing == .pending) stderr.diagnostic("rui: MCP server {s} is still listing its tools after 60 seconds; its tools are not yet reloaded\n", .{ask.server.slice()});
            }
            reportCallerCode(.wait_timed_out);
            return error.CallerFailure;
        },
    }
}

fn writeToolsJson(io: std.Io, rows: []const client.ToolsAsked.Ask) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, .stdout);
    try writer.print("{{\"version\":\"{s}\",\"type\":\"mcp_reload\",\"servers\":[", .{protocol.wire_version});
    for (rows, 0..) |*ask, index| {
        if (index != 0) try writer.writeAll(",");
        const server = ask.server.slice();
        switch (ask.listing) {
            .pending => try std.json.Stringify.value(.{ .server = server, .outcome = "unresolved" }, .{}, writer),
            .landed => |row| try std.json.Stringify.value(.{ .server = server, .outcome = row.outcome, .tools = row.tools, .left_out = row.left_out }, .{}, writer),
        }
    }
    try writer.writeAll("]}\n");
    try output.finish();
}

const ToolListWait = union(enum) { landed, timed_out, failed: anyerror };

fn awaitToolLists(sender: client.Requests, gpa: std.mem.Allocator, selected: []const u8, asked: *client.ToolsAsked) ToolListWait {
    if (asked.items.len == 0) return .landed;
    const io = sender.io;
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(60), .clock = .awake });
    while (deadline.durationFromNow(io).raw.nanoseconds > 0) {
        if (sender.toolsStatus(gpa, selected, deadline.raw.nanoseconds)) |status| {
            defer status.deinit(gpa);
            if (deadline.durationFromNow(io).raw.nanoseconds <= 0) break;
            const progress = asked.observe(&status) catch |err| return .{ .failed = err };
            if (progress == .landed) return .landed;
        } else |err| switch (err) {
            error.HostBusy => {},
            error.TransferInactive, error.ResponseInactive => break,
            else => return .{ .failed = err },
        }
        const remaining = deadline.durationFromNow(io).raw.nanoseconds;
        if (remaining <= 0) break;
        io.sleep(.fromNanoseconds(@min(remaining, 250 * std.time.ns_per_ms)), deadline.clock) catch |err| return .{ .failed = err };
    }
    return .timed_out;
}

fn reloadToolsNotice(init: std.process.Init, sender: client.Requests, store: []const u8) !void {
    var asked = try sender.reloadTools(init.gpa, store, null);
    defer asked.deinit(init.gpa);
    const end = awaitToolLists(sender, init.gpa, store, &asked);
    if (end == .failed) switch (end.failed) {
        error.Cancelled, error.Canceled, error.CanonicalStoreFailure => |err| return err,
        else => {},
    };
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try writeToolsNotice(&output.interface, asked.items, end);
    try output.interface.flush();
}

fn writeToolsNotice(writer: *std.Io.Writer, rows: []const client.ToolsAsked.Ask, end: ToolListWait) !void {
    if (rows.len == 0) return writer.writeAll("No MCP servers to reload\n");
    switch (end) {
        .landed => try writer.writeAll("Tools reloaded: "),
        .timed_out => try writer.writeAll("MCP reload incomplete after 60 seconds [wait_timed_out].\n"),
        .failed => |err| try writer.print("MCP reload incomplete. Could not read server status [{s}].\n", .{@tagName(caller_error.of(err))}),
    }
    for (rows, 0..) |*ask, index| {
        if (index != 0) try writer.writeAll(if (end == .landed) ", " else "\n");
        try writeSafeTextTo(writer, ask.server.slice());
        switch (ask.listing) {
            .pending => try writer.writeAll(" unresolved"),
            .landed => |row| switch (row.outcome) {
                .listed => {
                    try writer.print(" {d}", .{row.tools});
                    if (row.left_out != 0) try writer.print(" ({d} left out)", .{row.left_out});
                },
                .failed => {
                    try writer.writeAll(" failed");
                    if (end != .landed) try writer.print(" ({d} retained, {d} left out)", .{ row.tools, row.left_out });
                },
            },
        }
    }
    try writer.writeAll("\n");
}

fn pauseHost(io: std.Io, selected: []const u8, explicit_instance: ?protocol.InstanceId, drain_seconds: ?u32) !void {
    const target = explicit_instance orelse switch (client.hostStatus(io, .{ .selected = selected }, null)) {
        .ready => |ready| ready.instance,
        .fenced => |fence| fence.instance,
        .unavailable, .owned_unavailable => {
            stderr.diagnostic("rui: no ready Host identity to pause. Ownership or completion is unconfirmed; inspect rui host status.\n", .{});
            return error.HostStopUnconfirmed;
        },
        .incompatible => return error.IncompatibleHost,
        .access_failure => return error.StoreAccessFailed,
    };
    const paths = try client.resolveClientPaths(io, selected);
    const hex = std.fmt.bytesToHex(target, .lower);
    var notice_bytes: [4 * protocol.max_store_bytes + 256]u8 = undefined;
    var notice = std.Io.Writer.fixed(&notice_bytes);
    if (drain_seconds) |seconds|
        try notice.print("rui: pause holds new turns, lets running work finish for up to {d} seconds, then stops all work in this Store until a Host starts again. Retry only this exact target: rui host pause --drain --drain-seconds {d} --store ", .{ seconds, seconds })
    else
        try notice.writeAll("rui: pause interrupts all work in this Store until a Host starts again. Retry only this exact target: rui host pause --store ");
    try TerminalText.writeShellWord(&notice, selected);
    try notice.print(" --instance {s}\n", .{&hex});
    try std.Io.File.stderr().writeStreamingAll(io, notice.buffered());
    var reply: client.ReplyBuffer = .{};
    const outcome = client.stopHost(io, .{ .store = selected, .instance = target, .drain_seconds = drain_seconds }, &reply) catch |err| {
        stderr.diagnostic("rui: pause reply unconfirmed ({s}); inspect this Store and retry only the same --instance target. Do not target a replacement implicitly.\n", .{@tagName(caller_error.of(@as(anyerror, err)))});
        return err;
    };
    const shutdown_ns = product_defaults.host_shutdown_seconds * std.time.ns_per_s;
    switch (outcome) {
        .acknowledged => try reportPause(io, selected, paths.store_identity.slice(), &hex, shutdown_ns, drain_seconds != null),
        .draining => |until_unix_ms| try reportPause(io, selected, paths.store_identity.slice(), &hex, drainingWithinNs(until_unix_ms, std.Io.Clock.real.now(io).toMilliseconds(), shutdown_ns), true),
        .instance_changed => {
            stderr.diagnostic("rui: Host instance changed; replacement was not paused. Inspect rui host status before any new intent.\n", .{});
            return error.HostInstanceChanged;
        },
        .unavailable => {
            stderr.diagnostic("rui: Host pause unavailable; shutdown/completion unconfirmed. Inspect rui host status; do not switch the retry target.\n", .{});
            return error.HostStopUnconfirmed;
        },
    }
}

fn drainingWithinNs(until_unix_ms: u64, now_unix_ms: i64, shutdown_ns: u64) u64 {
    const now: u64 = @intCast(@max(0, now_unix_ms));
    return ((until_unix_ms -| now) *| std.time.ns_per_ms) +| shutdown_ns;
}

test "a draining pause waits what is left of the drain plus the shutdown grace, saturating" {
    const max = std.math.maxInt(u64);
    const shutdown_ns: u64 = 10_000_000_000;
    const Row = struct { until: u64, at: i64, want: u64 };
    for ([_]Row{
        .{ .until = 5_000, .at = 1_000, .want = 4_000 * std.time.ns_per_ms + shutdown_ns },
        .{ .until = 1_000, .at = 1_000, .want = shutdown_ns },
        .{ .until = 1_000, .at = 9_000, .want = shutdown_ns },
        .{ .until = 5_000, .at = -7, .want = 5_000 * std.time.ns_per_ms + shutdown_ns },
        .{ .until = max, .at = 0, .want = max },
        .{ .until = max / std.time.ns_per_ms, .at = 0, .want = max },
    }) |row| try std.testing.expectEqual(row.want, drainingWithinNs(row.until, row.at, shutdown_ns));
}

fn reportPause(io: std.Io, selected: []const u8, store_identity: []const u8, hex: []const u8, within_ns: u64, drained: bool) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, .stdout);
    try writer.print("{{\"version\":\"{s}\",\"type\":\"host_pause\",\"status\":\"acknowledged\",\"store\":", .{protocol.wire_version});
    try std.json.Stringify.value(store_identity, .{}, writer);
    const retired = try @import("HostLifecycle.zig").awaitRetirementWithin(io, selected, within_ns);
    try writer.print(",\"instance\":\"{s}\",\"retirement\":\"{s}\"", .{ hex, if (retired) "confirmed" else "unconfirmed" });
    if (drained) try writer.print(",\"drain\":\"{s}\"", .{platform.StoreLease.stopRecord(io, selected).reported()});
    try writer.writeAll("}\n");
    try output.finish();
    if (!retired) stderr.diagnostic("rui: the Host acknowledged the pause but still holds this Store after {d} seconds, usually because work or cleanup is still running. A new Host can start once rui host status reports unavailable.\n", .{std.math.divCeil(u64, within_ns, std.time.ns_per_s) catch unreachable});
}

const host_launch = @import("host_launch.zig");
const HostLaunchResult = host_launch.Result;

const HostLaunchProgress = host_start.Progress;

const TerminalHostProgress = struct {
    shown: usize = 0,

    fn report(raw: *anyopaque, startup: []const u8) void {
        const self: *TerminalHostProgress = @ptrCast(@alignCast(raw));
        if (self.shown != 0) return;
        self.shown = HostStartupWait.shownWhileStarting(startup);
        if (self.shown != 0) _ = stderr.write(startup[0..self.shown]);
    }
};

fn startOverviewHost(init: std.process.Init, selected: []const u8) Overview.HostLaunch {
    return startOverviewHostUsing(init, selected, .{});
}

fn startOverviewHostUsing(init: std.process.Init, selected: []const u8, ops: host_start.Ops) Overview.HostLaunch {
    var result: HostLaunchResult = .failed(.setup, error.HostLaunchFailed);
    launchHost(init, .{ .dir = selected }, ops, null, &result);
    return result.summary();
}

fn startHostRequest(init: std.process.Init, request: host_start.Spawn, quiet: bool, ops: host_start.Ops) !protocol_reply.HostInfoFacts {
    var progress: TerminalHostProgress = .{};
    var result: HostLaunchResult = .failed(.setup, error.HostLaunchFailed);
    launchHost(init, request, ops, .{ .context = &progress, .report = TerminalHostProgress.report }, &result);
    try reportHostLaunch(init.io, &result, quiet, request.assignments.len != 0 or request.settings_file != null, progress.shown);
    return result.outcome.ready.facts;
}

const launchFailure = host_start.launchFailure;

fn launchHost(init: std.process.Init, request: host_start.Spawn, ops: host_start.Ops, progress: ?HostLaunchProgress, result: *HostLaunchResult) void {
    const activation = @import("host_activation.zig");
    host_start.spawn(init, request, ops, progress, result);
    const incompatible = result.outcome == .failed and result.outcome.failed.cause.kind == .incompatible;
    if (!activation.startHandoverWanted(incompatible, request.frozen != null)) return;
    const home = init.environ_map.get("HOME") orelse return;
    const own = handoverHost(init, home, request.dir, progress) catch |err| return host_start.launchFailure(result, .setup, err, null);
    switch (activation.startStep(own)) {
        .attach => host_start.spawn(init, request, ops, progress, result),
        .keep_incompatible => {},
        .report => host_start.handoverFailed(result, own),
    }
}

fn handoverHost(init: std.process.Init, home: []const u8, store: []const u8, progress: ?HostLaunchProgress) anyerror!@import("host_activation.zig").Selected {
    var batch = try @import("host_coordinator.zig").restart(init, init.gpa, .{
        .home = home,
        .scope = .{ .store = store },
    }, if (progress == null) .ignore else .inherit);
    defer batch.deinit(init.gpa);
    return batch.selected(store);
}

pub fn reportHostLaunch(io: std.Io, result: *const HostLaunchResult, quiet: bool, overrides: bool, shown: usize) !void {
    var bytes: [host_launch.max_report_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    if (result.outcome == .failed) {
        const failure = &result.outcome.failed;
        if (failure.refusalView()) |refusal| return writeAttemptRefusal(io, refusal.attempt, refusal.failure, if (refusal.attempt == .check or (result.wait == null and failure.detail != .handover)) .invalid else caller_exit.knownError(failure.cause.err));
    }
    try host_launch.writeDiagnostics(result, &writer, shown);
    if (writer.buffered().len != 0) _ = stderr.write(writer.buffered());
    switch (result.outcome) {
        .ready => |*ready| try reportStartedHost(io, ready, quiet, overrides and ready.adopted),
        .failed => |*failure| {
            if (failure.detail == .handover) if (caller_exit.selectedHandover(failure.detail.handover)) |status| {
                recordExit(status);
                return error.Reported;
            };
            return failure.cause.err;
        },
    }
}

fn reportStartedHost(io: std.Io, ready: *const HostLaunchResult.Ready, quiet: bool, retained: bool) !void {
    if (retained) diagnoseRetainedHost(ready.selector.slice(), .assignments);
    if (!quiet) try writeHostStatus(io, .{ .ready = ready.facts }, ready.diagnostics_directory.slice());
}

const Retained = enum { assignments, saved, saved_kept };

fn savedRetention(restartable: bool) Retained {
    return if (!restartable) .saved_kept else .saved;
}

test "a saved edit restart would not apply gets the pause-then-start notice" {
    try std.testing.expectEqual(.saved_kept, savedRetention(false));
    try std.testing.expectEqual(.saved, savedRetention(true));
    var notice: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer notice.deinit();
    try writeRetainedHostNotice(&notice.writer, "/s", .saved_kept);
    var word: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer word.deinit();
    try TerminalText.writeShellWord(&word.writer, "/s");
    const expected = try std.fmt.allocPrint(std.testing.allocator, "rui: saved; the running Host keeps its old settings until a new Host starts, and rui host restart keeps them too. Applying settings means pausing this Host and all its work: rui host pause --store {0s}, then rui host start --store {0s}\n", .{word.written()});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, notice.written());
    notice.clearRetainingCapacity();
    try writeRetainedHostNotice(&notice.writer, "/s", .saved);
    try std.testing.expectEqualStrings("rui: saved; the running Host keeps its old settings until it restarts. Apply them with rui host restart --all (saved work resumes); a setting the Host was started with through --set or --settings stays as given.\n", notice.written());
}

fn diagnoseRetainedHost(selector: []const u8, retained: Retained) void {
    var bytes: [8 * protocol.max_store_bytes + 512]u8 = undefined;
    var notice = std.Io.Writer.fixed(&bytes);
    notice.writeByte('\n') catch return;
    writeRetainedHostNotice(&notice, selector, retained) catch return;
    stderr.diagnosticBytes(notice.buffered());
}

fn writeRetainedHostNotice(writer: *std.Io.Writer, selector: []const u8, retained: Retained) !void {
    try writer.writeAll(switch (retained) {
        .saved => return writer.writeAll("rui: saved; the running Host keeps its old settings until it restarts. Apply them with rui host restart --all (saved work resumes); a setting the Host was started with through --set or --settings stays as given.\n"),
        .saved_kept => "rui: saved; the running Host keeps its old settings until a new Host starts, and rui host restart keeps them too. ",
        .assignments => "rui: the running Host keeps its settings; --set assignments apply only to a new Host. ",
    });
    try writer.writeAll("Applying settings means pausing this Host and all its work: rui host pause --store ");
    try TerminalText.writeShellWord(writer, selector);
    try writer.writeAll(", then rui host start --store ");
    try TerminalText.writeShellWord(writer, selector);
    try writer.writeByte('\n');
}

const LoginRefusal = union(enum) {
    unknown,
    key_has_no_name,
    invalid_name,
    fixture_needs_browser,
};

const LoginRoute = union(enum) {
    refused: LoginRefusal,
    api_key,
    browser: struct { record: credential_location.Record, fixture: ?[]const u8 },
    device: credential_location.Record,

    fn provider(name: []const u8, device_code: bool) ?protocol.Provider {
        const named = std.meta.stringToEnum(protocol.Provider, name) orelse return null;
        return switch (named) {
            .chatgpt => if (device_code) .codex else .chatgpt,
            .codex => .codex,
            .openai => if (device_code) null else .openai,
        };
    }

    fn of(name: []const u8, device_code: bool, connection_name: ?[]const u8, fixture: ?[]const u8) LoginRoute {
        const chosen = provider(name, device_code) orelse return .{ .refused = .unknown };
        const credential = chosen.facts().credential;
        const record: credential_location.Record = if (connection_name) |given| named: {
            if (credential == .api_key) return .{ .refused = .key_has_no_name };
            if (!@import("connection.zig").signInName(given)) return .{ .refused = .invalid_name };
            break :named .{ .connection = given };
        } else .{ .provider = chosen };
        if (fixture) |endpoint| return if (chosen == .chatgpt) .{ .browser = .{ .record = record, .fixture = endpoint } } else .{ .refused = .fixture_needs_browser };
        return switch (credential) {
            .api_key => .api_key,
            .sign_in => if (chosen == .chatgpt) .{ .browser = .{ .record = record, .fixture = null } } else .{ .device = record },
        };
    }
};

test "auth login reads its provider and --device-code as one of the two ways into ChatGPT, or a key" {
    for ([_]struct { []const u8, bool, ?protocol.Provider }{
        .{ "chatgpt", false, .chatgpt },
        .{ "chatgpt", true, .codex },
        .{ "codex", false, .codex },
        .{ "codex", true, .codex },
        .{ "openai", false, .openai },
        .{ "openai", true, null },
        .{ "ChatGPT", false, null },
        .{ "claude", true, null },
    }) |case| try std.testing.expectEqual(case[2], LoginRoute.provider(case[0], case[1]));
}

test "auth login routes a key to its own save, a sign-in to the browser or a device code under its provider or a valid connection name, and a fixture only to the browser" {
    const Row = struct { name: []const u8, device_code: bool = false, connection: ?[]const u8 = null, fixture: ?[]const u8 = null, want: LoginRoute };
    const rows = [_]Row{
        .{ .name = "claude", .want = .{ .refused = .unknown } },
        .{ .name = "openai", .device_code = true, .want = .{ .refused = .unknown } },
        .{ .name = "openai", .want = .api_key },
        .{ .name = "openai", .connection = "work", .want = .{ .refused = .key_has_no_name } },
        .{ .name = "openai", .connection = "Bad Name", .want = .{ .refused = .key_has_no_name } },
        .{ .name = "openai", .fixture = "http://127.0.0.1:1", .want = .{ .refused = .fixture_needs_browser } },
        .{ .name = "chatgpt", .want = .{ .browser = .{ .record = .{ .provider = .chatgpt }, .fixture = null } } },
        .{ .name = "chatgpt", .connection = "work", .want = .{ .browser = .{ .record = .{ .connection = "work" }, .fixture = null } } },
        .{ .name = "chatgpt", .fixture = "http://127.0.0.1:1", .want = .{ .browser = .{ .record = .{ .provider = .chatgpt }, .fixture = "http://127.0.0.1:1" } } },
        .{ .name = "chatgpt", .connection = "work", .fixture = "http://127.0.0.1:1", .want = .{ .browser = .{ .record = .{ .connection = "work" }, .fixture = "http://127.0.0.1:1" } } },
        .{ .name = "chatgpt", .connection = "Work", .want = .{ .refused = .invalid_name } },
        .{ .name = "chatgpt", .connection = "", .want = .{ .refused = .invalid_name } },
        .{ .name = "chatgpt", .connection = "chatgpt", .want = .{ .refused = .invalid_name } },
        .{ .name = "chatgpt", .connection = "codex", .fixture = "http://127.0.0.1:1", .want = .{ .refused = .invalid_name } },
        .{ .name = "chatgpt", .device_code = true, .want = .{ .device = .{ .provider = .codex } } },
        .{ .name = "codex", .want = .{ .device = .{ .provider = .codex } } },
        .{ .name = "codex", .connection = "work", .want = .{ .device = .{ .connection = "work" } } },
        .{ .name = "codex", .fixture = "http://127.0.0.1:1", .want = .{ .refused = .fixture_needs_browser } },
        .{ .name = "chatgpt", .device_code = true, .connection = "work", .fixture = "http://127.0.0.1:1", .want = .{ .refused = .fixture_needs_browser } },
    };
    for (&rows) |*row| {
        const got = LoginRoute.of(row.name, row.device_code, row.connection, row.fixture);
        try std.testing.expectEqual(std.meta.activeTag(row.want), std.meta.activeTag(got));
        switch (row.want) {
            .refused => |refusal| try std.testing.expectEqual(refusal, got.refused),
            .api_key => {},
            .browser => |browser| {
                try expectLoginRecord(browser.record, got.browser.record);
                if (browser.fixture) |want| try std.testing.expectEqualStrings(want, got.browser.fixture.?) else try std.testing.expectEqual(null, got.browser.fixture);
            },
            .device => |record| try expectLoginRecord(record, got.device),
        }
    }
}

fn expectLoginRecord(want: credential_location.Record, got: credential_location.Record) !void {
    try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    switch (want) {
        .provider => |named| try std.testing.expectEqual(named, got.provider),
        .connection => |name| try std.testing.expectEqualStrings(name, got.connection),
    }
}

fn login(init: std.process.Init, name: []const u8, device_code: bool, connection_name: ?[]const u8, fixture_endpoint: ?[]const u8, comptime exchange: anytype) !void {
    const record = switch (LoginRoute.of(name, device_code, connection_name, fixture_endpoint)) {
        .refused => |refusal| {
            switch (refusal) {
                .unknown, .fixture_needs_browser => {},
                .key_has_no_name => stderr.diagnostic("rui auth login: --connection keeps a ChatGPT sign-in under its own name; an API key has none. Nothing was changed.\n", .{}),
                .invalid_name => stderr.diagnostic("rui auth login: --connection names an account: a lowercase letter then lowercase letters, digits and '-', at most {d} bytes, and not codex or chatgpt. Nothing was changed.\n", .{@import("connection.zig").max_name_bytes}),
            }
            return usage();
        },
        .api_key => return saveApiKey(init),
        .browser => |browser| return planLogin(init, browser.record, browser.fixture),
        .device => |record| record,
    };
    var interrupt = LoginInterrupt.init();
    defer interrupt.deinit();
    provider_login.codex(init, record, exchange, struct {
        fn display(code: []const u8) !void {
            std.debug.print("Open https://auth.openai.com/codex/device and enter code: {s}\n" ++ device_login_guidance ++ "Waiting for you to approve in the browser...\n", .{code});
        }
    }.display, loginInterrupted, struct {
        fn publish() bool {
            return login_state.cmpxchgStrong(.cancellable, .publishing, .acq_rel, .acquire) == null;
        }
    }.publish) catch |err| return switch (err) {
        error.SignInKindMismatch => crossKind(record),
        else => err,
    };
    if (record == .connection) return namedLoginReceipt(init, record.connection, .device);
    const outcome = try finishLogin(init, .codex, "Rui: Signed in to ChatGPT with a device code.\n") orelse return;
    try std.Io.File.stdout().writeStreamingAll(init.io, conversationStart(.codex, outcome));
}

const NamedSignIn = enum { browser, device };

fn namedLoginReceipt(init: std.process.Init, name: []const u8, way: NamedSignIn) !void {
    var buffer: [512]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try namedLoginText(&buffer, name, way));
}

fn namedLoginText(buffer: []u8, name: []const u8, way: NamedSignIn) ![]const u8 {
    const how, const kind = switch (way) {
        .browser => .{ "in the browser", "oauth" },
        .device => .{ "with a device code", "openai-device" },
    };
    return std.fmt.bufPrint(buffer, "Rui: Signed in to ChatGPT {s} as {s}. Its sign-in has its own file; the default sign-ins and the default for new Sessions are unchanged.\nServe it by adding a connection named {s} with a {s} credential to the Host settings (docs/host.md, Connections).\n", .{ how, name, name, kind });
}

test "a named login's receipt names the connection and the credential kind to serve it with, and a built-in name is not a connection name" {
    var buffer: [512]u8 = undefined;
    const browser = try namedLoginText(&buffer, "work", .browser);
    try std.testing.expect(std.mem.indexOf(u8, browser, "as work") != null and std.mem.indexOf(u8, browser, "oauth credential") != null);
    const device = try namedLoginText(&buffer, "work", .device);
    try std.testing.expect(std.mem.indexOf(u8, device, "with a device code") != null and std.mem.indexOf(u8, device, "openai-device credential") != null);
    for ([_]struct { []const u8, bool }{ .{ "work", true }, .{ "my-2", true }, .{ "codex", false }, .{ "chatgpt", false }, .{ "openai", true }, .{ "2fa", false }, .{ "Work", false }, .{ "", false }, .{ "abcdefghijklmnopq", false } }) |case|
        try std.testing.expectEqual(case[1], @import("connection.zig").signInName(case[0]));
}

fn finishLogin(init: std.process.Init, provider: protocol.Provider, receipt: []const u8) !?preferences.LoginDefault {
    const default_outcome = preferences.fillProviderAfterLogin(init.environ_map.get("HOME") orelse "", provider);
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(init.io, receipt);
    const settled = default_outcome catch |err| {
        var buffer: [256]u8 = undefined;
        try stdout.writeStreamingAll(init.io, try std.fmt.bufPrint(&buffer, "Rui: {s} may not be saved as the default for new Sessions ({s}). Check with: rui defaults inspect\n", .{ provider.facts().shown, preferences.loginDefaultFailureReason(err) }));
        return null;
    };
    var buffer: [256]u8 = undefined;
    try stdout.writeStreamingAll(init.io, try loginDefaultReceipt(&buffer, provider, settled));
    return settled;
}

fn loginDefaultReceipt(buffer: []u8, provider: protocol.Provider, outcome: preferences.LoginDefault) ![]const u8 {
    return switch (outcome) {
        .filled => "Rui: New Sessions will use this sign-in.\n",
        .replaced => "Rui: New Sessions will use this sign-in; Sessions already open keep theirs.\n",
        .already => "Rui: Your default provider for new Sessions is unchanged.\n",
        .kept => try std.fmt.bufPrint(buffer, "Rui: Your default provider for new Sessions is unchanged. To use {s} instead: rui defaults configure --connection {s}\n", .{ provider.facts().shown, @tagName(provider) }),
    };
}

fn conversationStart(comptime provider: protocol.Provider, outcome: preferences.LoginDefault) []const u8 {
    return switch (outcome) {
        .filled, .replaced, .already => "Start a conversation with: rui\n",
        .kept => "Start a conversation with: rui --connection " ++ @tagName(provider) ++ "\n",
    };
}

test "a login's default receipt says what changed and, when nothing did, how to change it" {
    var buffer: [256]u8 = undefined;
    for (std.enums.values(protocol.Provider)) |provider| {
        try std.testing.expectEqualStrings("Rui: New Sessions will use this sign-in.\n", try loginDefaultReceipt(&buffer, provider, .filled));
        try std.testing.expectEqualStrings("Rui: New Sessions will use this sign-in; Sessions already open keep theirs.\n", try loginDefaultReceipt(&buffer, provider, .replaced));
        try std.testing.expectEqualStrings("Rui: Your default provider for new Sessions is unchanged.\n", try loginDefaultReceipt(&buffer, provider, .already));
    }
    try std.testing.expectEqualStrings("Rui: Your default provider for new Sessions is unchanged. To use ChatGPT instead: rui defaults configure --connection chatgpt\n", try loginDefaultReceipt(&buffer, .chatgpt, .kept));
    try std.testing.expectEqualStrings("Rui: Your default provider for new Sessions is unchanged. To use ChatGPT (device code) instead: rui defaults configure --connection codex\n", try loginDefaultReceipt(&buffer, .codex, .kept));
    try std.testing.expectEqualStrings("Rui: Your default provider for new Sessions is unchanged. To use OpenAI instead: rui defaults configure --connection openai\n", try loginDefaultReceipt(&buffer, .openai, .kept));
    for (std.enums.values(preferences.LoginDefault)) |outcome| {
        const expected = if (outcome == .kept) "Start a conversation with: rui --connection chatgpt\n" else "Start a conversation with: rui\n";
        try std.testing.expectEqualStrings(expected, conversationStart(.chatgpt, outcome));
        try std.testing.expectEqualStrings(if (outcome == .kept) "Start a conversation with: rui --connection codex\n" else "Start a conversation with: rui\n", conversationStart(.codex, outcome));
    }
}

const device_login_guidance =
    \\The code signs Rui in to your ChatGPT account. Never share it.
    \\If the page says device code login is off, press ctrl+c here. Turn on device
    \\code authorization for Codex in your ChatGPT security settings, or ask your
    \\workspace admin to allow it. Then run
    \\
++ protocol.Provider.codex.facts().login ++ " again.\n";

const LoginState = enum(u8) { cancellable, cancelled, publishing };
var login_state = std.atomic.Value(LoginState).init(.cancellable);

const LoginInterrupt = struct {
    previous: std.posix.Sigaction,

    fn init() LoginInterrupt {
        var blocked = std.posix.sigemptyset();
        std.posix.sigaddset(&blocked, .INT);
        var previous_mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, &previous_mask);
        defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);
        login_state.store(.cancellable, .release);
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = onLoginInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var scope: LoginInterrupt = undefined;
        std.posix.sigaction(.INT, &action, &scope.previous);
        return scope;
    }

    fn deinit(scope: *LoginInterrupt) void {
        std.posix.sigaction(.INT, &scope.previous, null);
    }
};

fn onLoginInterrupt(_: std.posix.SIG) callconv(.c) void {
    _ = login_state.cmpxchgStrong(.cancellable, .cancelled, .acq_rel, .acquire);
}

fn openAiKeyPath(init: std.process.Init, buffer: []u8) ![]const u8 {
    return credential_location.default(init.environ_map, .openai, buffer) catch |err| {
        if (err == error.HomeRequired) return homeRequired("the OpenAI key is HOME/.config/rui/openai.key unless " ++ credential_location.variable(.openai) ++ " names it");
        return err;
    };
}

fn saveApiKey(init: std.process.Init) !void {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try openAiKeyPath(init, &path_buffer);
    const stdin = std.Io.File.stdin();
    var buffer: [api_key.max_key_bytes + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const line: []const u8 = if (stdin.isTty(init.io) catch false) blk: {
        const entered = TerminalEditor.readSecretLine(init.io, &buffer, "Paste your OpenAI API key, then press enter (it is not shown): ") catch |err| {
            if (err == error.SecretEntryInterrupted) return error.LoginInterrupted;
            try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
            if (err == error.StreamTooLong) break :blk &buffer;
            return err;
        };
        try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
        break :blk entered orelse "";
    } else blk: {
        var length: usize = 0;
        while (length < buffer.len) {
            const count = stdin.readStreaming(init.io, &.{buffer[length..]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            length += count;
            if (std.mem.indexOfScalar(u8, buffer[0..length], '\n') != null) break;
        }
        const line_end = if (std.mem.indexOfScalar(u8, buffer[0..length], '\n')) |at| at + 1 else length;
        break :blk api_key.trimNewline(buffer[0..line_end]);
    };
    provider_login.key(init, line) catch |err| {
        if (err == error.InvalidApiKey) stderr.diagnostic("rui: that is not an API key: expected one line of visible characters, at most {d} bytes. Nothing was saved.\n", .{api_key.max_key_bytes});
        return err;
    };
    _ = try finishLogin(init, .openai, "Rui: OpenAI API key saved. A Host started from now on serves openai; stop and restart a running Host to add it.\n");
}

fn loginCancelled() error{Reported} {
    stderr.diagnostic("\nrui auth login: Sign-in cancelled. Nothing was saved.\n", .{});
    recordExit(.unclassified);
    return error.Reported;
}

fn loginInterrupted() bool {
    return login_state.load(.acquire) == .cancelled;
}

test "login owner preserves interruption, publication and independent defaults" {
    const Case = enum { before_fresh, before_existing, after_fresh, after_existing, preference_failure, credential_failure, missing_home, receipt_failure };
    const Fixture = struct {
        var before: bool = false;
        var lock_path: []const u8 = undefined;
        var signal_thread: ?std.Thread = null;
        var signal_failure: ?anyerror = null;

        const Custodian = struct {
            done: std.atomic.Value(bool) = .init(false),
            completed_while_held: bool = false,

            fn hold(self: *@This(), held: std.Io.File) void {
                const io = std.Io.Threaded.global_single_threaded.io();
                defer held.close(io);
                test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), &self.done, test_poll.isSet) catch return;
                self.completed_while_held = true;
            }
        };

        fn exchange(io: std.Io, display: anytype, cancelled: *const fn () bool, tokens: *codex_auth.Tokens) !void {
            _ = display;
            tokens.* = .{};
            errdefer std.crypto.secureZero(u8, std.mem.asBytes(tokens));
            try tokens.id_token.set(codex_auth.fixture_id_token);
            try tokens.access_token.set(codex_auth.fixture_access_token);
            try tokens.refresh_token.set("new-synthetic-refresh");
            if (before) {
                try std.posix.raise(.INT);
                try std.testing.expect(cancelled());
                return;
            }
            const held = try std.Io.Dir.cwd().openFile(io, lock_path, .{ .mode = .read_write, .lock = .exclusive });
            errdefer held.close(io);
            signal_thread = try std.Thread.spawn(.{}, struct {
                fn send(lock: std.Io.File) void {
                    const clock = std.Io.Threaded.global_single_threaded.io();
                    defer lock.close(clock);
                    test_poll.waitUntil(clock, test_poll.after(clock, .fromSeconds(2)), {}, publishing) catch {
                        signal_failure = error.PublicationNotReached;
                        return;
                    };
                    std.posix.raise(.INT) catch |err| {
                        signal_failure = err;
                    };
                }

                fn publishing(_: void) bool {
                    return login_state.load(.acquire) == .publishing;
                }
            }.send, .{held});
        }
    };
    const io = std.Io.Threaded.global_single_threaded.io();
    const ignored: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &ignored, &previous);
    defer std.posix.sigaction(.INT, &previous, null);
    var signal_set = std.posix.sigemptyset();
    std.posix.sigaddset(&signal_set, .INT);
    var previous_mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &signal_set, &previous_mask);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);
    defer login_state.store(.cancellable, .release);

    for (std.meta.tags(Case)) |case| {
        const before = case == .before_fresh or case == .before_existing;
        const existing = case == .before_existing or case == .after_existing;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
        var directory = try tmp.dir.createDirPathOpen(io, ".config/rui", .{ .permissions = .fromMode(0o700) });
        defer directory.close(io);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/.config/rui/codex.json", .{home});
        var lock_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        Fixture.lock_path = try std.fmt.bufPrint(&lock_buffer, "{s}/.config/rui/.codex.json.lock", .{home});
        Fixture.before = before;
        Fixture.signal_thread = null;
        Fixture.signal_failure = null;
        login_state.store(.cancelled, .release);
        const lock = try directory.createFile(io, ".codex.json.lock", .{ .read = true, .permissions = .fromMode(0o600) });
        lock.close(io);
        const prior_defaults = "version=1\nstore=\nprovider=legacy\nmodel=legacy-model\n";
        var prior_bytes: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &prior_bytes);
        var prior_auth: []const u8 = &.{};
        if (existing) {
            var record: codex_credentials.Record = .{ .generation = 0, .account_id = .{}, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 0, .refreshed_at = 100 };
            defer std.crypto.secureZero(u8, std.mem.asBytes(&record));
            try record.account_id.set("prior-account");
            try record.id_token.set("prior-id");
            try record.access_token.set("prior-access");
            try record.refresh_token.set("prior-refresh");
            var scratch: codex_credentials.Scratch = undefined;
            try codex_credentials.install(path, &record, null, &scratch);
            prior_auth = try directory.readFile(io, "codex.json", &prior_bytes);
            const file = try directory.createFile(io, "preferences", .{ .permissions = .fromMode(0o600) });
            defer file.close(io);
            try file.writeStreamingAll(io, prior_defaults);
        }
        if (case == .preference_failure) {
            const file = try directory.createFile(io, "preferences", .{ .permissions = .fromMode(0o600) });
            defer file.close(io);
            try file.writeStreamingAll(io, "version=9\n");
        }
        if (case == .credential_failure) try directory.createDir(io, ".codex.json.tmp", .fromMode(0o700));
        var custodian: Fixture.Custodian = .{};
        var custodian_thread: ?std.Thread = null;
        if (case == .before_existing) {
            const held = try directory.openFile(io, ".codex.json.lock", .{ .mode = .read_write, .lock = .exclusive });
            custodian_thread = std.Thread.spawn(.{}, Fixture.Custodian.hold, .{ &custodian, held }) catch |err| {
                held.close(io);
                return err;
            };
        }
        defer if (custodian_thread) |thread| {
            custodian.done.store(true, .release);
            thread.join();
        };
        var environment = std.process.Environ.Map.init(std.testing.allocator);
        defer environment.deinit();
        if (case != .missing_home) try environment.put("HOME", home);
        try environment.put("RUI_CODEX_CREDENTIAL_FILE", path);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const argv = [_][*:0]const u8{ "rui", "login", "codex" };
        const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
        var outcome: anyerror!void = undefined;
        {
            const saved_stdout = std.c.dup(1);
            if (saved_stdout < 0) return error.TestDupFailed;
            defer _ = std.c.close(saved_stdout);
            const receipt = try directory.createFile(io, "receipt", .{});
            defer receipt.close(io);
            if (std.c.dup2(receipt.handle, 1) < 0) return error.TestRedirectFailed;
            defer std.debug.assert(std.c.dup2(saved_stdout, 1) == 1);
            if (case == .receipt_failure) {
                const readonly = try directory.openFile(io, "receipt", .{});
                defer readonly.close(io);
                if (std.c.dup2(readonly.handle, 1) < 0) return error.TestRedirectFailed;
            }
            outcome = if (@backingInt(case) % 2 == 0) login(init, "codex", false, null, null, Fixture.exchange) else login(init, "chatgpt", true, null, null, Fixture.exchange);
        }
        if (Fixture.signal_thread) |thread| thread.join();
        custodian.done.store(true, .release);
        if (custodian_thread) |thread| {
            thread.join();
            custodian_thread = null;
            try std.testing.expect(custodian.completed_while_held);
        }
        if (Fixture.signal_failure) |err| return err;
        var restored: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, null, &restored);
        try std.testing.expectEqual(std.posix.SIG.IGN, restored.handler.handler);
        var receipts: [2048]u8 = undefined;
        const receipt_bytes = try directory.readFile(io, "receipt", &receipts);
        if (before or case == .credential_failure) {
            if (before) {
                try std.testing.expectError(error.LoginInterrupted, outcome);
            } else {
                try std.testing.expectEqual(LoginState.publishing, login_state.load(.acquire));
                if (outcome) |_| return error.CredentialFailureNotReported else |err| try std.testing.expect(err != error.LoginInterrupted);
            }
            try std.testing.expectEqual(@as(usize, 0), receipt_bytes.len);
            if (existing) {
                var bytes: [4096]u8 = undefined;
                defer std.crypto.secureZero(u8, &bytes);
                try std.testing.expectEqualStrings(prior_auth, try directory.readFile(io, "codex.json", &bytes));
            } else {
                var scratch: codex_credentials.Scratch = undefined;
                try std.testing.expectError(error.FileNotFound, codex_credentials.loadInto(path, &scratch.current, &scratch));
            }
        } else {
            if (case == .receipt_failure) {
                if (outcome) |_| return error.ReceiptFailureNotReported else |err| try std.testing.expect(err != error.LoginInterrupted);
            } else try outcome;
            try std.testing.expectEqual(LoginState.publishing, login_state.load(.acquire));
            var scratch: codex_credentials.Scratch = undefined;
            const record = &scratch.current;
            try codex_credentials.loadInto(path, record, &scratch);
            defer std.crypto.secureZero(u8, std.mem.asBytes(record));
            try std.testing.expectEqualStrings(codex_auth.fixture_account_id, record.account_id.slice());
            try std.testing.expectEqualStrings("new-synthetic-refresh", record.refresh_token.slice());
            try std.testing.expectEqual(@as(u64, if (existing) 2 else 1), record.generation);
            if (case != .receipt_failure) try std.testing.expect(std.mem.indexOf(u8, receipt_bytes, "Rui: Signed in to ChatGPT with a device code.\n") != null);
            if (case == .missing_home or case == .preference_failure) {
                try std.testing.expect(std.mem.indexOf(u8, receipt_bytes, "ChatGPT (device code) may not be saved as the default for new Sessions") != null);
                try std.testing.expect(std.mem.indexOf(u8, receipt_bytes, if (case == .missing_home) "InvalidHome" else "UnsupportedPreferencesVersion") != null);
            }
        }
        if (existing) {
            var bytes: [1024]u8 = undefined;
            try std.testing.expectEqualStrings(prior_defaults, try directory.readFile(io, "preferences", &bytes));
        } else if (case == .preference_failure) {
            var bytes: [1024]u8 = undefined;
            try std.testing.expectEqualStrings("version=9\n", try directory.readFile(io, "preferences", &bytes));
        } else {
            const defaults = try preferences.load(home);
            try std.testing.expectEqualStrings(if (before or case == .credential_failure or case == .missing_home) "" else "codex", defaults.provider.slice());
            try std.testing.expectEqualStrings("", defaults.model.slice());
        }
        try std.testing.expect(std.mem.indexOf(u8, receipt_bytes, "new-synthetic-refresh") == null);
        try std.testing.expect(std.mem.indexOf(u8, receipt_bytes, codex_auth.fixture_access_token) == null);
    }
}

test "SIGINT and credential publication have one winner" {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = onLoginInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &action, &previous);
    defer std.posix.sigaction(.INT, &previous, null);
    defer login_state.store(.cancellable, .release);
    login_state.store(.cancellable, .release);
    try std.posix.raise(.INT);
    try std.testing.expect(loginInterrupted());
    try std.testing.expect(login_state.cmpxchgStrong(.cancellable, .publishing, .acq_rel, .acquire) != null);
    login_state.store(.cancellable, .release);
    try std.testing.expect(login_state.cmpxchgStrong(.cancellable, .publishing, .acq_rel, .acquire) == null);
    try std.posix.raise(.INT);
    try std.testing.expect(!loginInterrupted());
    try std.testing.expectEqual(LoginState.publishing, login_state.load(.acquire));
}

const NewSessionOptions = struct {
    store: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,

    fn parse(args: []const []const u8) !?NewSessionOptions {
        var nothing = std.heap.FixedBufferAllocator.init(&.{});
        var problem: cli_args.Refusal = undefined;
        const parsed = cli_args.fresh_session.parse(args, nothing.allocator(), &problem) catch {
            reportParseProblem(problem, null, null, null);
            return error.InvalidInvocation;
        };
        if (parsed.help) return null;
        return .{ .store = parsed.get("store"), .provider = parsed.get("connection"), .model = parsed.get("model") };
    }
};

fn requireInteractiveTerminal(init: std.process.Init, purpose: []const u8) !void {
    if (std.c.isatty(0) != 1 or std.c.isatty(1) != 1) {
        stderr.diagnostic("rui needs terminal input and output {s}; scripts and agents use rui session start or rui session send --session ID, with Message text on stdin. No Host or Session changed. [terminal_required]\n", .{purpose});
        return error.InteractiveTerminalRequired;
    }
    if (!terminal.Environment.read(init.environ_map).interactive()) {
        stderr.diagnostic("rui needs a terminal that supports cursor addressing {s}; TERM=dumb does not. Set TERM for your terminal or use explicit one-shot commands. No Host or Session changed. [terminal_required]\n", .{purpose});
        return error.InteractiveTerminalRequired;
    }
}

fn newSession(init: std.process.Init, args: []const []const u8) !void {
    const options = try NewSessionOptions.parse(args) orelse return std.Io.File.stdout().writeStreamingAll(init.io, usage_text);
    try requireInteractiveTerminal(init, "to open the overview");
    const restoration = RelaunchStartup.read(init, options.store) catch |err| {
        stderr.diagnosticBytes("rui: Could not restore the open Session and drafts after relaunch.\n");
        return reportedFailure(err);
    };
    if (restoration) |restored| {
        defer restored.handoff.deinit();
        return openExistingOverview(init, restored.paths.selector(), if (restored.handoff.value.open) |id| id[0..protocol.session_id_bytes].* else null, .{
            .store = restored.paths.selector(),
            .provider = options.provider,
            .model = options.model,
        }, &restored.handoff.value);
    }
    const entry = try init.gpa.create(OverviewEntry);
    defer init.gpa.destroy(entry);
    try prepareOverview(init, options, entry, .{});
    const summary = if (entry.launch) |*launch| launch.summary() else null;
    const refused = if (summary) |*launch| if (launch.* == .failed and launch.failed.reason() != null) launch.* else null else null;
    if (refused == null) if (entry.launch) |*launch| try reportHostLaunch(init.io, launch, true, false, 0);
    const selectors: new_session_selection.Intent = .{ .store = options.store, .provider = options.provider, .model = options.model };
    return openOverview(init, .{
        .store = entry.store.slice(),
        .workspace = entry.workspace_buffer[0..entry.workspace_len],
        .home = entry.home,
        .directory = undefined,
        .default = Overview.Options.chatDefault(entry.binding),
        .sign_in = entry.needsSignIn(),
        .login_at = entry.login_at,
        .selectors = selectors,
        .launch = refused,
    });
}

fn openOverview(init: std.process.Init, options: Overview.Options) !void {
    const directory_buffer = try init.gpa.create([std.Io.Dir.max_path_bytes]u8);
    defer init.gpa.destroy(directory_buffer);
    var with_directory = options;
    with_directory.directory = requestDirectory(init, directory_buffer) catch |err| return Overview.printFailure(err, options.store, options.open, null);
    if (try Overview.run(init, with_directory, .{ .scratch = renderScratch, .command = sessionCommand, .configure = sessionConfigure, .requests = sessionRequests, .status = sessionStatus, .confirm = sessionConfirm, .transport_failure = readTransportFailure, .activate = activateOverview, .ready = overviewProviderReady, .start_host = startOverviewHost })) |request| {
        defer request.deinit(init.gpa);
        finishRelaunch(init, with_directory, request, .{});
    }
}

const RelaunchHooks = struct {
    replace: *const fn (std.process.Init, []const []const u8) anyerror!void = replaceRui,
};

fn replaceRui(init: std.process.Init, argv: []const []const u8) !void {
    return std.process.replace(init.io, .{ .argv = argv, .environ_map = init.environ_map });
}

const RelaunchStartup = struct {
    paths: platform.Paths,
    handoff: std.json.Parsed(@import("relaunch_handoff.zig").Payload),

    fn read(init: std.process.Init, explicit_store: ?[]const u8) !?RelaunchStartup {
        const handoff = @import("relaunch_handoff.zig");
        if (!handoff.pending(init.environ_map)) return null;
        const home = init.environ_map.get("HOME") orelse return null;
        const destination = explicit_store orelse {
            if (try handoff.read(init, home, "")) |value| value.deinit();
            return null;
        };
        const paths = try preflightExistingOverview(init.io, destination);
        return .{ .paths = paths, .handoff = try handoff.read(init, home, paths.selector()) orelse return null };
    }
};

test "relaunch startup consumes drafts once and reports failures to restore them" {
    const Fault = struct {
        fn read(_: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
            return error.InputOutput;
        }

        fn stat(_: ?*anyopaque, _: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            return error.SystemResources;
        }
    };
    const handoff = @import("relaunch_handoff.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", home);
    var init: std.process.Init = undefined;
    init.gpa = gpa;
    init.io = io;
    init.environ_map = &environment;
    const store = try std.fs.path.join(gpa, &.{ home, "store" });
    defer gpa.free(store);
    var lease = try platform.StoreLease.acquire(io, store);
    lease.release();
    const payload: handoff.Payload = .{
        .v = 1,
        .store = store,
        .open = "aaaaaa",
        .overview = .{ .bytes = "", .cursor = 0 },
        .drafts = &.{.{ .id = "aaaaaa", .snapshot = .{ .bytes = "draft", .cursor = 2 } }},
        .line = "",
    };
    const bytes = try handoff.encode(gpa, payload);
    defer gpa.free(bytes);
    for (std.enums.values(enum { restore, allocation, read, stat })) |mode| {
        const path = try handoff.writeEncoded(init, home, bytes);
        defer gpa.free(path);
        try environment.put("RUI_RELAUNCH", path);
        var startup = init;
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        var table = io.vtable.*;
        startup.io.vtable = &table;
        switch (mode) {
            .restore => {},
            .allocation => startup.gpa = failing.allocator(),
            .read => table.fileReadPositional = Fault.read,
            .stat => table.fileStat = Fault.stat,
        }
        const result = RelaunchStartup.read(startup, store);
        defer if (result) |restored| {
            if (restored) |value| value.handoff.deinit();
        } else |_| {};
        try std.testing.expectEqualStrings("", environment.get("RUI_RELAUNCH").?);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
        switch (mode) {
            .restore => try std.testing.expectEqualDeep(payload, (try result).?.handoff.value),
            .allocation => try std.testing.expectError(error.OutOfMemory, result),
            .read => try std.testing.expectError(error.InputOutput, result),
            .stat => try std.testing.expectError(error.SystemResources, result),
        }
    }
}

fn relaunchArguments(executable: []const u8, store: []const u8, selectors: new_session_selection.Intent, buffer: *[7][]const u8) []const []const u8 {
    buffer[0] = executable;
    buffer[1] = "--store";
    buffer[2] = store;
    var count: usize = 3;
    inline for (.{ .{ "provider", "connection" }, .{ "model", "model" } }) |pair| {
        if (@field(selectors, pair[0])) |value| {
            buffer[count] = "--" ++ pair[1];
            buffer[count + 1] = value;
            count += 2;
        }
    }
    return buffer[0..count];
}

fn finishRelaunch(init: std.process.Init, options: Overview.Options, request: Overview.Relaunch, hooks: RelaunchHooks) void {
    startRelaunch(init, options, request, hooks) catch {
        request.writeFallback(options.store);
        stderr.diagnosticBytes("rui: The new Rui could not be started.\n");
    };
}

fn startRelaunch(init: std.process.Init, options: Overview.Options, request: Overview.Relaunch, hooks: RelaunchHooks) !void {
    const handoff = @import("relaunch_handoff.zig");
    const path = try handoff.writeEncoded(init, options.home, request.handoff);
    defer init.gpa.free(path);
    defer handoff.discard(init, path);
    try init.environ_map.put("RUI_RELAUNCH", path);
    defer init.environ_map.put("RUI_RELAUNCH", "") catch {};
    var argv: [7][]const u8 = undefined;
    try hooks.replace(init, relaunchArguments(request.executable, options.store, options.selectors, &argv));
}

test "relaunch argv pins the actual Store with every explicit selector subset" {
    for (0..8) |mask| {
        const selectors: new_session_selection.Intent = .{
            .store = if (mask & 1 != 0) "./store as given" else null,
            .provider = if (mask & 2 != 0) "connection" else null,
            .model = if (mask & 4 != 0) "model pin" else null,
        };
        var buffer: [7][]const u8 = undefined;
        const args = relaunchArguments("/published/build/bin/rui", "/canonical/original-store", selectors, &buffer);
        try std.testing.expectEqualStrings("/published/build/bin/rui", args[0]);
        try std.testing.expectEqualStrings("--store", args[1]);
        try std.testing.expectEqualStrings("/canonical/original-store", args[2]);
        var at: usize = 3;
        inline for (.{ .{ "provider", "connection" }, .{ "model", "model" } }) |pair| if (@field(selectors, pair[0])) |value| {
            try std.testing.expectEqualStrings("--" ++ pair[1], args[at]);
            try std.testing.expectEqualStrings(value, args[at + 1]);
            at += 2;
        };
        try std.testing.expectEqual(at, args.len);
    }
}

test "relaunch replacement failure retains departure and deletes the handoff without exec" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var environment = std.process.Environ.Map.init(gpa);
    defer environment.deinit();
    var init: std.process.Init = undefined;
    init.io = io;
    init.gpa = gpa;
    init.environ_map = &environment;
    const Mock = struct {
        var calls: usize = 0;
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var path_len: usize = 0;

        fn replace(invocation: std.process.Init, argv: []const []const u8) !void {
            calls += 1;
            try std.testing.expectEqualStrings("/published/build/bin/rui", argv[0]);
            try std.testing.expectEqualStrings("--store", argv[1]);
            try std.testing.expectEqualStrings("/canonical/store", argv[2]);
            try std.testing.expectEqual(@as(usize, 3), argv.len);
            const named = invocation.environ_map.get("RUI_RELAUNCH").?;
            @memcpy(path[0..named.len], named);
            path_len = named.len;
            const file = try std.Io.Dir.cwd().openFile(invocation.io, named, .{});
            defer file.close(invocation.io);
            try std.testing.expectEqual(@as(u64, 7), (try file.stat(invocation.io)).size);
            return error.FileNotFound;
        }
    };
    Mock.calls = 0;
    const request: Overview.Relaunch = .{
        .executable = "/published/build/bin/rui",
        .handoff = "handoff",
        .fallback = .{ .receipt = "Installed receipt\n", .open = "k7m2qx".* },
    };
    const options: Overview.Options = .{ .store = "/canonical/store", .home = home, .directory = "", .workspace = "", .selectors = .{ .store = "./original store" } };
    const output = try tmp.dir.createFile(io, "departure", .{ .read = true });
    defer output.close(io);
    {
        const saved = std.c.dup(2);
        if (saved < 0) return error.TestRedirectFailed;
        defer closeDescriptor(saved);
        if (std.c.dup2(output.handle, 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved, 2) == 2);
        finishRelaunch(init, options, request, .{ .replace = Mock.replace });
    }
    try std.testing.expectEqual(@as(usize, 1), Mock.calls);
    try std.testing.expectEqualStrings("", environment.get("RUI_RELAUNCH").?);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, Mock.path[0..Mock.path_len], .{}));
    var bytes: [4096]u8 = undefined;
    const text = bytes[0..try output.readPositionalAll(io, &bytes, 0)];
    try std.testing.expect(std.mem.startsWith(u8, text, request.fallback.?.receipt));
    try std.testing.expect(std.mem.indexOf(u8, text, "Your chats keep working while you are away.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "k7m2qx") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "rui: The new Rui could not be started.\n"));
}

const OverviewEntry = struct {
    store: protocol.Bounded(protocol.max_store_bytes) = .{},
    workspace_buffer: [protocol.max_workspace_bytes]u8,
    workspace_len: usize,
    home: []const u8,
    binding: ?new_session_selection.Binding,
    launch: ?HostLaunchResult = null,
    login_at: ?u64,

    fn needsSignIn(self: *const OverviewEntry) bool {
        return self.binding == null and (self.launch == null or self.launch.?.outcome == .ready);
    }
};

const OverviewLaunch = struct {
    host: host_start.Ops = .{},
    apply_settings: ?*const client.Cancellation = null,
    handover: *const @TypeOf(handoverHost) = handoverHost,
    restart: *const fn (?*anyopaque, std.process.Init, []const u8, []const u8, *const client.Cancellation) anyerror!@import("host_activation.zig").Selected = restartChosen,

    fn restartChosen(_: ?*anyopaque, init: std.process.Init, home: []const u8, store: []const u8, cancellation: *const client.Cancellation) !@import("host_activation.zig").Selected {
        var batch = try @import("host_restart_all.zig").restartChosen(init, init.gpa, home, store, cancellation);
        defer batch.deinit(init.gpa);
        return batch.selected(store);
    }
};

fn prepareOverview(init: std.process.Init, options: NewSessionOptions, entry: *OverviewEntry, ops: OverviewLaunch) !void {
    if (options.model) |model| try admitModel(model);
    const intent: new_session_selection.Intent = .{ .store = options.store, .provider = options.provider, .model = options.model };
    var cwd = try std.Io.Dir.cwd().openDir(init.io, ".", .{});
    defer cwd.close(init.io);
    entry.workspace_len = try cwd.realPath(init.io, &entry.workspace_buffer);
    const home = init.environ_map.get("HOME") orelse return homeRequired("a new Session reads saved defaults and request captures under HOME");
    entry.home = home;
    const snapshot: new_session_selection.Snapshot = .{ .intent = intent, .defaults = if (intent.needsPreferences()) try preferences.load(home) else .{} };
    var fallback: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const destination = try snapshot.destination(home, &fallback);
    try preflightNewSession(init.io, destination.path, destination.saved);
    const readiness = overviewProviderReady(init, destination.path);
    const paths = platform.resolveClientPaths(init.io, destination.path) catch null;
    entry.login_at = null;
    entry.launch = null;
    entry.binding = null;
    try entry.store.set(destination.path);
    const observed: protocol_reply.HostStatus = if (paths != null and ops.apply_settings == null) ops.host.observe(ops.host.context, init.io, &paths.?, null) else .unavailable;
    if (observed == .ready) {
        entry.launch = .failed(.setup, error.HostLaunchFailed);
        host_start.launchReady(&entry.launch.?, observed.ready, &paths.?, true);
    } else {
        const initial = try snapshot.beforeHost(if (paths) |*selected| .{
            .kind = selected.kind,
            .identity = selected.store_identity.slice(),
        } else null, .init(readiness, null));
        switch (initial) {
            .sign_in => {
                _ = try host_start.inspectConnection(init, destination.path);
                return;
            },
            .discover => {},
            .selected => |binding| entry.binding = binding,
        }
        entry.launch = .failed(.setup, error.HostLaunchFailed);
        startSelectedOverviewHost(init, home, destination.path, ops, &entry.launch.?);
    }
    if (entry.launch.?.outcome == .ready) {
        const ready = &entry.launch.?.outcome.ready;
        entry.binding = try snapshot.choose(ready.facts.store.slice(), .resolved, .init(readiness, &ready.facts.capabilities.connections));
        if (entry.binding == null) return;
        const served = &ready.facts.capabilities.connections;
        if (!snapshot.serves(entry.binding, served)) {
            const selector = ready.selector;
            return launchFailure(&entry.launch.?, .provider_unserved, error.HostModelUnavailable, selector.slice());
        }
        var canonical: [protocol.max_store_bytes]u8 = undefined;
        const selection = platform.resolveClientSelection(destination.path);
        try entry.store.set(if (selection == .mysql) destination.path else try platform.canonicalStoreDestination(init.io, destination.path, &canonical));
    }
}

fn activateOverview(init: std.process.Init, intent: new_session_selection.Intent, apply_settings: ?*const client.Cancellation) !@import("SignIn.zig").Activation {
    return activateOverviewUsing(init, intent, .{ .apply_settings = apply_settings });
}

fn activateOverviewUsing(init: std.process.Init, intent: new_session_selection.Intent, ops: OverviewLaunch) !@import("SignIn.zig").Activation {
    const entry = try init.gpa.create(OverviewEntry);
    defer init.gpa.destroy(entry);
    try prepareOverview(init, .{ .store = intent.store, .provider = intent.provider, .model = intent.model }, entry, ops);
    return .{ .binding = entry.binding orelse return error.HostModelUnavailable, .store = entry.store, .launch = entry.launch };
}

fn storeReadiness(init: std.process.Init, store: []const u8, local: provider_selection.Readinesses) defaults_report.Overlay {
    const info = host_start.inspectConnection(init, store) catch return overlayConnections(init, store, defaults_report.overlayStore(local, null));
    return overlayConnections(init, store, defaults_report.overlayStore(local, .{ .readiness = info.readiness, .key_source = copiedKeySource(init, info.key_source) }));
}

fn overlayConnections(init: std.process.Init, store: []const u8, overlay: defaults_report.Overlay) defaults_report.Overlay {
    var result = overlay;
    host_start.inspectConnections(init, store, &result.readiness) catch {};
    return result;
}

fn copiedKeySource(init: std.process.Init, source: @FieldType(host_start.ConnectionInfo, "key_source")) ?defaults_report.KeySource {
    const key = source orelse return null;
    const arena = init.arena.allocator();
    return switch (key) {
        .file => |*file| defaults_report.KeySource{ .file = arena.dupe(u8, file.slice()) catch return null },
        .env => |*name| defaults_report.KeySource{ .env = arena.dupe(u8, name.slice()) catch return null },
        .default, .literal => null,
    };
}

fn overviewProviderReady(init: std.process.Init, store: []const u8) provider_selection.Readinesses {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    var read = init;
    read.arena = &arena;
    return storeReadiness(read, store, localReadiness(read)).readiness;
}

fn startSelectedOverviewHost(init: std.process.Init, home: []const u8, store: []const u8, ops: OverviewLaunch, result: *HostLaunchResult) void {
    if (ops.apply_settings) |cancellation| guided: {
        host_start.spawn(init, .{ .dir = store }, ops.host, null, result);
        const selected = (switch (result.outcome) {
            .failed => |*failure| if (failure.cause.kind == .incompatible) ops.handover(init, home, store, null) else return,
            .ready => |*ready| if (ready.adopted) ops.restart(ops.host.context, init, home, store, cancellation) else break :guided,
        }) catch |err| return launchFailure(result, .setup, err, null);
        if (result.outcome == .failed and @import("host_activation.zig").startStep(selected) == .keep_incompatible) return;
        switch (selected.attachment()) {
            .refused => return host_start.handoverFailed(result, selected),
            .instance => |instance| host_start.attachVerified(init.io, store, ops.host, instance, result),
            .fresh => {
                host_start.spawn(init, .{ .dir = store }, ops.host, null, result);
                if (result.outcome == .ready and result.outcome.ready.adopted) return host_start.handoverFailed(result, .{ .outcome = .replacement_observed });
            },
        }
    } else launchHost(init, .{ .dir = store }, ops.host, null, result);
}

fn preflightNewSession(io: std.Io, destination: []const u8, saved: bool) !void {
    holdStore(destination);
    if (saved) {
        _ = platform.resolveClientPaths(io, destination) catch |err| return storeFailure(err);
    } else platform.validateStoreDestination(io, destination) catch |err| return storeFailure(err);
}

fn joinedProviders(comptime separator: []const u8) []const u8 {
    comptime var text: []const u8 = "";
    inline for (@typeInfo(protocol.Provider).@"enum".field_names, 0..) |name, index| text = text ++ (if (index == 0) "" else separator) ++ name;
    return text;
}

fn localReadiness(init: std.process.Init) provider_selection.Readinesses {
    var readiness: provider_selection.Readinesses = .{};
    for (std.enums.values(protocol.Provider)) |provider|
        readiness.set(provider_route.nameOf(provider), providerReadiness(init, provider) catch .credential_error);
    return readiness;
}

fn providerReadiness(init: std.process.Init, provider: protocol.Provider) !provider_selection.Readiness {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    switch (provider) {
        inline .codex, .chatgpt => |sign_in| {
            const path = try signInPath(init, sign_in, &path_buffer);
            return switch (try codex_auth.localStatus(path, codex_auth.nowSeconds(init.io))) {
                .missing => .missing,
                .configured => .configured,
                .renewal_due => .renewal_due,
                .refresh_required => .refresh_required,
            };
        },
        .openai => return if (try api_key.present(try credential_location.default(init.environ_map, .openai, &path_buffer))) .configured else .missing,
    }
}

fn serve(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const io = init.io;
    const settings = try std.heap.c_allocator.create(host_settings.Settings);
    defer std.heap.c_allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var tuning = try @import("server_host.zig").Tuning.fromOptions(parsed);
    tuning.home = init.environ_map.get("HOME");
    tuning.github_environment = init.environ_map;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var preparation_failure: start_report.Failure = undefined;
    const prepared = if (parsed.get(settings_handoff.input_option)) |descriptor| frozen: {
        const fd = std.fmt.parseInt(c_int, descriptor, 10) catch unreachable;
        if (fd != settings_handoff.child_descriptor) {
            preparation_failure = .init(.settings_invalid, "private child input is not its reserved launch descriptor");
            return writeRefusal(io, &preparation_failure, .invalid);
        }
        var frozen = launch_transfer.readHandoff(init.gpa, io, fd) catch {
            preparation_failure = .init(.settings_invalid, "missing, malformed or unsupported private settings handoff");
            return writeRefusal(io, &preparation_failure, .invalid);
        };
        defer frozen.deinit(init.gpa);
        tuning.admitted_directory = selected;
        tuning.settings_digest = settings_handoff.digest(frozen.bytes);
        break :frozen try admitHost(init, .{ .frozen = frozen.bytes }, selected, settings, &preparation_failure, .detached, .start);
    } else try admitHost(init, .{ .layered = parsed }, selected, settings, &preparation_failure, .foreground, .start);
    const host_entry = @import("host_serve_entry.zig");
    const request: host_entry.Request = .{ .directory = selected, .prepared = prepared, .tuning = tuning };
    if (@import("transport_options").linked_host_serve) {
        const own_executable = try @import("self_executable.zig").path(io);
        return switch (host_entry.invoke(.{
            .process = init.minimal,
            .environment = init.environ_map,
            .request = request,
            .own_executable = own_executable,
        })) {
            .done => {},
            .refusal => |rejected| writeRefusal(io, &rejected.failure, rejected.status),
            .failure => |failed| failure: {
                settleFailure(failed);
                break :failure error.Reported;
            },
        };
    }
    return host_serve_runtime.run(init, request, settleHostServe);
}

const HostAdmissionSource = union(enum) { layered: *const cli_args.Parsed, frozen: []const u8 };

fn admitHost(init: std.process.Init, source: HostAdmissionSource, selected: []const u8, settings: *host_settings.Settings, failure: *start_report.Failure, admission: host_start.Admission, attempt: host_start.Attempt) !host_settings.Prepared {
    const intake = switch (source) {
        .layered => |parsed| host_start.intake(init, parsed, selected, settings, failure, admission),
        .frozen => |bytes| host_start.intakeFrozen(init, bytes, selected, settings, failure),
    };
    intake catch |err| {
        if (err == error.SettingsInvalid) return writeAttemptRefusal(init.io, attempt, failure, caller_exit.knownError(err));
        return err;
    };
    return finishHostAdmission(init, selected, settings, failure, attempt);
}

fn finishHostAdmission(init: std.process.Init, selected: []const u8, settings: *host_settings.Settings, failure: *start_report.Failure, attempt: host_start.Attempt) !host_settings.Prepared {
    var connected: providers.Connected = .{ .allocator = init.gpa };
    defer connected.wipe();
    if (try host_start.resolveConnections(init, settings, &connected, .admission)) |refusal|
        return writeAttemptRefusal(init.io, attempt, &refusal, caller_exit.knownError(error.SettingsInvalid));
    const served = providers.fromSettings(settings, &connected);
    if (try served.proxyRefusal(std.heap.c_allocator)) |reason| {
        var text: [start_report.max_refusal_message_bytes]u8 = undefined;
        failure.* = .init(.proxy_unusable, std.fmt.bufPrint(&text, "https_proxy/HTTPS_PROXY {s}; Rui tunnels only through an http:// proxy", .{reason}) catch unreachable);
        return writeAttemptRefusal(init.io, attempt, failure, .environment);
    }
    return host_start.admitSelected(init, selected, settings, failure) catch |err| {
        if (err == error.SettingsInvalid) return writeAttemptRefusal(init.io, attempt, failure, caller_exit.knownError(err));
        return err;
    };
}

fn settleHostServe(io: std.Io, outcome: host_serve_runtime.Outcome) !void {
    return switch (outcome) {
        .done => {},
        .refusal => |rejected| writeRefusal(io, &rejected.failure, rejected.status),
        .failure => |err| err,
    };
}

test "connection allocation failure propagates through Host admission and serving" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const settings = try gpa.create(host_settings.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    settings.providers.entries = .{ .codex = null, .openai = null, .chatgpt = null };
    settings.connections.entries = &.{.{ .value = .{
        .name = @import("connection.zig").Name.parse("local").?,
        .label = "Local",
        .base_url = "http://127.0.0.1:9/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"openai-responses/2", .web_search = false }},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = null },
    }, .document = .{} }};
    const directory = "/tmp/rui-connection-test";
    try host_settings.anchor(settings, directory);
    var failure: start_report.Failure = .init(.settings_invalid, "stale refusal");
    const prepared = try host_settings.seal(settings, &failure);
    var vtable = std.testing.io.vtable.*;
    vtable.operate = std.Io.failingOperate;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = failing.allocator(), .io = io, .environ_map = &environment, .preopens = .empty };
    const admission = finishHostAdmission(init, directory, settings, &failure, .start);
    try std.testing.expect(failing.has_induced_failure);
    failing = .init(gpa, .{ .fail_index = 0 });
    const serving = host_serve_runtime.run(init, .{ .directory = directory, .prepared = prepared, .tuning = .{} }, struct {
        fn receive(_: std.Io, outcome: host_serve_runtime.Outcome) host_serve_runtime.Outcome {
            return outcome;
        }
    }.receive);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectError(error.OutOfMemory, admission);
    try std.testing.expect(serving == .failure);
    try std.testing.expectEqual(error.OutOfMemory, serving.failure);
}

test "start report CLI publishes once before settling every Host outcome" {
    const Probe = struct {
        var output: [4096]u8 = undefined;
        var used: usize = 0;

        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (operation == .file_write_streaming and operation.file_write_streaming.file.handle == 1) {
                const write = operation.file_write_streaming;
                var out = std.Io.Writer.fixed(output[used..]);
                out.writeAll(write.header) catch return .{ .file_write_streaming = error.NoSpaceLeft };
                for (write.data, 0..) |part, index| {
                    const repeats = if (index == write.data.len - 1) write.splat else 1;
                    for (0..repeats) |_| out.writeAll(part) catch return .{ .file_write_streaming = error.NoSpaceLeft };
                }
                used += out.buffered().len;
                return .{ .file_write_streaming = out.buffered().len };
            }
            return std.testing.io.vtable.operate(userdata, operation);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.operate = Probe.operate;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const supplied_line = "{\"rui_start_error\":{\"code\":\"store_fenced\",\"message\":\"the MySQL Store lost ownership or its connection; restart the Host\"}}\n";
    const fallback_line = "{\"rui_start_error\":{\"code\":\"runtime_dir_unusable\",\"message\":\"another Host owns this runtimeDir\"}}\n";
    const mysql_line = "{\"rui_start_error\":{\"code\":\"store_locked\",\"message\":\"another Host owns this Store\"}}\n";
    const saved_exit_status = exit_status;
    defer exit_status = saved_exit_status;
    for ([_]host_start.ShutdownPolicy{ .detached, .stdin }) |lifetime| {
        for ([_]start_report.Store{ .sqlite, .mysql }) |store| {
            for ([_]bool{ false, true }) |supplied| {
                for ([_]?anyerror{ null, error.EffectAwareShutdown, error.RuntimeDirectoryInUse, error.StoreAlreadyOwned, error.StoreLocked, error.StoreFenced, error.OutOfMemory }) |err| {
                    const failure: ?start_report.Failure = if (supplied)
                        .init(.store_fenced, "the MySQL Store lost ownership or its connection; restart the Host")
                    else
                        null;
                    Probe.used = 0;
                    exit_status = .done;
                    const result = host_serve_runtime.finish(lifetime, store, failure, if (err) |value| value else {});
                    const outcome = settleHostServe(io, result);
                    const expected = if (supplied) supplied_line else if (err != null and err.? == error.RuntimeDirectoryInUse) fallback_line else if (err != null and (err.? == error.StoreAlreadyOwned or (store == .mysql and err.? == error.StoreLocked))) mysql_line else "";
                    if (expected.len != 0) {
                        try std.testing.expectError(error.Reported, outcome);
                        try std.testing.expectEqual(if (!supplied and err != null and err.? == error.StoreAlreadyOwned) caller_exit.Status.environment else caller_exit.Status.unclassified, exit_status);
                    } else if (err) |value| {
                        if (value == error.EffectAwareShutdown and lifetime == .stdin) {
                            try outcome;
                        } else try std.testing.expectError(value, outcome);
                    } else try outcome;
                    try std.testing.expectEqualStrings(expected, Probe.output[0..Probe.used]);
                }
            }
        }
    }
}

test "CLI-31 Host launch reports typed refusals and their attempt" {
    const Probe = struct {
        var output: [2][4096]u8 = undefined;
        var used: [2]usize = .{ 0, 0 };
        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (operation == .file_write_streaming) {
                const write = operation.file_write_streaming;
                if (write.file.handle == 1 or write.file.handle == 2) {
                    const index: usize = @intCast(write.file.handle - 1);
                    var out = std.Io.Writer.fixed(output[index][used[index]..]);
                    out.writeAll(write.header) catch return .{ .file_write_streaming = error.NoSpaceLeft };
                    for (write.data, 0..) |bytes, part| {
                        const repeats = if (part == write.data.len - 1) write.splat else 1;
                        for (0..repeats) |_| out.writeAll(bytes) catch return .{ .file_write_streaming = error.NoSpaceLeft };
                    }
                    used[index] += out.buffered().len;
                    return .{ .file_write_streaming = out.buffered().len };
                }
            }
            return std.testing.io.vtable.operate(userdata, operation);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.operate = Probe.operate;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const saved_status = exit_status;
    defer exit_status = saved_status;
    const causes = [_]struct { err: anyerror, status: caller_exit.Status }{
        .{ .err = error.HostStartupFailed, .status = .unclassified },
        .{ .err = error.StoreIdentityMismatch, .status = .environment },
        .{ .err = error.StoreAlreadyOwned, .status = .environment },
    };
    const source_cases = [_]struct { source: enum { ordinary, checking, starting }, sentence: []const u8 }{
        .{ .source = .ordinary, .sentence = "the Host did not start" },
        .{ .source = .checking, .sentence = "these settings would not start a Host" },
        .{ .source = .starting, .sentence = "the Host did not start" },
    };
    for (causes) |cause| for (std.enums.values(start_report.StartError)) |code| for ([_]bool{ false, true }) |waited| for ([_]bool{ false, true }) |quiet| for (source_cases) |source| {
        var result: HostLaunchResult = .failed(.child_refused, cause.err);
        const refusal: start_report.Failure = .init(code, "original typed refusal");
        switch (source.source) {
            .ordinary => result.outcome.failed.detail = .{ .refusal = refusal },
            .checking => result.outcome.failed.detail = .{ .handover = .{ .outcome = .{ .refused = .{ .stage = .checking, .failure = refusal } } } },
            .starting => result.outcome.failed.detail = .{ .handover = .{ .outcome = .{ .refused = .{ .stage = .starting, .failure = refusal } } } },
        }
        if (waited) result.wait = .init(0);
        Probe.used = .{ 0, 0 };
        exit_status = .done;
        try std.testing.expectError(error.Reported, reportHostLaunch(io, &result, quiet, false, 0));
        var expected_json: [4096]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_json, "{{\"rui_start_error\":{{\"code\":\"{s}\",\"message\":\"original typed refusal\"}}}}\n", .{@tagName(code)}), Probe.output[0][0..Probe.used[0]]);
        var expected_sentence: [4096]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_sentence, "rui: {s}: original typed refusal [{s}]\n", .{ source.sentence, @tagName(code) }), Probe.output[1][0..Probe.used[1]]);
        const expected_status: caller_exit.Status = switch (source.source) {
            .ordinary => if (waited) cause.status else .invalid,
            .checking => .invalid,
            .starting => cause.status,
        };
        try std.testing.expectEqual(expected_status, exit_status);
    };
}

noinline fn writeRefusal(io: std.Io, failure: *const start_report.Failure, status: caller_exit.Status) error{Reported} {
    return writeAttemptRefusal(io, .start, failure, status);
}

fn writeAttemptRefusal(io: std.Io, sentence_for: ?host_start.Attempt, failure: *const start_report.Failure, status: caller_exit.Status) error{Reported} {
    recordExit(status);
    host_start.report(io, sentence_for, failure);
    return error.Reported;
}

const LiveAddress = struct { store: []const u8, session: []const u8 };

fn labelArgument(text: []const u8) error{InvalidLabel}!configure_input.OptionalPolicy {
    if (text.len == 0) return .{ .present = true, .value = null };
    if (protocol.validLabel(text)) return .{ .present = true, .value = text };
    _ = @import("stderr.zig").write("\nrui: --label must be one line of 1-100 bytes that is not blank. Nothing captured or changed. [invalid_label]\n" ++ cli_args.label_help);
    return error.InvalidLabel;
}

test "a Label argument sets, clears or refuses before capture" {
    try std.testing.expectEqualStrings("Review PR 412", (try labelArgument("Review PR 412")).value.?);
    const cleared = try labelArgument("");
    try std.testing.expect(cleared.present and cleared.value == null);
    const longest: [100]u8 = @splat('x');
    const too_long: [101]u8 = @splat('x');
    for ([_][]const u8{ "two\nlines", " ", &too_long }) |text| try std.testing.expectError(error.InvalidLabel, labelArgument(text));
    try std.testing.expectEqual(@as(usize, 100), (try labelArgument(&longest)).value.?.len);
}

fn admitModel(model: []const u8) error{InvalidModel}!void {
    var bytes: [4 * protocol.max_model_bytes + model_capability.model_help.len + 256]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    if (model_capability.validModelSyntax(model)) {
        if (model_capability.bundledId(model)) return;
        out.writeAll("rui: the bundled catalogs do not list ") catch unreachable;
        writeSafeTextTo(&out, model) catch unreachable;
        out.writeAll("; the Host estimates missing limits for your connection.\n") catch unreachable;
        _ = @import("stderr.zig").write(out.buffered());
        return;
    }
    out.writeAll("\nrui: invalid model ") catch unreachable;
    if (model.len <= protocol.max_model_bytes) {
        out.writeByte('"') catch unreachable;
        writeSafeTextTo(&out, model) catch unreachable;
        out.writeByte('"') catch unreachable;
    } else {
        out.print("ID ({d} bytes exceeds the {d}-byte limit)", .{ model.len, protocol.max_model_bytes }) catch unreachable;
    }
    out.writeAll(": a model ID is 1–256 printable non-space ASCII bytes. Nothing captured or changed.\n" ++ model_capability.model_help ++ "See rui session configure --help. [model_id_malformed]\n") catch unreachable;
    _ = @import("stderr.zig").write(out.buffered());
    return error.InvalidModel;
}

fn readContentFiles(parsed: *const cli_args.Parsed, input: *configure_input.ConfigureInput) void {
    inline for (@import("session_settings.zig").entries) |entry| {
        if (comptime entry.kind == .content and entry.cli != null)
            if (parsed.get(entry.cli.?.name)) |path| {
                @field(input, entry.field) = .{ .state = .value, .path = path };
            };
    }
}

test "configure reads every content setting's file from its option" {
    const session_settings = @import("session_settings.zig");
    inline for (session_settings.entries) |entry| {
        if (comptime entry.kind != .content or entry.cli == null) continue;
        var storage: [1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var refusal: cli_args.Refusal = undefined;
        const parsed = try cli_args.Command.session_configure.definition().parse(&.{ "--" ++ entry.cli.?.name, "-" }, fixed.allocator(), &refusal);
        var input: configure_input.ConfigureInput = .{ .store = "", .session = .create };
        readContentFiles(&parsed, &input);
        try std.testing.expectEqual(.value, @field(input, entry.field).state);
        try std.testing.expectEqualStrings("-", @field(input, entry.field).path);
    }
}

test "fresh Session Store selection uses the same saved revision as creation defaults" {
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const home = tmp.root[0..tmp.root_len];
    const first = try preferences.update(home, .{ .store = .{ .set = home } }, &.initFill(.configured));
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buffer, "{s}/other", .{home});
    try tmp.dir.createDir(io, "other", .fromMode(0o700));
    _ = try preferences.update(home, .{ .store = .{ .set = other } }, &.initFill(.configured));
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &env, .preopens = .empty };
    const previous = failure_held;
    defer failure_held = previous;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(home, try selectedStoreWithDefaults(init, null, &buffer, &first));
    try std.testing.expectEqualStrings(other, try selectedStore(init, null, &buffer));
    try env.put("RUI_STORE", other);
    try std.testing.expectError(error.InvalidRuiAddress, selectedStoreWithDefaults(init, null, &buffer, &first));
    try std.testing.expectEqualStrings(other, try selectedStoreWithDefaults(init, other, &buffer, &first));
    try env.put("RUI_ADDRESS", "k7m2qx");
    try env.put("RUI_SENDER_HANDLE", "synthetic");
    try std.testing.expectEqualStrings(other, try selectedStoreWithDefaults(init, null, &buffer, &first));
}

fn checkFreshCapture(command: cli_args.Command) !void {
    const Change = struct {
        var home: []const u8 = undefined;
        var original: []const u8 = undefined;
        var next: []const u8 = undefined;

        fn emptyStdin(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (operation == .file_read_streaming and operation.file_read_streaming.file.handle == std.Io.File.stdin().handle) return .{ .file_read_streaming = error.EndOfStream };
            return std.testing.io.vtable.operate(userdata, operation);
        }

        fn openDir(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            if (std.mem.eql(u8, path, original)) {
                original = "";
                _ = preferences.update(home, .{ .store = .{ .set = next }, .model = .{ .set = "later" } }, &.initFill(.configured)) catch return error.Unexpected;
            }
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, options);
        }
    };
    const previous = failure_held;
    defer failure_held = previous;
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const root = tmp.root[0..tmp.root_len];
    const first = try std.fs.path.join(memory, &.{ root, "first" });
    const second = try std.fs.path.join(memory, &.{ root, "second" });
    try tmp.dir.createDir(io, "first", .fromMode(0o700));
    try tmp.dir.createDir(io, "second", .fromMode(0o700));
    _ = try preferences.update(root, .{ .store = .{ .set = first }, .provider = .{ .set = "openai" }, .model = .{ .set = "original" } }, &.initFill(.configured));
    Change.home = root;
    Change.original = first;
    Change.next = second;
    var vtable = io.vtable.*;
    vtable.dirOpenDir = Change.openDir;
    vtable.operate = Change.emptyStdin;
    var environment: std.process.Environ.Map = .init(memory);
    try environment.put("HOME", root);
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = .{ .userdata = io.userdata, .vtable = &vtable }, .environ_map = &environment, .preopens = .empty };
    const record = try std.fs.path.join(memory, &.{ root, "request.json" });
    const args = [_][]const u8{ "--record", record, "--key", "request", "--text", "hello" };
    var refusal: cli_args.Refusal = undefined;
    const parsed = try command.definition().parse(if (command == .session_start) &args else args[0..4], memory, &refusal);
    try std.testing.expectError(error.HostNotServing, configure(init, .{ .io = init.io }, &parsed, null, command == .session_start, null));
    try std.testing.expectEqualStrings(second, (try preferences.load(root)).store.slice());
    const bytes = try tmp.dir.readFileAlloc(io, "request.json", memory, .limited(4096));
    const Request = struct { store: []const u8, configuration: struct { connection: []const u8, model: []const u8 } };
    const saved = try std.json.parseFromSliceLeaky(Request, memory, bytes, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("openai", saved.configuration.connection);
    try std.testing.expectEqualStrings("original", saved.configuration.model);
    try std.testing.expectEqualStrings(first, saved.store);
    try std.testing.expectEqualStrings(first, failure_held.store.?);
}

test "fresh Session start captures the Store that supplied its binding" {
    try checkFreshCapture(.session_start);
}

test "fresh Session configure captures the Store that supplied its binding" {
    try checkFreshCapture(.session_configure);
}

fn configure(init: std.process.Init, requester: client.Requests, parsed: *const cli_args.Parsed, live: ?LiveAddress, start: bool, observed: ?*configure_outcome.Outcome) !bool {
    const io = init.io;
    const named = if (live) |address| address.session else parsed.get("session");
    var input = try configure_input.fromArguments(parsed, named);
    readContentFiles(parsed, &input);
    if (input.model.present) try admitModel(input.model.value);
    if (parsed.get("label")) |text| input.label = try labelArgument(text);
    var binding: new_session_selection.Binding = .{};
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var store_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (input.creation()) |creation| {
        const intent: new_session_selection.Intent = .{ .provider = creation.provider, .model = creation.model };
        const snapshot: new_session_selection.Snapshot = .{ .intent = intent, .defaults = if (creation.preferences) blk: {
            const home = init.environ_map.get("HOME") orelse return homeRequired("fresh configuration with omitted defaults reads saved preferences");
            break :blk preferences.load(home) catch |err| return preferenceFailure(err);
        } else .{} };
        input.store = try selectedStoreWithDefaults(init, parsed.get("store"), &store_buffer, if (creation.preferences) &snapshot.defaults else null);
        const readiness = overviewProviderReady(init, input.store);
        const status: protocol_reply.HostStatus = if (intent.model == null or intent.provider == null) client.hostStatus(io, .{ .selected = input.store }, null) else .unavailable;
        binding = try snapshot.headless(.init(readiness, if (status == .ready) &status.ready.capabilities.connections else null));
        input.bind(binding.provider.slice(), binding.model.slice());
        input.applySavedCreation(creation.savedEffort(snapshot.defaults.reasoning_effort), snapshot.defaults.permission_mode);
        if (creation.workspace_from_cwd) {
            var cwd = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer cwd.close(io);
            const length = try cwd.realPath(io, &workspace_buffer);
            input.workspace = .{ .present = true, .value = workspace_buffer[0..length] };
        }
    }
    if (start) {
        try message(init, parsed, input);
        return false;
    }
    var step: ?client.Step = .store;
    return configureCaptured(init, requester, parsed, live, input, &step, observed) catch |err| {
        return if (step == .store) storeFailure(err) else err;
    };
}

fn configureCaptured(init: std.process.Init, requester: client.Requests, parsed: *const cli_args.Parsed, live: ?LiveAddress, configuration: configure_input.ConfigureInput, step: *?client.Step, observed: ?*configure_outcome.Outcome) !bool {
    const io = init.io;
    const interactive = live != null;
    var input = configuration;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (input.creation() == null) input.store = try selectedStore(init, if (live) |address| address.store else parsed.get("store"), &selected_buffer);

    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    const sender = requester.withTestDropReply(parsed.get("test-drop-reply"));
    var captured = try takeCapture(step, client.captureConfigure(io, input, target));
    const saved = captured.identity().*;
    const replay = captured.replay;
    var telling: configure_outcome.Telling = .of(replay == .generated, interactive);
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = blk: {
        defer captured.close(io);
        if (!interactive) try announceCapture(io, &captured);
        break :blk takeReply(step, sender.sendCaptured(&captured, .{ .map = init.environ_map }, &reply_buffer), &captured);
    } catch |err| {
        if (observed) |outcome| outcome.* = configure_outcome.failed(.{ .key = saved.key.slice()[0..36].*, .store = saved.store }, if (step.*) |where| where.mayHaveReachedHost() else false);
        if (telling.failure(err, saved.key.slice())) |report| reportConfigurationFailure(report);
        return err;
    };
    if (observed) |outcome| outcome.* = configure_outcome.of(.{ .key = saved.key.slice()[0..36].*, .store = saved.store }, reply.answer);
    telling.heard(reply.answer);
    writeMutationReply(io, reply, if (telling.toPerson()) .interactive_configuration else .json, replay) catch |err| {
        if (telling.failure(err, saved.key.slice())) |report| reportConfigurationFailure(report);
        return err;
    };
    if (requester.cancellation) |token| if (telling.stopped(token.stopped.load(.acquire))) |verdict| {
        stderr.diagnostic("rui: Configuration {s}; use rui request inspect {s} to inspect the same saved admission.\n", .{ verdict, saved.key.slice() });
    };
    return reply.isAccepted();
}

fn reportConfigurationFailure(report: configure_outcome.FailureReport) void {
    if (report.unconfirmed()) recordExit(caller_exit.forCode(.unconfirmed, .reply_unconfirmed));
    stderr.diagnostic("{f}", .{report});
}

fn message(init: std.process.Init, parsed: *const cli_args.Parsed, configuration: ?configure_input.ConfigureInput) !void {
    const input_operands = try @import("message_operands.zig").ofOptions(init.arena.allocator(), parsed);
    var step: ?client.Step = .store;
    return messageWithStep(init, parsed, configuration, input_operands, &step) catch |err| {
        return if (step == .store) storeFailure(err) else err;
    };
}

fn messageWithStep(init: std.process.Init, parsed: *const cli_args.Parsed, configuration: ?configure_input.ConfigureInput, operands: []const client.MessageOperand, step: *?client.Step) !void {
    const io = init.io;
    const destination = if (configuration != null) "" else parsed.get("session").?;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = if (configuration) |start| start.store else try selectedStore(init, parsed.get("store"), &selected_buffer);
    const input = client.MessageInput{ .store = store, .session = destination, .text_path = "-", .configuration = configuration, .operands = operands };
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try takeCapture(step, client.captureMessage(io, input, target));
    const sender: client.Requests = .{ .io = io, .drop_reply = parsed.get("test-drop-reply") };
    if (configuration == null) return sendCapturedMutation(sender, &captured, .{ .map = init.environ_map }, step, .json);
    defer captured.close(io);
    try announceCapture(io, &captured);
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = try takeReply(step, sender.sendCaptured(&captured, .{ .map = init.environ_map }, &reply_buffer), &captured);
    if (!reply.isAccepted()) return writeMutationReply(io, reply, .json, captured.replay);
    const admitted = (try reply.answer).result.accepted.message.configuration orelse return error.InvalidResponse;
    const receipt = StartConfiguration.observed(configuration.?, &admitted);
    var output: JsonOutput = undefined;
    const writer = output.init(io, .stdout);
    writeMutationJson(writer, reply, receipt) catch |err| return output.failure(err);
    writer.writeByte('\n') catch |err| return output.failure(err);
    try output.finish();
}

fn takeStep(step: *?client.Step, stepped: anytype) !@FieldType(@TypeOf(stepped), "done") {
    if (stepped == .failed) if (stepped.failed.step) |failed| {
        step.* = failed;
    };
    return stepped.get();
}

fn takeCapture(step: *?client.Step, stepped: anytype) !client.CapturedRecord {
    const captured = try takeStep(step, stepped);
    step.* = .capture;
    return captured;
}

fn takeReply(step: *?client.Step, stepped: anytype, captured: *const client.CapturedRecord) !protocol_reply.MutationReply {
    holdStore(captured.selector());
    const reply = takeStep(step, stepped) catch |err| {
        const loss = ReplyLoss.of(step.*, err);
        if (loss == .unconfirmed or loss == .cancelled) {
            recordExit(caller_exit.forCode(.unconfirmed, .reply_unconfirmed));
            reportUnconfirmed(captured.identity().*, captured.replay, err);
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        return switch (loss) {
            .unconfirmed => error.CallerFailure,
            .cancelled, .as_is => err,
            .transport => if (captured.paths) |*paths| readTransportFailureAt(io, paths, err) else hostTransportFailure(io, captured.selector(), err),
            .store => storeFailure(err),
        };
    };
    step.* = if (reply.answer) |_| null else |_| .admission_response;
    return reply;
}

const ReplyLoss = enum {
    unconfirmed,
    cancelled,
    transport,
    store,
    as_is,

    fn of(step: ?client.Step, err: anyerror) ReplyLoss {
        const failed = step orelse return .as_is;
        if (failed.mayHaveReachedHost()) return if (err == error.Cancelled or err == error.Canceled) .cancelled else .unconfirmed;
        return switch (failed) {
            .connect, .endpoint => .transport,
            .store => .store,
            else => .as_is,
        };
    }
};

test "a mutation's lost reply is unconfirmed once it may have reached the Host, explained before that" {
    const Row = struct { step: ?client.Step, err: anyerror, want: ReplyLoss };
    const rows = [_]Row{
        .{ .step = null, .err = error.OutOfMemory, .want = .as_is },
        .{ .step = .upload, .err = error.BrokenPipe, .want = .unconfirmed },
        .{ .step = .admission_response, .err = error.EndOfStream, .want = .unconfirmed },
        .{ .step = .upload, .err = error.Cancelled, .want = .cancelled },
        .{ .step = .admission_response, .err = error.Canceled, .want = .cancelled },
        .{ .step = .connect, .err = error.ConnectionRefused, .want = .transport },
        .{ .step = .endpoint, .err = error.FileNotFound, .want = .transport },
        .{ .step = .connect, .err = error.Cancelled, .want = .transport },
        .{ .step = .store, .err = error.AccessDenied, .want = .store },
        .{ .step = .capture, .err = error.OutOfMemory, .want = .as_is },
        .{ .step = .stdin_read, .err = error.Cancelled, .want = .as_is },
        .{ .step = .input_file_read, .err = error.FileNotFound, .want = .as_is },
        .{ .step = .input_parse, .err = error.InvalidJson, .want = .as_is },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, ReplyLoss.of(row.step, row.err));
}

fn captureTarget(init: std.process.Init, parsed: *const cli_args.Parsed, directory_buffer: []u8) !client.CaptureTarget {
    if (parsed.get("record")) |record| return .{ .explicit = .{ .record = record, .key = parsed.get("key").? } };
    return .{ .generated = try requestDirectory(init, directory_buffer) };
}

fn sessionConfirm(init: std.process.Init, read: client.ReadContext, store: []const u8, session: []const u8) !void {
    const file = try renderScratch(init);
    defer file.close(init.io);
    _ = try session_view.currentWith(.selected(read.requests(), store, session), file);
}

fn confirmSessionConfigured(init: std.process.Init, requester: client.Requests, store: []const u8, session_ref: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    defer writer.flush() catch {};
    const report = try inspectWorkTo(init, requester, store, session_ref, &writer.interface);
    report.file.close(init.io);
    try writer.flush();
}

pub fn sessionStatus(io: std.Io, current: *const protocol_reply.Current, rows: std.Io.File, taken: *status_page.Session, shown: ?*const status_page.Session, actions: std.Io.File) anyerror!bool {
    try session_reads.takeStatus(taken, current);
    const Digest = struct {
        hash: std.hash.Wyhash = .init(0),
        count: u64 = 0,
        pub fn visit(self: *@This(), row: protocol_reply.Current.Attention) !void {
            if (row != .actionable) return;
            self.hash.update(std.mem.asBytes(&row.actionable.action.value));
            self.count += 1;
        }
    };
    var digest: Digest = .{};
    try current.traverse(io, rows, &digest);
    if (digest.count != current.actionable_count) return error.InvalidObservation;
    taken.work.actions = digest.hash.final();
    if (shown) |page| if (taken.eql(page)) return false;
    try actions.setLength(io, 0);
    var buffer: [1024]u8 = undefined;
    var output = actions.writer(io, &buffer);
    const List = struct {
        out: *std.Io.Writer,
        pub fn visit(self: *@This(), row: protocol_reply.Current.Attention) !void {
            if (row == .actionable) try status_page.writeAction(row.actionable.action.value, self.out);
        }
    };
    var list: List = .{ .out = &output.interface };
    try current.traverse(io, rows, &list);
    try output.interface.flush();
    return true;
}

comptime {
    std.debug.assert(status_page.max_session_bytes == protocol.max_session_bytes);
    std.debug.assert(status_page.max_label_bytes == protocol.max_label_bytes);
    std.debug.assert(status_page.max_path_bytes >= protocol.max_workspace_bytes and status_page.max_path_bytes >= std.Io.Dir.max_path_bytes);
    std.debug.assert(status_page.max_model_bytes == protocol.max_model_bytes);
    std.debug.assert(status_page.max_key_bytes == protocol.max_key_bytes);
    std.debug.assert(status_page.max_outcome_bytes == protocol.max_code_bytes);
    std.debug.assert(status_page.max_recent == @typeInfo(@FieldType(protocol_reply.Current, "recent")).array.len);
}

test "chat info inspection takes Session facts from Current and detects changes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "current", .{ .read = true });
    defer file.close(io);
    const listed = try tmp.dir.createFile(io, "actions", .{ .read = true });
    defer listed.close(io);
    const report = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_report\",\"delta\":\"full\",\"since\":null,\"profile\":\"current\",\"archive_state\":\"active\",\"session\":{\"reference\":\"k7m2qx\",\"parent\":null,\"workspace\":\"/home/d/w\",\"connection\":\"openai\",\"model\":\"gpt-6.1-sol\",\"revision\":\"3\",\"tools\":[\"bash\",\"find_tools\",\"lookup\",\"none\"],\"loaded_tools\":[\"find_tools\",\"none\"],\"app_tools\":[],\"permission_mode\":\"ask\",\"instructions\":{\"type\":\"text\",\"bytes\":\"0\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"},\"output_schema\":null,\"reasoning_effort\":\"high\",\"reasoning_effort_override\":\"high\",\"compaction_trigger\":\"1000\",\"context_estimate\":\"310\",\"output_reservation\":\"0\",\"compaction_trigger_override\":null,\"output_reservation_override\":null,\"label\":\"lane four\",\"created_at\":\"1\"},\"pending_messages\":\"0\",\"work\":{\"state\":{\"kind\":\"finished\",\"since\":\"1\"},\"turn\":null,\"operation\":null,\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null},\"latest_outcome\":null},\"peers\":{\"from_person_at\":null},\"first_message\":null,\"selected_message\":\"m1\",\"recent_messages\":[{\"turn\":\"1\",\"message\":\"m1\",\"outcome\":\"completed\"}],\"actions\":{\"count\":\"0\",\"unresolved\":[],\"resolved\":[]},\"rejected_calls\":{\"count\":\"0\",\"items\":[]},\"actionable_permissions\":[],\"background_actions\":[],\"execution\":{\"status\":\"partial\",\"dispatch_fenced\":false,\"custody_occupied\":\"0\",\"scratch_used_bytes\":\"0\",\"unavailable\":[\"structured_output\"]}}";
    try file.writePositionalAll(io, report, 0);
    var reply = try protocol_reply.CurrentReply.decode(io, file, "k7m2qx", .{ .report = .{ .bytes = report.len } });
    const taken = try std.testing.allocator.create([2]status_page.Session);
    defer std.testing.allocator.destroy(taken);
    taken[0].archive_state = .active;
    taken[1].archive_state = .active;
    try std.testing.expect(try sessionStatus(io, &reply.current, file, &taken[0], null, listed));
    try std.testing.expectEqualStrings("bash find_tools lookup none", taken[0].tools.names.slice());
    try std.testing.expectEqualStrings("find_tools none", taken[0].loaded_tools.names.slice());
    try std.testing.expectEqualStrings("lane four", taken[0].label.slice());
    try std.testing.expectEqualStrings("/home/d/w", taken[0].workspace.slice());
    try std.testing.expectEqualStrings("gpt-6.1-sol", taken[0].model.slice());
    try std.testing.expectEqual(@as(?model_capability.ReasoningEffort, .high), taken[0].effort);
    try std.testing.expect(taken[0].effort_override and taken[0].permission == .ask);
    try std.testing.expectEqual(@as(?u64, 310), taken[0].context_estimate);
    try std.testing.expectEqual(@as(?u64, 1000), taken[0].compaction_trigger);
    try std.testing.expectEqual(@as(u64, 0), try listed.length(io));
    try listed.writePositionalAll(io, "kept", 0);
    try std.testing.expect(!try sessionStatus(io, &reply.current, file, &taken[1], &taken[0], listed));
    try std.testing.expectEqual(@as(u64, 4), try listed.length(io));
    taken[0].loaded_tools = try .of(&.{"find_tools"});
    try std.testing.expect(try sessionStatus(io, &reply.current, file, &taken[1], &taken[0], listed));
    taken[0].loaded_tools = taken[1].loaded_tools;
    taken[0].work.recent_count = 0;
    try std.testing.expect(try sessionStatus(io, &reply.current, file, &taken[1], &taken[0], listed));
    try std.testing.expectEqual(@as(u64, 0), try listed.length(io));
    taken[0].work.recent_count = 1;
    reply.current.archive_state = .archived;
    try std.testing.expect(try sessionStatus(io, &reply.current, file, &taken[1], &taken[0], listed));
    try std.testing.expectEqual(protocol.SessionArchiveState.archived, taken[1].archive_state);
}

fn writeSafeTextTo(out: *std.Io.Writer, value: []const u8) !void {
    var text: TerminalText = .{ .mode = .line };
    try text.feed(out, value);
    try text.finish(out);
}

fn writeSafeField(io: std.Io, label: []const u8, value: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, label);
    try writeSafeText(io, value);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}

fn writeSafeText(io: std.Io, value: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    try writeSafeTextTo(&writer.interface, value);
    try writer.flush();
}

fn resumeSession(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const reference = parsed.positional orelse parsed.get("session").?;
    try requireInteractiveTerminal(init, "to resume a Session");
    var fallback: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const destination = try selectedStore(init, parsed.get("store"), &fallback);
    _ = try preflightExistingOverview(init.io, destination);
    return openExistingOverview(init, destination, reference[0..protocol.session_id_bytes].*, .{ .store = parsed.get("store") }, null);
}

fn preflightExistingOverview(io: std.Io, destination: []const u8) !platform.Paths {
    return platform.resolveClientPaths(io, destination);
}

fn existingOverviewBinding(init: std.process.Init, destination: []const u8, selectors: new_session_selection.Intent, facts: *const protocol_reply.HostInfoFacts) ?new_session_selection.Binding {
    const snapshot: new_session_selection.Snapshot = .{
        .intent = selectors,
        .defaults = if (selectors.needsPreferences()) preferences.load(init.environ_map.get("HOME") orelse return null) catch return null else .{},
    };
    const readiness = overviewProviderReady(init, destination);
    return snapshot.choose(facts.store.slice(), .unprompted, .init(readiness, &facts.capabilities.connections)) catch return null;
}

fn openExistingOverview(init: std.process.Init, destination: []const u8, open: ?overview_view.Reference, selectors: new_session_selection.Intent, restoration: ?*const @import("relaunch_handoff.zig").Payload) !void {
    const facts = try startHostRequest(init, .{ .dir = destination }, true, .{});
    if (open) |reference| confirmSessionConfigured(init, .{ .io = init.io }, destination, &reference) catch |err| {
        if (err == error.SessionNotConfigured) stderr.diagnostic("rui: configure this Session before entering it\n", .{});
        return Overview.printFailure(err, destination, reference, null);
    };
    var cwd = try std.Io.Dir.cwd().openDir(init.io, ".", .{});
    defer cwd.close(init.io);
    const workspace_buffer = try init.gpa.create([protocol.max_workspace_bytes]u8);
    defer init.gpa.destroy(workspace_buffer);
    const workspace = workspace_buffer[0..try cwd.realPath(init.io, workspace_buffer)];
    const home = init.environ_map.get("HOME");
    const binding = existingOverviewBinding(init, destination, selectors, &facts);
    return openOverview(init, .{
        .store = destination,
        .workspace = workspace,
        .home = home orelse "",
        .directory = undefined,
        .default = Overview.Options.chatDefault(binding),
        .open = open,
        .selectors = selectors,
        .restoration = restoration,
    });
}

pub fn sessionConfigure(init: std.process.Init, read: client.ReadContext, destination: []const u8, reference: []const u8, attempt: session_reads.ConfigureAttempt) !configure_outcome.Completion {
    var completion: configure_outcome.Completion = .{};
    switch (attempt) {
        .edit => |edit| {
            var tools_buffer: InfoTools = undefined;
            const input = try infoConfiguration(destination, reference, &edit, &tools_buffer);
            try configureInteractive(init, read.requests(), input, &completion);
            return completion;
        },
        .slash => |line| {
            sessionCommandWithOutcome(init, read, destination, reference, line, &completion) catch |err| {
                if (err == error.CanonicalStoreFailure) return err;
                return completion;
            };
            return completion;
        },
    }
}

fn configureInteractive(init: std.process.Init, requester: client.Requests, input: configure_input.ConfigureInput, observed: ?*configure_outcome.Completion) !void {
    const parsed: cli_args.Parsed = .{ .definition = cli_args.live_configure };
    const live: LiveAddress = .{ .store = input.store, .session = input.session.named };
    var step: ?client.Step = .store;
    _ = configureCaptured(init, requester, &parsed, live, input, &step, if (observed) |completion| &completion.outcome else null) catch |err| {
        if (err == error.CanonicalStoreFailure) return err;
        stderr.diagnostic("rui: configure: {s}; check saved requests before retrying\n", .{@tagName(caller_error.of(err))});
        return;
    };
}

const InfoTools = struct {
    allowed: [protocol.max_tools][]const u8,
    loaded: [protocol.max_tools][]const u8,

    fn names(buffer: *[protocol.max_tools][]const u8, field: *const protocol.ToolsField) []const []const u8 {
        var iterator = field.iterator();
        var count: usize = 0;
        while (iterator.next()) |name| {
            buffer[count] = name;
            count += 1;
        }
        return buffer[0..count];
    }
};

fn infoConfiguration(store: []const u8, session: []const u8, edit: *const ChatInfo.Edit, tools_buffer: *InfoTools) !configure_input.ConfigureInput {
    var input: configure_input.ConfigureInput = .{ .store = store, .session = .{ .named = session } };
    switch (edit.*) {
        .effort => |effort| input.reasoning_effort = .{ .present = true, .value = if (effort) |level| @tagName(level) else null },
        .permission => |permission| input.permission_mode = .{ .present = true, .value = @tagName(permission) },
        .tools => |*tools| {
            input.tools = .{ .names = InfoTools.names(&tools_buffer.allowed, &tools.allowed) };
            input.loaded_tools = .{ .names = InfoTools.names(&tools_buffer.loaded, &tools.loaded) };
        },
        .model => |model| {
            try admitModel(model);
            input.model = .{ .present = true, .value = model };
        },
        .label => |label| input.label = try labelArgument(label),
    }
    return input;
}

fn sessionCommand(init: std.process.Init, read: client.ReadContext, destination: []const u8, reference: []const u8, input_buffer: []u8) !void {
    return sessionCommandWithOutcome(init, read, destination, reference, input_buffer, null);
}

fn sessionCommandWithOutcome(init: std.process.Init, read: client.ReadContext, destination: []const u8, reference: []const u8, input_buffer: []u8, observed: ?*configure_outcome.Completion) !void {
    const requests_context = read.requests();
    const command = switch (slash_commands.parse(input_buffer)) {
        .command => |command| command,
        .unknown, .misused => return error.UnknownArgument,
    };
    const argument = input_buffer[@intFromPtr(command.argument.ptr) - @intFromPtr(input_buffer.ptr) ..][0..command.argument.len];
    const live: LiveAddress = .{ .store = destination, .session = reference };
    switch (command.name) {
        .setup => {
            const setup_usage = "Usage: /setup [--store PATH] [--connection chatgpt] [--model ID | --clear-model] [--notifications on|off] [--reasoning-effort LEVEL|default]; no changes saved. See rui session configure --help for model IDs.\n";
            var setup_args: [setup_capacity][]const u8 = undefined;
            const count = interactiveTokens(argument, &setup_args) catch
                return std.Io.File.stdout().writeStreamingAll(init.io, setup_usage);
            var nothing = std.heap.FixedBufferAllocator.init(&.{});
            const reader: SetupReader = if (reference.len == 0) .overview else .conversation;
            const unchanged = if (reader == .conversation) "; active Session unchanged" else "";
            var problem: cli_args.Refusal = undefined;
            const parsed = cli_args.live_setup.parse(setup_args[0..count], nothing.allocator(), &problem) catch {
                reportParseProblem(problem, null, "/setup", unchanged);
                return;
            };
            if (parsed.help) return std.Io.File.stdout().writeStreamingAll(init.io, setup_usage);
            setup(init, &parsed, reader) catch |err| {
                if (err != error.InvalidModel) stderr.diagnostic("rui: /setup: {s}\n", .{@tagName(caller_error.of(preferenceFailure(err)))});
            };
        },
        .result => {
            const saved = protocol_reply.MessageAddress.init(destination, reference, command.argument) catch |err| {
                stderr.diagnostic("rui: result key: {s}\n", .{@tagName(caller_error.of(err))});
                return;
            };
            showResult(init, requests_context, &saved) catch |err| {
                if (err == error.CanonicalStoreFailure) return err;
                stderr.diagnostic("rui: result: {s}\n", .{@tagName(caller_error.of(err))});
            };
        },
        .@"reload-skills" => try configureInteractive(init, requests_context, .{
            .store = destination,
            .session = .{ .named = reference },
            .reload_skills = true,
        }, observed),
        .@"reload-tools" => try reloadToolsNotice(init, requests_context, destination),
        .effort, .rename => {
            const typed_usage = liveUsage(command.name);
            var arguments: [live_capacity][]const u8 = undefined;
            const spelled = liveArguments(command.name, argument, &arguments) catch
                return std.Io.File.stdout().writeStreamingAll(init.io, typed_usage);
            _ = try liveConfigure(init, requests_context, live, spelled, typed_usage, observed);
        },
        else => return error.UnknownArgument,
    }
}

fn liveArguments(name: slash_commands.Name, argument: []u8, arguments: *[live_capacity][]const u8) ![]const []const u8 {
    switch (name) {
        .effort => {
            arguments[0] = "--reasoning-effort";
            return arguments[0 .. 1 + try interactiveTokens(argument, arguments[1..])];
        },
        .rename => {
            arguments[0..2].* = .{ "--label", try interactiveText(argument) };
            return arguments[0..2];
        },
        else => unreachable,
    }
}

fn liveUsage(name: slash_commands.Name) []const u8 {
    return switch (name) {
        inline .effort, .rename => |short| "Rui: Usage: " ++ comptime slash_commands.usage.get(short) ++ "\n",
        else => unreachable,
    };
}

const ReloadFixture = struct {
    const wire = @import("testing/fake_host.zig");
    const End = enum { complete, invalid, canonical, timeout, late, expired_read };
    const Row = struct { server: []const u8, outcome: []const u8, tools: ?u64 = null, left_out: ?u64 = null };
    const Scenario = struct {
        instance: []const u8,
        asked: std.json.Value,
        first: std.json.Value,
        later: std.json.Value,
        complete: []const Row,
        partial: []const Row,
    };

    asked: []const u8,
    first: []const u8,
    later: []const u8,
    expected: []const Row,
    end: End,
    polls: usize = 0,
    elapsed: *Clock,
    const Clock = std.atomic.Value(u64);
    threadlocal var elapsed_ns: Clock = .init(0);

    fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .awake) return std.Io.Timestamp.now(std.testing.io, clock);
        return .fromNanoseconds(elapsed_ns.load(.acquire));
    }

    fn advance(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        _ = elapsed_ns.fetchAdd(@intCast(timeout.duration.raw.nanoseconds), .acq_rel);
    }

    pub fn answer(self: *ReloadFixture, fd: std.posix.fd_t) !void {
        var buffer: [8192]u8 = undefined;
        const request = try wire.readRequest(fd, &buffer) orelse return;
        if (request.is("/v1/control/tools-reload")) return wire.respond(fd, "200 OK", "application/json", "", self.asked);
        if (!request.is("/v1/tools-status")) return error.InvalidResponse;
        self.polls += 1;
        if (self.polls == 1) return wire.respond(fd, "200 OK", "application/json", "", self.first);
        switch (self.end) {
            .complete => {},
            .invalid => return wire.respond(fd, "200 OK", "application/json", "", "{}"),
            .canonical => return wire.respond(fd, "500 Internal Server Error", "application/json", "", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"canonical_store_failure\"}"),
            .timeout => if (self.polls == 2) {
                self.elapsed.store(59_900 * std.time.ns_per_ms, .release);
                return wire.respond(fd, "503 Service Unavailable", "application/json", "", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"code\":\"ordinary_capacity_exhausted\"}");
            },
            .late => self.elapsed.store(61 * std.time.ns_per_s, .release),
            .expired_read => {
                self.elapsed.store(60 * std.time.ns_per_s, .release);
                return;
            },
        }
        wire.respond(fd, "200 OK", "application/json", "", self.later);
    }

    fn cli(init: std.process.Init, _: client.ReadContext, store: []const u8, _: []const u8, _: []u8) !void {
        return reloadTools(init.io, init.gpa, store, null);
    }

    const Observer = enum {
        json,
        notice,

        pub fn run(observer: Observer, fixture: *ReloadFixture, dir: std.Io.Dir, store: []const u8) !void {
            const old_status = exit_status;
            defer exit_status = old_status;
            exit_status = .done;
            var table = std.testing.io.vtable.*;
            table.now = now;
            table.sleep = advance;
            var io = std.testing.io;
            io.vtable = &table;
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var env = std.process.Environ.Map.init(std.testing.allocator);
            defer env.deinit();
            const argv = [_][*:0]const u8{"rui"};
            const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &env, .preopens = .empty };
            const page = try dir.createFile(io, "page", .{ .read = true });
            defer page.close(io);
            var origin: client.FailureOrigin = .local;
            var line = "/reload-tools".*;
            const command: session_reads.CommandRun = .{ .command = if (observer == .json) cli else sessionCommand, .init = init, .requests = .{ .io = io, .origin = &origin }, .store = store, .session = "k7m2qx", .line = &line };
            const result = command.into(page);
            var bytes: [4096]u8 = undefined;
            const printed = bytes[0..try page.readPositionalAll(io, &bytes, 0)];
            errdefer std.debug.print("\n{s} {s}: {s}\n", .{ @tagName(observer), @tagName(fixture.end), printed });
            if (observer == .notice) {
                if (fixture.end == .canonical) {
                    try std.testing.expectError(error.CanonicalStoreFailure, result.outcome);
                    try std.testing.expectEqual(0, printed.len);
                    return;
                }
                try result.outcome;
                for ([_][]const u8{ "beta unresolved", "alpha 7 (3 left out)", "gamma failed", "11 retained", "2 left out" }) |words|
                    try std.testing.expect(std.mem.indexOf(u8, printed, words) != null);
                try std.testing.expect(std.mem.indexOf(u8, printed, if (fixture.end == .invalid) "status" else "60 seconds [wait_timed_out]") != null);
                return;
            }
            switch (fixture.end) {
                .complete => try result.outcome,
                .invalid => try std.testing.expectError(error.InvalidResponse, result.outcome),
                .canonical => try std.testing.expectError(error.CanonicalStoreFailure, result.outcome),
                .timeout, .late, .expired_read => {
                    try std.testing.expectError(error.CallerFailure, result.outcome);
                    try std.testing.expectEqual(caller_exit.Status.later, exit_status);
                    try std.testing.expect(std.mem.indexOf(u8, printed, "[wait_timed_out]") != null);
                },
            }
            const Reply = struct { version: []const u8, type: []const u8, servers: []const Row };
            const json = try std.json.parseFromSliceLeaky(Reply, arena.allocator(), std.mem.sliceTo(printed, '\n'), .{});
            try std.testing.expectEqualStrings("mcp_reload", json.type);
            try std.testing.expectEqualDeep(fixture.expected, json.servers);
        }
    };

    fn check(end: End, observer: Observer) !void {
        elapsed_ns.store(0, .release);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const scenario = try std.json.parseFromSliceLeaky(Scenario, gpa, @embedFile("testing/fixtures/mcp-reload.json"), .{});
        var fixture: ReloadFixture = .{
            .end = end,
            .elapsed = &elapsed_ns,
            .asked = try std.json.Stringify.valueAlloc(gpa, .{ .version = protocol.wire_version, .instance = scenario.instance, .type = "tools_reload_reply", .asked = scenario.asked }, .{}),
            .first = try std.json.Stringify.valueAlloc(gpa, .{ .version = protocol.wire_version, .instance = scenario.instance, .type = "tools_status", .servers = scenario.first }, .{}),
            .later = try std.json.Stringify.valueAlloc(gpa, .{ .version = protocol.wire_version, .instance = scenario.instance, .type = "tools_status", .servers = scenario.later }, .{}),
            .expected = if (end == .complete) scenario.complete else scenario.partial,
        };
        try wire.withHost(&fixture, observer);
        if (end == .timeout) {
            try std.testing.expectEqual(2, fixture.polls);
            try std.testing.expectEqual(60 * std.time.ns_per_s, elapsed_ns.load(.acquire));
        }
    }
};

test "MCP reload JSON preserves the first finished listing and both counts in ask order" {
    try ReloadFixture.check(.complete, .json);
}

test "MCP reload JSON reports completed and unresolved servers on a bad poll" {
    try ReloadFixture.check(.invalid, .json);
}

test "MCP reload JSON reports completed and unresolved servers on timeout after a busy poll" {
    try ReloadFixture.check(.timeout, .json);
}

test "MCP reload ignores a completion past the deadline and keeps earlier outcomes" {
    try ReloadFixture.check(.late, .json);
}

test "MCP reload treats a status read ending without a byte at the deadline as a timeout" {
    try ReloadFixture.check(.expired_read, .json);
}

test "MCP reload preserves the canonical Store failure after writing partial results" {
    try ReloadFixture.check(.canonical, .json);
}

test "/reload-tools propagates a canonical Store failure instead of opening a page" {
    try ReloadFixture.check(.canonical, .notice);
}

test "/reload-tools displays completed and unresolved servers when the status read fails" {
    try ReloadFixture.check(.invalid, .notice);
}

test "/reload-tools displays completed and unresolved servers on timeout" {
    try ReloadFixture.check(.timeout, .notice);
}

test "/reload-tools writes one notice line naming each server's count or failure, or that none is configured" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeToolsNotice(&writer, &.{}, .landed);
    try std.testing.expectEqualStrings("No MCP servers to reload\n", writer.buffered());

    writer = std.Io.Writer.fixed(&buffer);
    try writeToolsNotice(&writer, &.{
        .{ .server = try .from("docs"), .listing = .{ .landed = .{ .outcome = .listed, .tools = 12, .left_out = 0 } } },
        .{ .server = try .from("notes"), .listing = .{ .landed = .{ .outcome = .failed, .tools = 0, .left_out = 0 } } },
    }, .landed);
    try std.testing.expectEqualStrings("Tools reloaded: docs 12, notes failed\n", writer.buffered());
}

test "/reload-tools with no asked server lands at once, with no status poll" {
    var asked: client.ToolsAsked = .{};
    try std.testing.expect(awaitToolLists(.{ .io = std.testing.io }, std.testing.allocator, "/nonexistent/store", &asked) == .landed);
    try std.testing.expectEqual(@as(usize, 0), asked.items.len);
}

test "/effort and /rename decode to typed configuration arguments" {
    const cases = [_]struct { text: []const u8, option: []const u8, value: []const u8 }{
        .{ .text = "/rename \"lane four\"", .option = "label", .value = "lane four" },
        .{ .text = "/rename lane four", .option = "label", .value = "lane four" },
        .{ .text = "/rename lane --reload-skills", .option = "label", .value = "lane --reload-skills" },
        .{ .text = "/effort high", .option = "reasoning-effort", .value = "high" },
        .{ .text = "/effort \"high\"", .option = "reasoning-effort", .value = "high" },
    };
    inline for (cases) |case| {
        var line: [64]u8 = undefined;
        @memcpy(line[0..case.text.len], case.text);
        const command = slash_commands.parse(line[0..case.text.len]).command;
        const argument = line[case.text.len - command.argument.len .. case.text.len];
        var arguments: [live_capacity][]const u8 = undefined;
        var nothing = std.heap.FixedBufferAllocator.init(&.{});
        var problem: cli_args.Refusal = undefined;
        const parsed = try cli_args.live_configure.parse(try liveArguments(command.name, argument, &arguments), nothing.allocator(), &problem);
        try std.testing.expectEqualStrings(case.value, parsed.getNamed(case.option).?);
    }
    for ([_][]const u8{ "/effort \"high", "/rename \"lane" }) |text| {
        var line: [64]u8 = undefined;
        @memcpy(line[0..text.len], text);
        const command = slash_commands.parse(line[0..text.len]).command;
        var arguments: [live_capacity][]const u8 = undefined;
        try std.testing.expectError(error.InvalidInteractiveArguments, liveArguments(command.name, line[text.len - command.argument.len .. text.len], &arguments));
        try std.testing.expect(std.mem.indexOf(u8, liveUsage(command.name), text[0..7]) != null);
    }
}

test "/effort refuses a reload or invalid level with only the typed usage" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    const page = try tmp.dir.createFile(io, "page", .{ .read = true });
    defer page.close(io);
    var token: client.Cancellation = .{};
    var origin: client.FailureOrigin = .local;
    for ([_][]const u8{ "/effort low --reload-skills", "/effort \"\"", "/effort too-high" }) |text| {
        var line: [64]u8 = undefined;
        @memcpy(line[0..text.len], text);
        var completion: configure_outcome.Completion = .{};
        const command: session_reads.CommandRun = .{
            .command = sessionCommand,
            .configure = sessionConfigure,
            .slash = true,
            .completion = &completion,
            .init = init,
            .requests = .{ .io = io, .cancellation = &token, .origin = &origin },
            .store = home,
            .session = "k7m2qx",
            .line = line[0..text.len],
        };
        try command.into(page).outcome;
        var bytes: [4096]u8 = undefined;
        const printed = bytes[0..try page.readPositionalAll(io, &bytes, 0)];
        try std.testing.expectEqualStrings("Rui: Usage: /effort LEVEL\n", printed);
        try std.testing.expect(completion.outcome == .not_sent);
        try std.testing.expect(completion.default_effort == .keep);
    }
}

test "a conversation's /setup says it left the active Session alone, and the overview's, which has none, does not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    const page = try tmp.dir.createFile(io, "page", .{ .read = true });
    defer page.close(io);
    var token: client.Cancellation = .{};
    var origin: client.FailureOrigin = .local;
    for ([_][]const u8{ "k7m2qx", "" }, [_][]const u8{ "Saved defaults for future Sessions. Active Session unchanged.\n", "Saved defaults for future Sessions.\n" }) |session, said| {
        var line = "/setup --notifications off".*;
        const command: session_reads.CommandRun = .{ .command = sessionCommand, .init = init, .requests = .{ .io = io, .cancellation = &token, .origin = &origin }, .store = home, .session = session, .line = &line };
        try command.into(page).outcome;
        var bytes: [4096]u8 = undefined;
        const printed = bytes[0..try page.readPositionalAll(io, &bytes, 0)];
        errdefer std.debug.print("session={s} printed={s}\n", .{ session, printed });
        try std.testing.expect(std.mem.startsWith(u8, printed, said));
    }
}

test "the CLI refuses a line the table does not admit, which the frontend never queues" {
    for ([_][]const u8{ "/nope", "/status now", "/rename", "/copy all" }) |text| {
        var line: [16]u8 = undefined;
        @memcpy(line[0..text.len], text);
        try std.testing.expectError(error.UnknownArgument, sessionCommand(undefined, undefined, "", "", line[0..text.len]));
    }
}

const live_stdin_notice = "Rui: Terminal stdin belongs to this Session. Set instructions separately with rui session configure --instructions -; redirect schema input from a file.\n";

fn liveConfigure(init: std.process.Init, requests_context: client.Requests, live: LiveAddress, arguments: []const []const u8, typed_usage: []const u8, observed: ?*configure_outcome.Completion) !bool {
    var nothing = std.heap.FixedBufferAllocator.init(&.{});
    var problem: cli_args.Refusal = undefined;
    const parsed = cli_args.live_configure.parse(arguments, nothing.allocator(), &problem) catch {
        try std.Io.File.stdout().writeStreamingAll(init.io, typed_usage);
        return false;
    };
    if (parsed.help or parsed.seen == 0) {
        try std.Io.File.stdout().writeStreamingAll(init.io, typed_usage);
        return false;
    }
    inline for ([_][]const u8{ "instructions", "output-schema" }) |content| if (std.mem.eql(u8, parsed.get(content) orelse "", "-")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, live_stdin_notice);
        return false;
    };
    if (observed) |completion| if (parsed.get("reasoning-effort")) |text| {
        completion.default_effort = @import("preference_document.zig").EffortEdit.fromText(text).?;
    };
    return configure(init, requests_context, &parsed, live, false, if (observed) |completion| &completion.outcome else null) catch |err| {
        if (err == error.InvalidModel or err == error.InvalidLabel) return false;
        stderr.diagnostic("rui: configure: {s}; check saved requests before retrying\n", .{@tagName(caller_error.of(err))});
        if (err == error.CanonicalStoreFailure) return err;
        return false;
    };
}

test "a live Session refuses a stdin schema or stdin instructions and applies nothing else in that line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    const page = try tmp.dir.createFile(io, "page", .{ .read = true });
    defer page.close(io);
    var token: client.Cancellation = .{};
    var origin: client.FailureOrigin = .local;
    const context: client.Requests = .{ .io = io, .cancellation = &token, .failure_origin = &origin };
    const live: LiveAddress = .{ .store = home, .session = "k7m2qx" };
    for ([_][]const []const u8{
        &.{ "--instructions", "-" },
        &.{ "--output-schema", "-" },
        &.{ "--reasoning-effort", "high", "--output-schema", "-" },
        &.{ "--output-schema", "-", "--label", "Map the parser" },
    }) |arguments| {
        try page.setLength(io, 0);
        try io.vtable.fileSeekTo(io.userdata, page, 0);
        const saved = std.c.fcntl(1, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 0));
        try std.testing.expect(saved >= 0);
        defer _ = std.c.close(saved);
        try std.testing.expect(std.c.dup2(page.handle, 1) >= 0);
        const accepted = liveConfigure(init, context, live, arguments, "Usage: /configure\n", null);
        try std.testing.expect(std.c.dup2(saved, 1) >= 0);
        errdefer std.debug.print("arguments={s}\n", .{arguments[0]});
        try std.testing.expect(!try accepted);
        var bytes: [512]u8 = undefined;
        const printed = bytes[0..try page.readPositionalAll(io, &bytes, 0)];
        try std.testing.expectEqualStrings(live_stdin_notice, printed);
    }
}

const setup_capacity = cli_args.live_setup.tokenCapacity();
const live_capacity = 1 + cli_args.live_configure.tokenCapacity();

test "/setup takes every option in one line" {
    var line = "--store /path/to/store --connection codex --model gpt-6-luna --notifications off --reasoning-effort high".*;
    var tokens: [setup_capacity][]const u8 = undefined;
    const count = try interactiveTokens(&line, &tokens);
    try std.testing.expectEqual(@as(usize, 10), count);
    var nothing = std.heap.FixedBufferAllocator.init(&.{});
    var problem: cli_args.Refusal = undefined;
    const parsed = try cli_args.live_setup.parse(tokens[0..count], nothing.allocator(), &problem);
    try std.testing.expectEqualStrings("high", parsed.get("reasoning-effort").?);
    try std.testing.expectEqualStrings("/path/to/store", parsed.get("store").?);
}

fn interactiveTokens(input: []u8, tokens: [][]const u8) !usize {
    return decodeInteractive(input, tokens, true);
}

fn interactiveText(input: []u8) ![]const u8 {
    var text: [1][]const u8 = .{""};
    _ = try decodeInteractive(input, &text, false);
    return text[0];
}

fn decodeInteractive(input: []u8, tokens: [][]const u8, split: bool) !usize {
    var read: usize = 0;
    var write: usize = 0;
    var count: usize = 0;
    while (read < input.len) {
        while (read < input.len and input[read] == ' ') : (read += 1) {}
        if (read == input.len) break;
        if (count == tokens.len) return error.TooManyInteractiveArguments;
        const start = write;
        var quoted = false;
        while (read < input.len) {
            const byte = input[read];
            if (split and !quoted and byte == ' ') break;
            if (byte == '"') {
                quoted = !quoted;
                read += 1;
                continue;
            }
            if (byte == '\\' and read + 1 < input.len and
                (input[read + 1] == '"' or input[read + 1] == '\\' or input[read + 1] == ' ')) read += 1;
            if (input[read] < 0x20 or input[read] == 0x7f) return error.InvalidInteractiveArguments;
            input[write] = input[read];
            write += 1;
            read += 1;
        }
        if (quoted) return error.InvalidInteractiveArguments;
        tokens[count] = input[start..write];
        count += 1;
    }
    return count;
}

pub fn sessionRequests(init: std.process.Init, read: client.ReadContext, store: []const u8, session_ref: []const u8, out: *std.Io.Writer, picks: *session_reads.SavedRequests) anyerror!void {
    const requester = read.requests();
    const canonical = try client.resolveClientPaths(init.io, store);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = try requestDirectory(init, &path);
    try out.writeAll("Rui: Local recovery handles (not Host work status):\n");
    var dir = std.Io.Dir.cwd().openDir(init.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(init.io);
    try request_record.privateDirectory((try dir.stat(init.io)).permissions.toMode());
    var iterator = dir.iterate();
    while (try iterator.next(init.io)) |entry| {
        try requester.check();
        const handle = request_record.listed(entry.kind == .file, entry.name) orelse continue;
        const saved = savedRequest(init, handle) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        switch (request_record.Belonging.of(.{ .store = saved.store.slice(), .kind = saved.kind, .session = saved.session.slice() }, canonical.store_identity.slice(), session_ref)) {
            .other => continue,
            .this_session => {},
            .once_host_names_it => {
                var reply: client.ObservationBuffer = .{};
                const observed = try checkedObservation(init.io, requester.observeCommand(.{ .selected = store }, saved.key.slice(), null, &reply, null, null) catch |err| return readTransportFailure(init.io, store, err), saved.key.slice());
                if (!request_record.named(saved.kind, .{ .accepted = observed.status == .accepted, .kind = observed.kind, .target = observed.target }, session_ref)) continue;
            },
        }
        try out.writeAll("  ");
        try writeSafeTextTo(out, handle);
        try out.writeAll(" (");
        try writeSafeTextTo(out, @tagName(saved.kind));
        try out.writeAll(")\n");
        if (saved.kind != .message) continue;
        const saved_at = (try dir.statFile(init.io, entry.name, .{})).mtime;
        var clock: [5]u8 = undefined;
        picks.offer(saved_at, session_view.clock(@intCast(@max(@divFloor(saved_at.nanoseconds, std.time.ns_per_s), 0)), &clock), handle);
    }
}

test "local recovery enumeration observes cancellation before skipping invalid records" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store_directory = try tmp.dir.createDirPathOpen(io, "store", .{ .permissions = .fromMode(0o700) });
    defer store_directory.close(io);
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var directory = try tmp.dir.createDirPathOpen(io, ".config/rui/requests", .{ .permissions = .fromMode(0o700) });
    defer directory.close(io);
    const file = try directory.createFile(io, "invalid.json", .{ .permissions = .fromMode(0o600) });
    file.close(io);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    var store_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buffer, "{s}/store", .{home});
    var token: client.Cancellation = .{};
    var origin: client.FailureOrigin = .local;
    const requester: client.ReadContext = .{ .io = io, .cancellation = &token, .origin = &origin };
    var buffer: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var picks: session_reads.SavedRequests = .{};
    try sessionRequests(init, requester, store, "original/session", &out, &picks);
    token.requestStop();
    try std.testing.expectError(error.Cancelled, sessionRequests(init, requester, store, "original/session", &out, &picks));
}

fn stopSession(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    if (parsed.has("all")) return stopAllSessions(init, parsed);
    const session = parsed.get("session").?;
    if (session.len == 0) return usage();
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try sendSessionStop(init, parsed, .{ .store = store, .session = session }, try captureTarget(init, parsed, &directory_buffer));
}

fn archiveSession(init: std.process.Init, parsed: *const cli_args.Parsed, archived: bool) !void {
    const session = parsed.get("session").?;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try client.captureSessionArchive(init.io, .{ .store = store, .session = session, .archived = archived }, target);
    try sendCapturedMutation(.{ .io = init.io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn pinSession(init: std.process.Init, parsed: *const cli_args.Parsed, pinned: bool) !void {
    const session = parsed.get("session").?;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try client.captureSessionPin(init.io, .{ .store = store, .session = session, .pinned = pinned }, target);
    try sendCapturedMutation(.{ .io = init.io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn sendSessionStop(init: std.process.Init, parsed: *const cli_args.Parsed, input: client.SessionStopInput, target: client.CaptureTarget) !void {
    var captured = try client.captureSessionStop(init.io, input, target);
    try sendCapturedMutation(.{ .io = init.io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn stopAllSessions(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target: client.CaptureTarget = .{ .generated = try requestDirectory(init, &directory_buffer) };
    var traversal = protocol_reply.SessionTraversal.init(null);
    var asked: usize = 0;
    var failed: usize = 0;
    var damaged: usize = 0;

    while (true) {
        const page = readSessionPage(init, store, .active, traversal.cursor) catch |err| {
            if (asked != 0) stderr.diagnostic("rui: the Session listing failed after {d} stops ({s}); Sessions it had not listed yet were not stopped.\n", .{ asked, @tagName(caller_error.of(err)) });
            return err;
        };
        var targets: [protocol.session_list_page_size][]const u8 = undefined;
        for (page.stopTargets(&targets)) |session| {
            asked += 1;
            stderr.diagnostic("rui: stopping {s}\n", .{session});
            sendSessionStop(init, parsed, .{ .store = store, .session = session }, target) catch |err| {
                if (err != error.CallerFailure) {
                    recordExit(caller_exit.knownError(err));
                    stderr.diagnostic("rui: stopping {s} failed ({s}).\n", .{ session, @tagName(caller_error.of(err)) });
                }
                failed += 1;
            };
        }
        damaged += page.omitted().len;
        for (page.omitted()) |*reference| stderr.diagnostic("rui: Session {s} is damaged, so it was not asked to stop. To stop it, run `rui session stop {s}`.\n", .{ reference.slice(), reference.slice() });
        if (!traversal.advance(&page)) break;
    }
    switch (StopAllEnd.of(.{ .asked = asked, .failed = failed, .damaged = damaged })) {
        .none_to_stop => stderr.diagnostic("rui: no Session in this Store has work to stop.\n", .{}),
        .stopped => {},
        .some_failed => {
            stderr.diagnostic("rui: {d} of {d} stops failed.\n", .{ failed, asked });
            return error.CallerFailure;
        },
        .some_damaged => return error.CallerFailure,
    }
}

const StopAllEnd = enum {
    none_to_stop,
    stopped,
    some_failed,
    some_damaged,

    const Counts = struct { asked: usize, failed: usize, damaged: usize };

    fn of(counts: Counts) StopAllEnd {
        if (counts.failed != 0) return .some_failed;
        if (counts.damaged != 0) return .some_damaged;
        return if (counts.asked == 0) .none_to_stop else .stopped;
    }
};

test "stopping every Session ends by how many stops were asked and failed and how many Sessions were damaged" {
    const Row = struct { asked: usize, failed: usize, damaged: usize = 0, want: StopAllEnd };
    for ([_]Row{
        .{ .asked = 0, .failed = 0, .want = .none_to_stop },
        .{ .asked = 1, .failed = 0, .want = .stopped },
        .{ .asked = 5, .failed = 0, .want = .stopped },
        .{ .asked = 1, .failed = 1, .want = .some_failed },
        .{ .asked = 5, .failed = 2, .want = .some_failed },
        .{ .asked = 5, .failed = 2, .damaged = 1, .want = .some_failed },
        .{ .asked = 5, .failed = 0, .damaged = 1, .want = .some_damaged },
        .{ .asked = 0, .failed = 0, .damaged = 1, .want = .some_damaged },
    }) |row| try std.testing.expectEqual(row.want, StopAllEnd.of(.{ .asked = row.asked, .failed = row.failed, .damaged = row.damaged }));
}

fn interruptModel(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const io = init.io;
    var input = client.ModelInterruptionInput{ .store = "", .session = parsed.get("session").?, .turn_id = (try parsed.number(u64, "turn")).?, .operation_id = (try parsed.number(u64, "operation")).? };
    if (input.session.len == 0) return usage();
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    input.store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try client.captureModelInterruption(io, input, target);
    try sendCapturedMutation(.{ .io = io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn sendCapturedMutation(sender: client.Requests, captured: *client.CapturedRecord, environment: client.Environment, reported: ?*?client.Step, presentation: MutationPresentation) !void {
    const io = sender.io;
    var unreported: ?client.Step = null;
    const step = reported orelse &unreported;
    const replay = captured.replay;
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = blk: {
        defer captured.close(io);
        try announceCapture(io, captured);
        break :blk try takeReply(step, sender.sendCaptured(captured, environment, &reply_buffer), captured);
    };
    try writeMutationReply(io, reply, presentation, replay);
}

const PublishTarget = struct {
    address: []const u8,
    store: []const u8,
    handle: []const u8,

    fn of(address: ?[]const u8, store: ?[]const u8, handle: ?[]const u8) error{InvalidRuiAddress}!PublishTarget {
        const target: PublishTarget = .{
            .address = address orelse return error.InvalidRuiAddress,
            .store = store orelse return error.InvalidRuiAddress,
            .handle = handle orelse return error.InvalidRuiAddress,
        };
        if (target.handle.len != 32) return error.InvalidRuiAddress;
        return target;
    }
};

test "an action publishes only with the address, Store and a whole sender handle the Host gave it" {
    const handle = "0123456789abcdef0123456789abcdef";
    const Row = struct { address: ?[]const u8, store: ?[]const u8, handle: ?[]const u8, ok: bool };
    for ([_]Row{
        .{ .address = "a", .store = "s", .handle = handle, .ok = true },
        .{ .address = null, .store = "s", .handle = handle, .ok = false },
        .{ .address = "a", .store = null, .handle = handle, .ok = false },
        .{ .address = "a", .store = "s", .handle = null, .ok = false },
        .{ .address = "a", .store = "s", .handle = handle[1..], .ok = false },
        .{ .address = "a", .store = "s", .handle = handle ++ "0", .ok = false },
        .{ .address = "a", .store = "s", .handle = "", .ok = false },
    }) |row| {
        const got = PublishTarget.of(row.address, row.store, row.handle);
        if (row.ok) {
            const target = try got;
            try std.testing.expectEqualStrings(row.address.?, target.address);
            try std.testing.expectEqualStrings(row.store.?, target.store);
            try std.testing.expectEqualStrings(row.handle.?, target.handle);
        } else try std.testing.expectError(error.InvalidRuiAddress, got);
    }
}

fn publishAction(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const target = try PublishTarget.of(init.environ_map.get("RUI_ADDRESS"), init.environ_map.get("RUI_STORE"), init.environ_map.get("RUI_SENDER_HANDLE"));
    const store = target.store;
    const handle = target.handle;
    try client.validatePeer(store, target.address);
    var bytes: [protocol.max_action_value_bytes + 1]u8 = undefined;
    var len: usize = 0;
    while (len < bytes.len) {
        const n = std.Io.File.stdin().readStreaming(init.io, &.{bytes[len..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        len += n;
    }
    if (len > protocol.max_action_value_bytes) {
        stderr.diagnostic("rui: action publish refused: too_large\n", .{});
        return error.CallerFailure;
    }
    if (!std.unicode.utf8ValidateSlice(bytes[0..len])) return error.InvalidUtf8;
    var reply_buffer: client.ReplyBuffer = .{};
    var output: JsonOutput = undefined;
    var sink: JsonOutput.Sink = .{ .writer = output.init(init.io, .stdout) };
    const reply = (client.Requests{ .io = init.io }).publishAction(store, handle, parsed.get("key").?, bytes[0..len], &sink, &reply_buffer) catch |err| return readTransportFailure(init.io, store, err);
    switch (reply) {
        .report => {
            try sink.writer.writeByte('\n');
            try output.finish();
        },
        .command => |failure| {
            try writeCommandReply(init.io, failure, .stderr, .publish);
            return error.HostInvocationFailed;
        },
    }
}

fn readAction(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var reply_buffer: client.ReplyBuffer = .{};
    var output: JsonOutput = undefined;
    var sink: JsonOutput.Sink = .{ .writer = output.init(init.io, .stdout) };
    const reply = (client.Requests{ .io = init.io }).readAction(selected, parsed.get("session").?, (try parsed.number(u64, "action")).?, (try parsed.number(u64, "offset")) orelse 0, (try parsed.number(u64, "after")) orelse 0, &sink, &reply_buffer) catch |err| return readTransportFailure(init.io, selected, err);
    switch (reply) {
        .report => {
            try sink.writer.writeByte('\n');
            try output.finish();
        },
        .command => |command_reply| {
            try writeCommandReply(init.io, command_reply, .stderr, .read);
            return error.HostInvocationFailed;
        },
    }
}

fn backgroundAction(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const input: client.ActionBackgroundInput = .{
        .store = try selectedStore(init, parsed.get("store"), &selected_buffer),
        .session = parsed.get("session").?,
        .action_id = (try parsed.number(u64, "action")).?,
    };
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try client.captureActionBackground(init.io, input, target);
    try sendCapturedMutation(.{ .io = init.io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn requestActionStop(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const input: client.ActionStopInput = .{
        .store = try selectedStore(init, parsed.get("store"), &selected_buffer),
        .session = parsed.get("session").?,
        .action_id = (try parsed.number(u64, "action")).?,
    };
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try client.captureActionStop(init.io, input, target);
    try sendCapturedMutation(.{ .io = init.io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn decideAction(init: std.process.Init, parsed: *const cli_args.Parsed, decision: @FieldType(client.PermissionDecisionInput, "decision")) !void {
    const io = init.io;
    var input = client.PermissionDecisionInput{
        .store = "",
        .session = parsed.get("session").?,
        .action_id = (try parsed.number(u64, "action")).?,
        .decision = decision,
    };
    if (input.session.len == 0) return usage();
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    input.store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = try captureTarget(init, parsed, &directory_buffer);
    var captured = try client.capturePermissionDecision(io, input, target);
    try sendCapturedMutation(.{ .io = io, .drop_reply = parsed.get("test-drop-reply") }, &captured, .{ .map = init.environ_map }, null, .json);
}

fn observe(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const io = init.io;
    const identity = try requestIdentity(init, parsed);
    const target = identity.key.slice();
    var reply_buffer: client.ObservationBuffer = .{};
    const reply = (client.Requests{ .io = io }).observeCommand(.{ .bound = &identity.paths }, target, null, &reply_buffer, null, null) catch |err| return readTransportFailureAt(io, &identity.paths, err);
    const observation = try checkedObservation(io, reply, target);
    try writeObservation(io, &observation, observationTime(io));
}

fn observationTime(io: std.Io) u64 {
    return @intCast(@max(0, @divFloor(std.Io.Clock.Timestamp.now(io, .real).raw.nanoseconds, std.time.ns_per_s)));
}

fn writeObservation(io: std.Io, observation: *const protocol_reply.CommandObservation, as_of: u64) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, .stdout);
    try writer.writeAll("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":");
    try std.json.Stringify.value(observation.key.slice(), .{}, writer);
    try writer.print(",\"as_of\":\"{d}\",\"observation\":", .{as_of});
    try observation.writeJson(writer);
    try writer.writeAll("}\n");
    try output.finish();
}

var wait_cancellation: client.Cancellation = .{};

const WaitInterrupt = struct {
    previous: [2]std.posix.Sigaction,
    const signals = .{ std.posix.SIG.INT, std.posix.SIG.TERM };

    fn init() WaitInterrupt {
        var blocked = std.posix.sigemptyset();
        inline for (signals) |signal| std.posix.sigaddset(&blocked, signal);
        var previous_mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, &previous_mask);
        defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);
        wait_cancellation.stopped.store(false, .release);
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = onWaitInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var scope: WaitInterrupt = undefined;
        inline for (signals, 0..) |signal, i| std.posix.sigaction(signal, &action, &scope.previous[i]);
        return scope;
    }

    fn deinit(scope: *WaitInterrupt) void {
        inline for (signals, 0..) |signal, i| std.posix.sigaction(signal, &scope.previous[i], null);
    }
};

fn onWaitInterrupt(_: std.posix.SIG) callconv(.c) void {
    wait_cancellation.requestStop();
}

fn waitRequest(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const identity = try requestIdentity(init, parsed);
    var interrupt = WaitInterrupt.init();
    defer interrupt.deinit();
    const result = @import("command_wait.zig").wait(init.io, &identity.paths, identity.key.slice(), (try parsed.number(u32, "timeout-seconds")) orelse @import("request_wait.zig").default_timeout_seconds, &wait_cancellation) catch |err| {
        const failure = readTransportFailureAt(init.io, &identity.paths, err);
        if (client.hostUnreachable(err)) {
            var read_failure: protocol_reply.ReadFailure = .{ .status = 503, .diagnostic = .{ .type = .{}, .code = .{} } };
            try read_failure.diagnostic.type.set("invocation_error");
            try read_failure.diagnostic.code.set(@tagName(caller_error.of(failure)));
            try writeReadFailure(init.io, read_failure, identity.key.slice(), .stdout);
        }
        return failure;
    };
    switch (result) {
        .failure => |failure| {
            try writeReadFailure(init.io, failure, identity.key.slice(), .stdout);
            return readFailureError(failure);
        },
        .observed => |observed| {
            if (observed.observation) |*observation| try writeObservation(init.io, observation, observationTime(init.io));
            switch (observed.disposition) {
                .done => {},
                .later => {
                    reportCallerCode(.wait_timed_out);
                    return error.CallerFailure;
                },
                .absent => {
                    reportCallerCode(.request_absent);
                    return error.CallerFailure;
                },
            }
        },
    }
}

fn inspectReport(
    io: std.Io,
    store: []const u8,
    session: []const u8,
    profile: protocol.ReportProfile,
    sink: anytype,
    reply_buffer: *client.ReplyBuffer,
) !protocol_reply.ReportReply {
    var origin: client.FailureOrigin = .local;
    const requester: client.Requests = .{ .io = io, .failure_origin = &origin };
    return requester.inspectSession(.{ .selected = store }, session, profile, sink, reply_buffer) catch |err| return switch (origin) {
        .local => err,
        .host_transport => readTransportFailure(io, store, err),
    };
}

fn inspect(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const io = init.io;
    const profile = switch (try @import("session_read_arguments.zig").inspection(parsed)) {
        .report => |profile| profile,
        .failed_response => |selection| {
            var store_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var response: client.ReplyBuffer = .{};
            const store = try selectedStore(init, parsed.get("store"), &store_buffer);
            const reply = (client.Requests{ .io = io }).exportFailedResponse(store, parsed.get("session").?, selection, std.Io.File.stdout(), &response) catch |err| return readTransportFailure(io, store, err);
            if (reply == .command) {
                try writeCommandReply(io, reply.command, .stderr, .export_response);
                return error.HostInvocationFailed;
            }
            return;
        },
    };
    const reference = parsed.get("session").?;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected_store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    if (profile == .current) {
        const file = try renderScratch(init);
        defer file.close(io);
        var response: client.ReplyBuffer = .{};
        const wire_reply = try inspectReport(io, selected_store, reference, profile, file, &response);
        const reply = try protocol_reply.CurrentReply.decode(io, file, reference, wire_reply);
        if (reply == .failure) {
            try writeCommandReply(io, wire_reply.command, .stdout, .read);
            return readFailureError(reply.failure);
        }
        var output: JsonOutput = undefined;
        const writer = output.init(io, .stdout);
        try reply.writeJson(io, file, writer);
        try writer.writeAll("\n");
        return output.finish();
    }
    var reply_buffer: client.ReplyBuffer = .{};
    var output: JsonOutput = undefined;
    var sink: JsonOutput.Sink = .{ .writer = output.init(io, .stdout) };
    const reply = try inspectReport(io, selected_store, reference, profile, &sink, &reply_buffer);
    switch (reply) {
        .report => {
            try sink.writer.writeAll("\n");
            try output.finish();
        },
        .command => |command_reply| {
            try writeCommandReply(io, command_reply, .stdout, .read);
            return error.HostInvocationFailed;
        },
    }
}

fn readPublicParts(init: std.process.Init, parsed: *const cli_args.Parsed, kind: protocol.content_value.Owner.Kind, read_part: bool) !void {
    const io = init.io;
    const session = parsed.get("session").?;
    const owner: protocol.content_value.Owner = switch (kind) {
        .message => .{ .message = (try parsed.number(u64, "admission")).? },
        .action => .{ .action = (try parsed.number(u64, "action")).? },
    };
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    const caller: client.Requests = .{ .io = io };
    const file = try renderScratch(init);
    defer file.close(io);
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = caller.readPublicParts(.{ .selected = store }, session, owner, file, &reply_buffer) catch |err| return readTransportFailure(io, store, err);
    const list = switch (try protocol_reply.PublicPartsReply.decode(io, file, reply, .{ .session = session, .owner = owner })) {
        .list => |list| list,
        .failure => |failure| {
            try writeReadFailure(io, failure, session, .stderr);
            return readFailureError(failure);
        },
    };
    if (!read_part) {
        var output: JsonOutput = undefined;
        const writer = output.init(io, .stdout);
        var file_reader = file.reader(io, &.{});
        var input: [protocol.content_window_bytes]u8 = undefined;
        var body = file_reader.interface.limited(.limited64(list.bytes), &input);
        _ = try body.interface.streamRemaining(writer);
        try writer.writeByte('\n');
        return output.finish();
    }
    const ordinal = (try parsed.number(u32, "part")).?;
    if (ordinal >= list.count) {
        var missing: protocol_reply.ReadFailure = .{ .status = 409, .diagnostic = .{ .type = .{}, .code = .{} } };
        try missing.diagnostic.type.set(@tagName(protocol.ErrorType.parts_unavailable));
        try missing.diagnostic.code.set("ContentNotFound");
        try writeReadFailure(io, missing, session, .stderr);
        return readFailureError(missing);
    }
    const iterator = try init.gpa.create(protocol_reply.PartIterator);
    defer init.gpa.destroy(iterator);
    try list.iterator(iterator);
    const part = while (try iterator.next()) |part| {
        if (part.ordinal == ordinal) break part;
    } else return error.InvalidResponse;
    if (caller.readPublicPartContent(.{ .selected = store }, session, owner, part, std.Io.File.stdout()) catch |err| return readTransportFailure(io, store, err)) |failure| {
        try writeReadFailure(io, failure, session, .stderr);
        return readFailureError(failure);
    }
}

fn readContent(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const reference = parsed.get("session").?;
    const target = (try parsed.number(u64, "position")).?;
    const item = (try parsed.number(u64, "ordinal")).?;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const requests_: client.Requests = .{ .io = init.io };
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    if (requests_.readActivityContent(.{ .selected = store }, reference, target, item, null, std.Io.File.stdout()) catch |err| return readTransportFailure(init.io, store, err)) |failure| {
        try writeReadFailure(init.io, failure, reference, .stderr);
        return readFailureError(failure);
    }
}

test "hex selector bounds are the protocol's identity bounds" {
    inline for (comptime std.meta.tags(cli_args.Command)) |command| for (command.definition().options) |option| {
        if (option.hex_of) |named| try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, named, "store")) protocol.max_store_bytes else if (std.mem.eql(u8, named, "session")) protocol.max_session_bytes else protocol.max_key_bytes), option.hex_limit);
    };
}

fn readResult(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const io = init.io;
    const identity = try requestIdentity(init, parsed);
    const target = identity.key.slice();
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = (client.Requests{ .io = io }).readResult(.{ .bound = &identity.paths }, target, std.Io.File.stdout(), &reply_buffer) catch |err| return readTransportFailureAt(io, &identity.paths, err);
    switch (reply) {
        .answer => {},
        .failure => |failure| {
            try writeReadFailure(io, failure, target, .stderr);
            return readFailureError(failure);
        },
    }
}

fn readActionContent(init: std.process.Init, parsed: *const cli_args.Parsed, field: enum { call_id, arguments }) !void {
    const io = init.io;
    const reference = parsed.get("session").?;
    const target = (try parsed.number(u64, "action")).?;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = switch (field) {
        .call_id => client.readActionCallId(io, selected, reference, target, std.Io.File.stdout(), &reply_buffer) catch |err| return readTransportFailure(io, selected, err),
        .arguments => client.readActionArguments(io, selected, reference, target, std.Io.File.stdout(), &reply_buffer) catch |err| return readTransportFailure(io, selected, err),
    };
    switch (reply) {
        .answer => {},
        .command => |command_reply| {
            try writeCommandReply(io, command_reply, .stderr, .read);
            return error.HostInvocationFailed;
        },
    }
}

const JsonOutput = struct {
    file: std.Io.File.Writer,
    escaping: json_ascii.Escaping,
    file_buffer: [protocol.content_window_bytes]u8,
    escape_buffer: [protocol.content_window_bytes]u8,

    const Stream = enum { stdout, stderr };

    const Sink = struct {
        writer: *std.Io.Writer,
        pub fn feed(self: *Sink, bytes: []const u8) !void {
            try self.writer.writeAll(bytes);
        }
    };

    fn init(self: *JsonOutput, io: std.Io, stream: Stream) *std.Io.Writer {
        const file = if (stream == .stdout) std.Io.File.stdout() else std.Io.File.stderr();
        self.file = file.writerStreaming(io, &self.file_buffer);
        return self.escaping.initInto(&self.file.interface, &self.escape_buffer);
    }

    fn finish(self: *JsonOutput) !void {
        self.escaping.finish() catch |err| return self.failure(err);
    }

    fn failure(self: *JsonOutput, err: anyerror) anyerror {
        if (self.escaping.invalid) return error.InvalidResponse;
        return self.file.err orelse err;
    }
};

fn writeCommandReply(io: std.Io, reply: protocol_reply.CommandReply, stream: JsonOutput.Stream, operation: enum { read, export_response, publish }) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, stream);
    writer.writeAll(reply.body) catch |err| return output.failure(err);
    writer.writeAll("\n") catch |err| return output.failure(err);
    try output.finish();
    if (operation == .publish) try protocol_reply.checkCanonicalFailure(reply);
    if (reply.status == 503 or operation != .publish) {
        const failure = try protocol_reply.decodeReadFailure(reply, false);
        if (operation == .export_response and failure.status == 409 and failure.diagnostic.type.eql("failed_response_unavailable")) return error.CallerFailure;
        if (readFailureStatus(failure)) |status| {
            recordExit(status);
            return error.CallerFailure;
        }
    }
}

fn writeReadFailure(io: std.Io, failure: protocol_reply.ReadFailure, key: []const u8, stream: JsonOutput.Stream) !void {
    var output: JsonOutput = undefined;
    const writer = output.init(io, stream);
    std.json.Stringify.value(.{ .key = key, .@"error" = .{
        .status = failure.status,
        .type = failure.diagnostic.type.slice(),
        .code = failure.diagnostic.code.slice(),
    } }, .{}, writer) catch |err| return output.failure(err);
    writer.writeByte('\n') catch |err| return output.failure(err);
    try output.finish();
}

fn checkedObservation(io: std.Io, reply: protocol_reply.ObservationReply, key: []const u8) !protocol_reply.CommandObservation {
    return switch (reply) {
        .observation => |observation| observation.facts,
        .not_modified => error.InvalidObservation,
        .failure => |failure| {
            try writeReadFailure(io, failure, key, .stdout);
            return readFailureError(failure);
        },
    };
}

fn requestDirectory(init: std.process.Init, buffer: []u8) ![]const u8 {
    const home = init.environ_map.get("HOME") orelse return homeRequired("generated request captures live under HOME/.config/rui/requests; mutations can instead use explicit --record FILE --key KEY");
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHome;
    return std.fmt.bufPrint(buffer, "{s}/.config/rui/requests", .{home});
}

fn announceCapture(io: std.Io, captured: *const client.CapturedRecord) !void {
    if (captured.replay != .generated) return;
    const handle = captured.identity().key.slice();
    try testGate(io, "RUI_TEST_CAPTURE_GATE");
    var line: [64 + 3 * protocol.max_key_bytes]u8 = undefined;
    try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.bufPrint(&line, "request: {s} (wait: rui request wait {s}; if unconfirmed: rui request recover {s})\n", .{ handle, handle, handle }));
}

fn testGate(io: std.Io, name: [*:0]const u8) !void {
    const gate = std.c.getenv(name) orelse return;
    const path = std.mem.span(gate);
    var ready_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var release_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ready = try std.fmt.bufPrint(&ready_buffer, "{s}.ready", .{path});
    const release = try std.fmt.bufPrint(&release_buffer, "{s}.release", .{path});
    const marker = try std.Io.Dir.cwd().createFile(io, ready, .{ .exclusive = true });
    marker.close(io);
    while (true) {
        if (std.Io.Dir.cwd().statFile(io, release, .{})) |_| break else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

const MutationPresentation = enum {
    json,
    human,
    interactive_configuration,
};

fn writeMutationReply(io: std.Io, reply: protocol_reply.MutationReply, presentation: MutationPresentation, replay: client.Replay) !void {
    const answer = reply.answer catch |err| {
        recordExit(caller_exit.forCode(.unconfirmed, .reply_unconfirmed));
        reportUnconfirmed(reply.context, replay, err);
        const end = MutationEnd.unanswered(err, failureOf(presentMutationOutput(io, reply, presentation)));
        if (end.unclassified) recordExit(.unclassified);
        return end.err;
    };
    const accepted = answer.result == .accepted;
    if (!accepted) {
        recordExit(caller_exit.forCode(.saved_refusal, savedRejectionCode(answer)));
        var bytes: [4096]u8 = undefined;
        var notice = std.Io.Writer.fixed(&bytes);
        try writeSavedRejection(&notice, reply);
        stderr.diagnosticBytes(notice.buffered());
    }
    if (MutationEnd.answered(accepted, presentation, failureOf(presentMutationOutput(io, reply, presentation)))) |err| return err;
}

fn failureOf(result: anyerror!void) ?anyerror {
    result catch |err| return err;
    return null;
}

const MutationEnd = struct {
    const Unanswered = struct { unclassified: bool, err: anyerror };

    fn unanswered(err: anyerror, presented: ?anyerror) Unanswered {
        return .{
            .unclassified = if (presented) |failed| failed != err else false,
            .err = if (err == error.CanonicalStoreFailure) err else error.CallerFailure,
        };
    }

    fn answered(accepted: bool, presentation: MutationPresentation, presented: ?anyerror) ?anyerror {
        if (presented) |err| return if (err == error.MutationNotAccepted) error.CallerFailure else err;
        return if (!accepted and presentation == .json) error.CallerFailure else null;
    }
};

test "a mutation reply's end follows its answer, its presentation and how the output went" {
    const Unanswered = struct { err: anyerror, presented: ?anyerror, unclassified: bool, want: anyerror };
    for ([_]Unanswered{
        .{ .err = error.EndOfStream, .presented = null, .unclassified = false, .want = error.CallerFailure },
        .{ .err = error.EndOfStream, .presented = error.EndOfStream, .unclassified = false, .want = error.CallerFailure },
        .{ .err = error.EndOfStream, .presented = error.BrokenPipe, .unclassified = true, .want = error.CallerFailure },
        .{ .err = error.CanonicalStoreFailure, .presented = null, .unclassified = false, .want = error.CanonicalStoreFailure },
        .{ .err = error.CanonicalStoreFailure, .presented = error.BrokenPipe, .unclassified = true, .want = error.CanonicalStoreFailure },
    }) |row| {
        const end = MutationEnd.unanswered(row.err, row.presented);
        try std.testing.expectEqual(row.unclassified, end.unclassified);
        try std.testing.expectEqual(row.want, end.err);
    }
    const Answered = struct { accepted: bool, presentation: MutationPresentation, presented: ?anyerror, want: ?anyerror };
    for ([_]Answered{
        .{ .accepted = true, .presentation = .json, .presented = null, .want = null },
        .{ .accepted = true, .presentation = .human, .presented = null, .want = null },
        .{ .accepted = false, .presentation = .json, .presented = null, .want = error.CallerFailure },
        .{ .accepted = false, .presentation = .human, .presented = null, .want = null },
        .{ .accepted = false, .presentation = .interactive_configuration, .presented = null, .want = null },
        .{ .accepted = false, .presentation = .human, .presented = error.MutationNotAccepted, .want = error.CallerFailure },
        .{ .accepted = true, .presentation = .human, .presented = error.BrokenPipe, .want = error.BrokenPipe },
        .{ .accepted = false, .presentation = .json, .presented = error.BrokenPipe, .want = error.BrokenPipe },
    }) |row| try std.testing.expectEqual(row.want, MutationEnd.answered(row.accepted, row.presentation, row.presented));
}

fn presentMutationOutput(io: std.Io, reply: protocol_reply.MutationReply, presentation: MutationPresentation) !void {
    if (presentation == .json) {
        var output: JsonOutput = undefined;
        presentMutationReply(output.init(io, .stdout), reply, presentation) catch |err| return output.failure(err);
        return output.finish();
    }
    var buffer: [protocol.content_window_bytes]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &buffer);
    presentMutationReply(&output.interface, reply, presentation) catch |err| return output.err orelse err;
}

fn savedRejectionCode(answer: protocol_reply.MutationAnswer) caller_error.Code {
    return switch (answer.result) {
        .accepted => unreachable,
        .conflict => .idempotency_key_conflict,
        .rejected => |code| caller_rejection.fromRejection(code.slice()) orelse .rejection_unrecognized,
    };
}

fn writeSavedRejection(out: *std.Io.Writer, reply: protocol_reply.MutationReply) !void {
    const answer = try reply.answer;
    const operation: []const u8 = switch (reply.target) {
        .configure => "configure",
        .message => |target| if (target.creates_session) "start" else "send",
        .session_stop => "stop",
        .session_archive => |target| if (target.archived) "archive" else "unarchive",
        .session_pin => |target| if (target.pinned) "pin" else "unpin",
        .session_retry => "retry",
        .model_interruption => "interrupt-model",
        .permission_decision => |target| if (target.decision == .allow_once) "allow" else "deny",
        .action_background => "background",
        .action_stop => "stop",
    };
    try caller_error.writeSavedLine(out, savedRejectionCode(answer), .{
        .resource = if (reply.target == .permission_decision or reply.target == .action_background or reply.target == .action_stop) "action" else "session",
        .operation = operation,
        .missing = answer.missing,
        .configuration_update = reply.target == .configure and reply.context.session.len != 0,
    });
}

fn reportUnconfirmed(context: protocol_reply.MutationIdentity, replay: client.Replay, err: anyerror) void {
    var bytes: [4 * (protocol.max_store_bytes + std.Io.Dir.max_path_bytes) + 512]u8 = undefined;
    var notice = std.Io.Writer.fixed(&bytes);
    writeUnconfirmed(&notice, context, replay, err) catch return;
    stderr.diagnosticBytes(notice.buffered());
}

fn writeUnconfirmed(notice: *std.Io.Writer, context: protocol_reply.MutationIdentity, replay: client.Replay, err: anyerror) !void {
    const code = caller_error.of(err);
    if (code == .host_incompatible) try caller_error.writeLine(notice, code, .{ .not_sent = false });
    try notice.print("rui: admission not confirmed ({s}); do not replace uncertain work. Recover it with rui request recover ", .{@tagName(code)});
    switch (replay) {
        .generated => try notice.writeAll(context.key.slice()),
        .explicit => |record| {
            try notice.writeAll("--store ");
            try TerminalText.writeShellWord(notice, if (record.host_directory.len != 0) record.host_directory.slice() else context.store.slice());
            try notice.writeAll(" --record ");
            try TerminalText.writeShellWord(notice, record.record);
            switch (context.kind) {
                inline else => |kind| try notice.print(" --kind {s}", .{comptime retryName(kind)}),
            }
        },
    }
    try notice.writeAll(". Never resubmit with a new key. [reply_unconfirmed]\n");
}

fn readFailureError(failure: protocol_reply.ReadFailure) anyerror {
    if (readFailureStatus(failure)) |status| {
        recordExit(status);
        return error.CallerFailure;
    }
    return failure.err();
}

fn readFailureStatus(failure: protocol_reply.ReadFailure) ?caller_exit.Status {
    if (failure.status == 500 and failure.err() == error.CanonicalStoreFailure) return .unclassified;
    if (failure.diagnostic.type.eql("observation_error")) {
        if (failure.status == 507 and failure.diagnostic.code.eql("ReportScratchExhausted")) return .unclassified;
        if (failure.status == 500 and failure.diagnostic.code.eql("report_scratch_cleanup_failed")) return .unclassified;
    }
    if (failure.diagnostic.code.eql("result_not_ready")) return caller_exit.forCode(.confirmed, .result_not_ready);
    if (failure.status == 503 and failure.diagnostic.type.eql("busy")) return caller_exit.forCode(.confirmed, .host_busy);
    return null;
}

fn writeMutationField(writer: *std.Io.Writer, label: []const u8, value: []const u8) !void {
    try writer.writeAll(label);
    var text: TerminalText = .{ .mode = .line };
    try text.feed(writer, value);
    try text.finish(writer);
    try writer.writeByte('\n');
}

fn presentMutationReply(writer: *std.Io.Writer, reply: protocol_reply.MutationReply, presentation: MutationPresentation) !void {
    if (presentation == .interactive_configuration and reply.isAccepted()) {
        const receipt = (try reply.answer).result.accepted;
        if (receipt == .configure and receipt.configure.skills != null) {
            try writer.print("Rui: Skills {s}.\n", .{@tagName(receipt.configure.skills.?)});
        } else try writer.writeAll("Rui: Configured.\n");
        return writer.flush();
    }
    if (presentation == .json) {
        try writeMutationJson(writer, reply, null);
        try writer.writeByte('\n');
        try writer.flush();
        _ = try reply.answer;
        if (!reply.isAccepted()) return error.MutationNotAccepted;
        return;
    }
    try writeMutationField(writer, "Store: ", reply.context.store.slice());
    try writeMutationField(writer, "Session: ", reply.context.session.slice());
    try writeMutationField(writer, "key: ", reply.context.key.slice());
    switch (reply.target) {
        .model_interruption => |target| try writer.print("target Turn: {d}; Operation: {d}\n", .{ target.turn, target.operation }),
        .permission_decision => |target| try writer.print("target Action: {d}; decision: {s}\n", .{ target.action, @tagName(target.decision) }),
        .action_background => |action| try writer.print("target Action: {d}\n", .{action}),
        .action_stop => |action| try writer.print("target Action: {d}\n", .{action}),
        else => {},
    }
    const answer = reply.answer catch |err| {
        try writer.print("invocation: {s} (HTTP {d}); outcome unconfirmed\n", .{ protocol_reply.MutationReply.failureReason(err), reply.status });
        if (reply.diagnostic) |diagnostic| {
            try writeMutationField(writer, "type: ", diagnostic.type.slice());
            try writeMutationField(writer, "code: ", diagnostic.code.slice());
        }
        try writer.flush();
        return err;
    };
    try writer.print("admitted: {s}\n", .{@tagName(answer.result)});
    try writer.writeAll(if (answer.replayed) "replayed: true\n" else "replayed: false\n");
    const code: ?[]const u8 = switch (answer.result) {
        .accepted => null,
        .rejected => |*code| code.slice(),
        .conflict => "idempotency_key_conflict",
    };
    if (code) |value| try writeMutationField(writer, "code: ", value);
    if (answer.missing) |missing| {
        try writer.writeAll("missing: ");
        try missing.writeJson(writer);
        try writer.writeByte('\n');
    }
    if (answer.result == .accepted) switch (answer.result.accepted) {
        .configure => |value| {
            if (value.skills) |status| try writer.print("skills: {s}\n", .{@tagName(status)}) else try writer.print("revision: {d}; created: {}\n", .{ value.revision, value.created });
        },
        .message => |value| try writer.print("queue admission: {d}\n", .{value.admission}),
        .session_stop => |value| {
            if (value.turn) |turn| try writer.print("selected Turn: {d}\n", .{turn}) else try writeMutationField(writer, "selected Turn: ", "none");
            try writer.print("admission cutoff: {d}; completion: {s}\n", .{ value.admission_cutoff, @tagName(value.completion) });
        },
        .session_archive => |value| try writer.print("archived: {}; completion: {s}\n", .{ value.archived, @tagName(value.completion) }),
        .session_pin => |value| try writer.print("pinned: {}\n", .{value.pinned}),
        .session_retry => |value| try writer.print("retry offer: {d}\n", .{value.retry_offer}),
        .action_stop => |position| {
            if (position) |p| try writer.print("Resolution position: {d}\n", .{p});
        },
        .action_background => |selection| try writer.print("Action selection: {s}; position: {d}\n", .{ @tagName(selection.kind), selection.position }),
        .model_interruption, .permission_decision => {},
    };
    try writer.flush();
}

const StartConfiguration = struct {
    provider: []const u8,
    parent: ?[]const u8 = null,
    model: []const u8,
    reasoning_effort: ?[]const u8,
    effort_source: enum { flag, saved, model_default },

    fn observed(input: configure_input.ConfigureInput, admitted: *const @import("creation_receipt.zig").Configuration) StartConfiguration {
        const effort = admitted.reasoning_effort;
        return .{
            .provider = admitted.connection.slice(),
            .parent = if (input.parent.present) input.parent.value else null,
            .model = admitted.model.slice(),
            .reasoning_effort = if (effort) |value| @tagName(value) else null,
            .effort_source = if (input.reasoning_effort.present) .flag else if (effort != null and input.preferences.reasoning_effort == effort) .saved else .model_default,
        };
    }
};

fn writeMutationJson(writer: *std.Io.Writer, reply: protocol_reply.MutationReply, configuration: ?StartConfiguration) !void {
    try writer.writeAll("{\"context\":");
    try std.json.Stringify.value(.{
        .store = reply.context.store.slice(),
        .session = reply.context.session.slice(),
        .key = reply.context.key.slice(),
        .kind = @tagName(reply.context.kind),
    }, .{}, writer);
    if (configuration) |value| {
        std.debug.assert(reply.isAccepted() and reply.target == .message and reply.target.message.creates_session);
        try writer.writeAll(",\"configuration\":");
        if (value.parent != null) {
            try std.json.Stringify.value(.{ .connection = value.provider, .parent = value.parent, .model = value.model, .reasoning_effort = value.reasoning_effort, .effort_source = value.effort_source }, .{}, writer);
        } else {
            try std.json.Stringify.value(.{
                .connection = value.provider,
                .model = value.model,
                .reasoning_effort = value.reasoning_effort,
                .effort_source = value.effort_source,
            }, .{}, writer);
        }
    }
    switch (reply.target) {
        .model_interruption => |target| try writer.print(",\"request_target\":{{\"turn\":\"{d}\",\"operation\":\"{d}\"}}", .{ target.turn, target.operation }),
        .permission_decision => |target| try writer.print(",\"request_target\":{{\"action\":\"{d}\",\"decision\":\"{s}\"}}", .{ target.action, @tagName(target.decision) }),
        .action_background => |action| try writer.print(",\"request_target\":{{\"action\":\"{d}\"}}", .{action}),
        .action_stop => |action| try writer.print(",\"request_target\":{{\"action\":\"{d}\"}}", .{action}),
        else => {},
    }
    const answer = reply.answer catch |err| {
        try writer.print(",\"error\":{{\"status\":\"{d}\",\"reason\":\"{s}\",\"certainty\":\"unconfirmed\",\"type\":", .{ reply.status, protocol_reply.MutationReply.failureReason(err) });
        try std.json.Stringify.value(if (reply.diagnostic) |diagnostic| diagnostic.type.slice() else null, .{}, writer);
        try writer.writeAll(",\"code\":");
        try std.json.Stringify.value(if (reply.diagnostic) |diagnostic| diagnostic.code.slice() else null, .{}, writer);
        try writer.writeAll("}}");
        return;
    };
    try protocol_reply.writeMutationAnswerJson(writer, &answer, reply.context.session.slice(), reply.target);
    try writer.writeByte('}');
}

test "mutation JSON preserves Host outcomes for every command" {
    const host_reply = @import("host_reply.zig");
    const witness = @import("server_replies.zig").MutationWitness;
    inline for (comptime std.meta.tags(protocol.CommandKind)) |kind| {
        const Result = host_reply.MutationResult(kind);
        var accepted = witness.accepted(kind);
        if (kind == .configure) accepted.accepted.choice = .{
            .connection = @import("connection.zig").Name.parse("marlin-2").?,
            .model = try .from("model/quoted"),
            .effort = .high,
        };
        const rejected: Result = if (kind == .message)
            .{ .rejected = .{ .replayed = true, .code = .unknown_session, .content = witness.content } }
        else
            .{ .rejected = .{ .replayed = true, .code = .invalid_session_reference } };
        for ([_]Result{ accepted, rejected, .conflict }) |result| {
            var response: protocol.ResponseBuffer = .{};
            try response.render(host_reply.renderMutationReply(kind), .{ witness.subject(kind), result });
            const reply = protocol_reply.decodeMutationReply(.{ .status = host_reply.httpStatus(result), .body = response.slice() }, witness.session, witness.target(kind, false));
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var output: std.Io.Writer.Allocating = .init(allocator);
            try writeMutationJson(&output.writer, reply, null);
            var expected = try std.json.parseFromSliceLeaky(std.json.Value, allocator, response.slice(), .{});
            var actual = try std.json.parseFromSliceLeaky(std.json.Value, allocator, output.written(), .{});
            for ([_][]const u8{ "version", "type", "execution" }) |key| _ = expected.object.orderedRemove(key);
            const answer = expected.object.getPtr("answer").?;
            for ([_][]const u8{ "message", "missing" }) |key| {
                const value = answer.object.get(key) orelse continue;
                if (value == .null) _ = answer.object.orderedRemove(key);
            }
            _ = actual.object.orderedRemove("context");
            _ = actual.object.orderedRemove("request_target");
            try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(allocator, expected, .{}), try std.json.Stringify.valueAlloc(allocator, actual, .{}));
        }
    }
}

test "CLI-6 start_receipt_configuration" {
    const config = ",\"configuration\":{\"connection\":\"codex\",\"model\":\"gpt-5.5\",\"reasoning_effort\":\"high\",\"workspace\":\"/workspace\",\"tools\":[\"bash\"],\"loaded_tools\":[\"bash\"],\"permission_mode\":\"ask\",\"compaction_trigger\":\"100\"}";
    const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"message_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":true,\"session\":\"k7m2qx\",\"admission\":\"7\"" ++ config ++ "},\"input\":{\"type\":\"text\",\"bytes\":\"3\",\"sha256\":\"" ++ @as([64]u8, @splat('0')) ++ "\"},\"queue\":{\"status\":\"queued\",\"admission\":\"7\"},\"execution\":{\"status\":\"queued\"}}";
    const target: protocol_reply.MutationTarget = .{ .message = .{ .bytes = 3, .digest = @splat(0), .creates_session = true } };
    const reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = body }, "", target);
    const admitted = (try reply.answer).result.accepted.message.configuration.?;
    const input: configure_input.ConfigureInput = .{
        .store = "/store",
        .session = .create,
        .provider = .{ .present = true, .value = "openai" },
        .model = .{ .present = true, .value = "model-requested" },
        .preferences = .{ .reasoning_effort = .high },
    };
    const observed = StartConfiguration.observed(input, &admitted);
    var bytes: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try writeMutationJson(&writer, reply, observed);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    const receipt = parsed.value.object.get("configuration").?.object;
    try std.testing.expectEqualStrings("codex", receipt.get("connection").?.string);
    try std.testing.expectEqualStrings("gpt-5.5", receipt.get("model").?.string);
    try std.testing.expectEqualStrings("high", receipt.get("reasoning_effort").?.string);
    try std.testing.expectEqualStrings("saved", receipt.get("effort_source").?.string);
    try std.testing.expect(!receipt.contains("parent"));
    try std.testing.expect(parsed.value.object.get("answer").?.object.get("replayed").?.bool);

    var attached = input;
    attached.parent = .{ .present = true, .value = "k7m2qx" };
    const child = StartConfiguration.observed(attached, &admitted);
    writer = .fixed(&bytes);
    try writeMutationJson(&writer, reply, child);
    const child_json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
    defer child_json.deinit();
    const child_receipt = child_json.value.object.get("configuration").?.object;
    try std.testing.expect(child_receipt.get("connection").? == .string);
    try std.testing.expectEqualStrings("codex", child_receipt.get("connection").?.string);
    try std.testing.expectEqualStrings("k7m2qx", child_receipt.get("parent").?.string);

    const Effort = model_capability.ReasoningEffort;
    const Case = struct {
        model: []const u8 = "gpt-6.1-sol",
        flag: ?[]const u8 = null,
        saved: ?Effort = null,
        effective: ?Effort,
        source: @FieldType(StartConfiguration, "effort_source"),
    };
    for ([_]Case{
        .{ .model = "openai/whisper-1", .effective = null, .source = .model_default },
        .{ .effective = .low, .source = .model_default },
        .{ .model = "gpt-5.5", .saved = .max, .effective = .medium, .source = .model_default },
        .{ .model = "unlisted-model", .saved = .high, .effective = .high, .source = .saved },
        .{ .model = "openai/whisper-1", .saved = .high, .effective = null, .source = .model_default },
        .{ .saved = .low, .effective = .low, .source = .saved },
        .{ .model = "gpt-6.3-astra", .saved = .persistent, .effective = .persistent, .source = .saved },
        .{ .flag = "high", .effective = .high, .source = .flag },
        .{ .model = "gpt-6.3-astra", .flag = "persistent", .effective = .persistent, .source = .flag },
        .{ .flag = "default", .effective = .low, .source = .flag },
        .{ .model = "openai/whisper-1", .flag = "default", .effective = null, .source = .flag },
    }) |case| {
        var request = input;
        request.reasoning_effort = if (case.flag) |flag| configure_input.policy(flag) else .{};
        request.preferences.reasoning_effort = case.saved;
        var accepted = admitted;
        try accepted.model.set(case.model);
        accepted.reasoning_effort = case.effective;
        const report = StartConfiguration.observed(request, &accepted);
        try std.testing.expectEqualStrings(case.model, report.model);
        try std.testing.expectEqual(case.source, report.effort_source);
        if (case.effective) |effort| {
            try std.testing.expectEqualStrings(@tagName(effort), report.reasoning_effort.?);
        } else try std.testing.expect(report.reasoning_effort == null);
    }
}

test "ADM-30 Message mutation JSON renders accepted parts with their owner and rejected receipts without one" {
    const wire_prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"message_reply\"";
    const accepted = ",\"answer\":{\"status\":\"accepted\",\"replayed\":true,\"session\":\"k7m2qx\",\"admission\":\"7\"}";
    const rejected = ",\"answer\":{\"status\":\"rejected\",\"replayed\":false,\"session\":\"k7m2qx\",\"code\":\"invalid_input\"}";
    const input = ",\"input\":{\"type\":\"parts\",\"bytes\":\"12\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"";
    const queue = ",\"queue\":{\"status\":\"queued\",\"admission\":\"7\"}";
    const target: protocol_reply.MutationTarget = .{ .message = .{ .bytes = 12, .digest = @splat(0xaa), .form = .parts } };
    const context = "{\"context\":{\"store\":\"/store\",\"session\":\"k7m2qx\",\"key\":\"receipt\",\"kind\":\"message\"}";
    const rejected_wire = rejected[0 .. rejected.len - 1] ++ ",\"missing\":null}";
    for ([_][2][]const u8{
        .{ accepted ++ input ++ ",\"owner\":{\"message\":\"7\"}}" ++ queue, accepted ++ input ++ ",\"owner\":{\"message\":\"7\"}}" ++ queue },
        .{ rejected ++ input ++ "}", rejected_wire ++ input ++ "}" },
    }) |pair| {
        const expected = pair[0];
        var body: [1024]u8 = undefined;
        const wire = try std.fmt.bufPrint(&body, "{s}{s},\"execution\":{{\"status\":\"queued\"}}}}", .{ wire_prefix, pair[1] });
        var reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = wire }, "k7m2qx", target);
        try reply.context.store.set("/store");
        try reply.context.key.set("receipt");
        reply.context.kind = .message;
        var output: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&output);
        try writeMutationJson(&writer, reply, null);
        const expected_json = try std.fmt.bufPrint(&body, "{s}{s}}}", .{ context, expected });
        try std.testing.expectEqualStrings(expected_json, writer.buffered());
    }
}

test "mutation presentation renders owned diagnostics and context with bounded writer" {
    const wire = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"busy\\u002fµ\",\"wire_only\":true}";
    var bytes: [wire.len]u8 = wire.*;
    var reply = protocol_reply.decodeMutationReply(.{ .status = 409, .body = &bytes }, "original/session", .configure);
    try reply.context.store.set("/store");
    try reply.context.key.set("original\"key");
    reply.context.kind = .configure;
    @memset(&bytes, 'x');
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeMutationJson(&writer, reply, null);
    try std.testing.expectEqualStrings("{\"context\":{\"store\":\"/store\",\"session\":\"original/session\",\"key\":\"original\\\"key\",\"kind\":\"configure\"},\"error\":{\"status\":\"409\",\"reason\":\"HostInvocationFailed\",\"certainty\":\"unconfirmed\",\"type\":\"invocation_error\",\"code\":\"busy/µ\"}}", writer.buffered());
    var tiny: [1]u8 = undefined;
    var failing = std.Io.Writer.fixed(&tiny);
    try std.testing.expectError(error.WriteFailed, writeMutationJson(&failing, reply, null));
}

test "mutation presentation complete modes preserve escaped original context" {
    const accepted_wire = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"configuration_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"revision\":\"7\",\"created\":false},\"execution\":{\"status\":\"unavailable\",\"reason\":\"direct_reply_does_not_wait_for_model_processing\"},\"wire_only\":true}";
    const failed_wire = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"code\":\"capacity\\n\\u001b\",\"wire_only\":true}";
    const context = "{\"store\":\"/store\",\"session\":\"k7m2qx\",\"key\":\"key/µ\\\"\\n\\u001b\",\"kind\":\"configure\"}";
    const accepted_json = "{\"context\":" ++ context ++ ",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"revision\":\"7\",\"created\":false}}";
    const failed_json = "{\"context\":" ++ context ++ ",\"error\":{\"status\":\"503\",\"reason\":\"HostInvocationFailed\",\"certainty\":\"unconfirmed\",\"type\":\"busy\",\"code\":\"capacity\\n\\u001b\"}}";
    const human_context = "Store: /store\nSession: k7m2qx\nkey: key/µ\\\"\\n\\x1b\n";
    const failed_human = human_context ++ "invocation: HostInvocationFailed (HTTP 503); outcome unconfirmed\ntype: busy\ncode: capacity\\n\\x1b\n";
    const modes = [_]MutationPresentation{ .json, .human, .interactive_configuration };
    const accepted_expected = [_][]const u8{
        accepted_json ++ "\n",
        human_context ++ "admitted: accepted\nreplayed: false\nrevision: 7; created: false\n",
        "Rui: Configured.\n",
    };
    const failed_expected = [_][]const u8{
        failed_json ++ "\n",
        failed_human,
        failed_human,
    };
    for ([_]bool{ false, true }) |failed| {
        var reply = protocol_reply.decodeMutationReply(.{ .status = if (failed) 503 else 200, .body = if (failed) failed_wire else accepted_wire }, "k7m2qx", .configure);
        try reply.context.store.set("/store");
        try reply.context.key.set("key/µ\"\n\x1b");
        reply.context.kind = .configure;
        for (modes, 0..) |mode, index| {
            var buffer: [2048]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            if (failed) try std.testing.expectError(error.HostInvocationFailed, presentMutationReply(&writer, reply, mode)) else try presentMutationReply(&writer, reply, mode);
            try std.testing.expectEqualStrings(if (failed) failed_expected[index] else accepted_expected[index], writer.buffered());
            var tiny: [1]u8 = undefined;
            var failing = std.Io.Writer.fixed(&tiny);
            try std.testing.expectError(error.WriteFailed, presentMutationReply(&failing, reply, mode));
            var flush_failure: std.Io.Writer = .{ .buffer = &buffer, .vtable = &.{ .drain = struct {
                fn drain(_: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
                    return error.WriteFailed;
                }
            }.drain } };
            try std.testing.expectError(error.WriteFailed, presentMutationReply(&flush_failure, reply, mode));
            try std.testing.expectEqualStrings(if (failed) failed_expected[index] else accepted_expected[index], flush_failure.buffered());
        }
    }
}

test "interactive skill reload reports the Host outcome" {
    inline for (.{ "reloaded", "unchanged" }) |status| {
        const wire = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"configuration_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"revision\":\"7\",\"created\":false,\"skills\":\"" ++ status ++ "\"},\"execution\":{\"status\":\"unavailable\",\"reason\":\"direct_reply_does_not_wait_for_model_processing\"}}";
        const reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = wire }, "k7m2qx", .configure);
        var buffer: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try presentMutationReply(&writer, reply, .interactive_configuration);
        try std.testing.expectEqualStrings("Rui: Skills " ++ status ++ ".\n", writer.buffered());
    }
}

test "mutation presentation wrong binding keeps caller context even interactively" {
    const wire = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"configuration_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"foreign\",\"revision\":\"7\",\"created\":true}}";
    var reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = wire }, "original", .configure);
    try reply.context.store.set("/original-store");
    try reply.context.key.set("original-key");
    reply.context.kind = .configure;
    var buffer: [1024]u8 = undefined;
    for ([_]MutationPresentation{ .human, .interactive_configuration }) |mode| {
        var writer = std.Io.Writer.fixed(&buffer);
        try std.testing.expectError(error.RequestBindingMismatch, presentMutationReply(&writer, reply, mode));
        try std.testing.expectEqualStrings("Store: /original-store\nSession: original\nkey: original-key\ninvocation: RequestBindingMismatch (HTTP 200); outcome unconfirmed\n", writer.buffered());
    }
    var writer = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.RequestBindingMismatch, presentMutationReply(&writer, reply, .json));
    try std.testing.expectEqualStrings("{\"context\":{\"store\":\"/original-store\",\"session\":\"original\",\"key\":\"original-key\",\"kind\":\"configure\"},\"error\":{\"status\":\"200\",\"reason\":\"RequestBindingMismatch\",\"certainty\":\"unconfirmed\",\"type\":null,\"code\":null}}\n", writer.buffered());
}

test "unconfirmed guidance names the generated handle or the quoted explicit recover form" {
    var context: protocol_reply.MutationIdentity = .{ .kind = .session_stop };
    try context.store.set("/it's \\store");
    try context.key.set("0f8fad5b-d9cb-469f-a165-70867728950e");
    var buffer: [512]u8 = undefined;
    const prefix = "rui: admission not confirmed (internal_unexpected); do not replace uncertain work. Recover it with rui request recover ";
    const suffix = ". Never resubmit with a new key. [reply_unconfirmed]\n";
    var generated = std.Io.Writer.fixed(&buffer);
    try writeUnconfirmed(&generated, context, .generated, error.TruncatedResponse);
    try std.testing.expectEqualStrings(prefix ++ "0f8fad5b-d9cb-469f-a165-70867728950e" ++ suffix, generated.buffered());
    var explicit = std.Io.Writer.fixed(&buffer);
    try writeUnconfirmed(&explicit, context, .{ .explicit = .{ .record = "stop\x1b.json" } }, error.TruncatedResponse);
    try std.testing.expectEqualStrings(prefix ++ "--store $'/it\\'s \\\\store' --record $'stop\\033.json' --kind session-stop" ++ suffix, explicit.buffered());
    var replay: client.Replay = .{ .explicit = .{ .record = "stop.json" } };
    try replay.explicit.host_directory.set("/selected-host");
    explicit = std.Io.Writer.fixed(&buffer);
    try writeUnconfirmed(&explicit, context, replay, error.TruncatedResponse);
    try std.testing.expectEqualStrings(prefix ++ "--store $'/selected-host' --record $'stop.json' --kind session-stop" ++ suffix, explicit.buffered());
    generated = std.Io.Writer.fixed(&buffer);
    try writeUnconfirmed(&generated, context, .generated, error.WrongWireVersion);
    try std.testing.expect(std.mem.indexOf(u8, generated.buffered(), "different Rui version") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated.buffered(), "Nothing was captured or sent") == null);
    try std.testing.expect(std.mem.indexOf(u8, generated.buffered(), "admission not confirmed (host_incompatible)") != null);
    try std.testing.expect(std.mem.endsWith(u8, generated.buffered(), "0f8fad5b-d9cb-469f-a165-70867728950e" ++ suffix));
}

const SavedRequest = protocol_reply.MutationIdentity;

fn savedRequest(init: std.process.Init, handle: []const u8) !SavedRequest {
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return client.inspectCaptured(init.io, try requestDirectory(init, &directory_buffer), handle);
}

const RequestIdentity = struct {
    paths: platform.Paths,
    key: protocol.Bounded(protocol.max_key_bytes) = .{},
};

fn requestIdentity(init: std.process.Init, parsed: *const cli_args.Parsed) !RequestIdentity {
    if (parsed.positional) |handle| {
        var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const captured = try client.inspectCapturedRequest(init.io, try requestDirectory(init, &directory_buffer), handle);
        return .{ .paths = captured.paths, .key = captured.identity.key };
    }
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var identity: RequestIdentity = .{ .paths = try client.resolveClientPaths(init.io, try selectedStore(init, parsed.get("store"), &selected_buffer)) };
    try identity.key.set(parsed.get("key").?);
    return identity;
}

fn sessionPage(init: std.process.Init, store: []const u8, archive: protocol.SessionArchiveFilter, traversal: *protocol_reply.SessionTraversal, rows: *std.Io.File.Writer) !bool {
    const page = &try readSessionPage(init, store, archive, traversal.cursor);
    if (traversal.restarts(page)) {
        try rows.seekTo(0);
        try rows.end();
    }
    if (page.count != 0 and rows.logicalPos() != 0) rows.interface.writeByte(',') catch return rows.err.?;
    page.writeRowsJson(&rows.interface) catch return rows.err.?;
    for (page.omitted()) |*reference| stderr.diagnostic("rui: Session {s} is damaged, so it is not listed.\n", .{reference.slice()});
    return traversal.advance(page);
}

fn readSessionPage(init: std.process.Init, store: []const u8, archive: protocol.SessionArchiveFilter, cursor: protocol_reply.SessionListCursor) !protocol_reply.SessionListPage {
    const file = try renderScratch(init);
    defer file.close(init.io);
    var buffer: client.ReplyBuffer = .{};
    const reply = client.listSessionsFiltered(init.io, store, null, archive, cursor, file, &buffer) catch |err| return readTransportFailure(init.io, store, err);
    return switch (try protocol_reply.SessionListReply.decode(init.io, file, null, cursor, reply)) {
        .page => |page| page,
        .failure => |failure| {
            var bytes: [256]u8 = undefined;
            var diagnostic = std.Io.File.stderr().writerStreaming(init.io, &bytes);
            try std.json.Stringify.value(.{ .status = failure.status, .type = failure.diagnostic.type.slice(), .code = failure.diagnostic.code.slice() }, .{}, &diagnostic.interface);
            try diagnostic.interface.writeAll("\n");
            try diagnostic.interface.flush();
            return readFailureError(failure);
        },
    };
}

fn sinceArgument(text: []const u8) error{InvalidSince}!protocol.SinceToken {
    return protocol.SinceToken.parse(text) catch {
        _ = @import("stderr.zig").write("rui: --since takes the since value of an earlier rui session list, unchanged.\n");
        return error.InvalidSince;
    };
}

fn writeSearchText(out: *std.Io.Writer, text: []const u8) !void {
    var safe: @import("TerminalText.zig") = .{ .mode = .line };
    try safe.feed(out, text);
    try safe.finish(out);
}

test "session search human text escapes terminal controls" {
    var storage: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    try writeSearchText(&out, "name\x1b[31m\nnext");
    try std.testing.expectEqualStrings("name\\x1b[31m\\nnext", out.buffered());
}

fn readDiagnostics(init: std.process.Init, command: cli_args.Command, parsed: *const cli_args.Parsed) !void {
    const wire = @import("diagnostic_wire.zig");
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    const paths = try client.resolveClientPaths(init.io, store);
    const identity = paths.store_identity.slice();
    const query = try @import("session_read_arguments.zig").diagnostics(command, parsed, identity);
    const reply = (client.Requests{ .io = init.io }).diagnosticsAt(&paths, &query) catch |err| return readTransportFailureAt(init.io, &paths, err);
    const page = switch (reply) {
        .page => |page| page,
        .failure => |failure| {
            if (failure.status == 409 and failure.diagnostic.type.eql("activity_unavailable") and failure.diagnostic.code.eql("DiagnosticsUnavailable")) {
                stderr.diagnosticBytes("rui: Diagnostics unavailable. Check the Store and Session, then list diagnostics again.\n");
                recordExit(.refused);
                return error.CallerFailure;
            }
            if (failure.status == 503 and failure.diagnostic.type.eql("busy")) return error.HostBusy;
            if (failure.diagnostic.code.eql("SessionDamaged")) {
                stderr.diagnosticBytes("rui: This Session is damaged. Rui couldn't read its diagnostics.\n");
                recordExit(.unclassified);
            } else if (failure.instanceChanged()) {
                stderr.diagnosticBytes("rui: The Host changed while reading diagnostics. Run the command again.\n");
                recordExit(.later);
            } else {
                stderr.diagnosticBytes(if (failure.fenced() or failure.err() == error.CanonicalStoreFailure)
                    "rui: Rui couldn't read diagnostics from the Store. Check the Host status for this Store.\n"
                else
                    "rui: The Host couldn't provide diagnostics for this Session.\n");
                recordExit(.unclassified);
            }
            return error.CallerFailure;
        },
    };
    if (parsed.has("json")) {
        var output: JsonOutput = undefined;
        const writer = output.init(init.io, .stdout);
        wire.writeRows(writer, page.rows[0..page.count], page.next) catch |err| return output.failure(err);
        writer.writeByte('\n') catch |err| return output.failure(err);
        try output.finish();
        return;
    }
    var buffer: [protocol.content_window_bytes]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const writer = &output.interface;
    if (page.count == 0 and page.next == null) try writer.writeAll("No matching diagnostic was recorded.\n");
    for (page.rows[0..page.count]) |row| {
        try @import("failure_presentation.zig").describe(row, .{}).write(writer, .cli);
        try writer.writeByte('\n');
    }
    if (page.next) |cursor| try writer.print("Continue with --cursor {s}\n", .{cursor.slice()});
    try writer.flush();
}

fn searchSessions(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const request = try @import("session_read_arguments.zig").search(parsed);
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    const file = try renderScratch(init);
    defer file.close(init.io);
    var buffer: client.ReplyBuffer = .{};
    const reply = (client.Requests{ .io = init.io }).searchSessions(store, &request, file, &buffer) catch |err| return readTransportFailure(init.io, store, err);
    const page = switch (try protocol_reply.SessionSearchReply.decode(init.io, file, reply)) {
        .page => |page| page,
        .failure => |failure| {
            try writeCommandReply(init.io, reply.command, .stderr, .read);
            return readFailureError(failure);
        },
    };
    if (parsed.has("json")) {
        var output: JsonOutput = undefined;
        const writer = output.init(init.io, .stdout);
        @import("session_search_reply.zig").writePage(writer, &page) catch |err| return output.failure(err);
        writer.writeByte('\n') catch |err| return output.failure(err);
        try output.finish();
    } else {
        var output_buffer: [protocol.content_window_bytes]u8 = undefined;
        var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
        if (page.status != .ready) try output.interface.print("{t}\n", .{page.status});
        for (page.hits[0..page.count]) |hit| {
            try output.interface.print("{s} {d}.{d} {t} ", .{ hit.session.slice(), hit.position, hit.ordinal, hit.kind });
            if (hit.session_label) |label| try writeSearchText(&output.interface, label.slice());
            if (hit.archived) try output.interface.writeAll(" [archived]");
            try output.interface.writeAll("\n  ");
            try writeSearchText(&output.interface, hit.witnesses[0].snippet.slice());
            try output.interface.writeByte('\n');
        }
        if (page.next) |next| {
            try output.interface.writeAll("Next: ");
            try writeSearchText(&output.interface, next.slice());
            try output.interface.writeByte('\n');
        }
        try output.interface.flush();
    }
}

fn sessions(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    const since = if (parsed.get("since")) |text| try sinceArgument(text) else null;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try selectedStore(init, parsed.get("store"), &selected_buffer);
    var traversal = protocol_reply.SessionTraversal.init(since);
    const scratch = try renderScratch(init);
    defer scratch.close(init.io);
    var rows_buffer: [protocol.content_window_bytes]u8 = undefined;
    var rows = scratch.writer(init.io, &rows_buffer);
    const archive: protocol.SessionArchiveFilter = if (parsed.has("archived")) .archived else if (parsed.has("include-archived")) .all else .active;
    while (try sessionPage(init, store, archive, &traversal, &rows)) {}
    try rows.end();
    var output: JsonOutput = undefined;
    const writer = output.init(init.io, .stdout);
    writer.writeAll("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_list\",\"sessions\":[") catch |err| return output.failure(err);
    var window: [protocol.content_window_bytes]u8 = undefined;
    var offset: u64 = 0;
    while (offset < rows.pos) {
        const count = try scratch.readPositionalAll(init.io, window[0..@intCast(@min(rows.pos - offset, window.len))], offset);
        if (count == 0) return error.TruncatedResult;
        writer.writeAll(window[0..count]) catch |err| return output.failure(err);
        offset += count;
    }
    var token: [protocol.SinceToken.max_bytes]u8 = undefined;
    writer.print("],\"delta\":\"{t}\",\"since\":\"{s}\",\"next\":null}}\n", .{ traversal.delta, traversal.since.?.format(&token) }) catch |err| return output.failure(err);
    try output.finish();
}

fn requests(init: std.process.Init) !void {
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = try requestDirectory(init, &path);
    var dir = std.Io.Dir.cwd().openDir(init.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return std.Io.File.stdout().writeStreamingAll(init.io, "[]\n"),
        else => return err,
    };
    defer dir.close(init.io);
    try request_record.privateDirectory((try dir.stat(init.io)).permissions.toMode());
    var bytes: [protocol.content_window_bytes]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &bytes);
    try output.interface.writeByte('[');
    var first = true;
    var iterator = dir.iterate();
    while (try iterator.next(init.io)) |entry| {
        const handle = request_record.listed(entry.kind == .file, entry.name) orelse continue;
        if (!first) try output.interface.writeByte(',');
        try std.json.Stringify.value(handle, .{}, &output.interface);
        first = false;
    }
    try output.interface.writeAll("]\n");
    try output.flush();
}

fn recover(init: std.process.Init, parsed: *const cli_args.Parsed) !void {
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const saved: client.SavedRecord = if (parsed.positional) |handle|
        .{ .generated = .{ .directory = try requestDirectory(init, &directory_buffer), .handle = handle } }
    else blk: {
        const store = parsed.get("store").?;
        const kind = parseRetryName(parsed.get("kind").?) orelse return error.InvalidOptionValue;
        break :blk .{ .explicit = .{ .store = store, .record = parsed.get("record").?, .kind = kind } };
    };
    var captured = try client.openCaptured(init.io, saved);
    const replay = captured.replay;
    var buffer: client.ReplyBuffer = .{};
    const reply = blk: {
        defer captured.close(init.io);
        var step: ?client.Step = null;
        break :blk try takeReply(&step, (client.Requests{ .io = init.io }).sendCaptured(&captured, .{ .map = init.environ_map }, &buffer), &captured);
    };
    try writeMutationReply(init.io, reply, .json, replay);
}

fn parseRetryName(name: []const u8) ?protocol.CommandKind {
    return cli_value.commandKind(std.meta.stringToEnum(cli_value.RecoveryKind, name) orelse return null);
}

fn retryName(comptime kind: protocol.CommandKind) []const u8 {
    inline for (comptime std.enums.values(cli_value.RecoveryKind)) |value| {
        if (cli_value.commandKind(value) == kind) return @tagName(value);
    }
    unreachable;
}

test "recover accepts only the hyphenated spelling of each command kind" {
    inline for (comptime std.enums.values(protocol.CommandKind)) |kind|
        try std.testing.expectEqual(@as(?protocol.CommandKind, kind), parseRetryName(comptime retryName(kind)));
    inline for (.{ "session_stop", "model_interruption", "permission_decision", "Message", "", "configure-" }) |name|
        try std.testing.expectEqual(@as(?protocol.CommandKind, null), parseRetryName(name));
}

fn showResult(init: std.process.Init, requester: client.Requests, saved: *const protocol_reply.MessageAddress) !void {
    const observed = try checkedObservation(init.io, requester.observeMessage(null, saved) catch |err| return readTransportFailure(init.io, saved.store.slice(), err), saved.key.slice());
    const state = observed.state.?;
    var line: [256]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "admitted: {s}\nresult: {s}\n", .{ @tagName(observed.status), @tagName(state) }));
    if (observed.failureCode()) |code| try writeSafeField(init.io, "code: ", code);
    if (state != .completed) return;
    var read_buffer: client.ReplyBuffer = .{};
    var output_buffer: [protocol.content_window_bytes]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    var renderer: AnswerRenderer = .{ .out = &output.interface, .home = init.environ_map.get("HOME") orelse "", .colour = terminal.Environment.read(init.environ_map).colour() };
    const answer = blk: {
        errdefer _ = std.c.write(1, "\x1b[0m", 4);
        const answer = requester.readResult(.{ .selected = saved.store.slice() }, saved.key.slice(), &renderer, &read_buffer) catch |err| return readTransportFailure(init.io, saved.store.slice(), err);
        if (answer == .answer) {
            try renderer.finish();
            try output.flush();
        } else _ = std.c.write(1, "\x1b[0m", 4);
        break :blk answer;
    };
    if (answer == .failure) {
        try writeReadFailure(init.io, answer.failure, saved.key.slice(), .stdout);
        return readFailureError(answer.failure);
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}

fn renderScratch(init: std.process.Init) !std.Io.File {
    const path = init.environ_map.get("TMPDIR") orelse "/tmp";
    if (!std.fs.path.isAbsolute(path)) return error.InvalidTemporaryDirectory;
    const dir = try std.Io.Dir.cwd().openDir(init.io, path, .{});
    defer dir.close(init.io);
    return createRenderScratch(init.io, dir, false);
}

fn createRenderScratch(io: std.Io, dir: std.Io.Dir, fail_unlink: bool) !std.Io.File {
    var random: [16]u8 = undefined;
    try std.Io.randomSecure(io, &random);
    var name_buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "rui-render-{s}.tmp", .{std.fmt.bytesToHex(random, .lower)});
    const file = try dir.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    if (fail_unlink) return error.RenderScratchCleanupFailed;
    dir.deleteFile(io, name) catch return error.RenderScratchCleanupFailed;
    return file;
}

const SessionObservation = struct {
    current: protocol_reply.Current,
    file: std.Io.File,
};

fn inspectWorkTo(init: std.process.Init, requester: client.Requests, store: []const u8, session_ref: []const u8, out: *std.Io.Writer) !SessionObservation {
    const file = try renderScratch(init);
    errdefer file.close(init.io);
    var response: client.ReplyBuffer = .{};
    const reply = requester.inspectSession(.{ .selected = store }, session_ref, .current, file, &response) catch |err| return readTransportFailure(init.io, store, err);
    switch (try protocol_reply.CurrentReply.decode(init.io, file, session_ref, reply)) {
        .current => |current| return .{ .current = current, .file = file },
        .unconfigured => return error.SessionNotConfigured,
        .failure => |failure| {
            if (requester.read_failure != null) return requester.failRead(failure);
            try out.writeAll(reply.command.body);
            try out.writeByte('\n');
            return readFailureError(failure);
        },
    }
}

fn checkStore(init: std.process.Init, store: ?[]const u8) !void {
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, store, &selected_buffer);
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var refusal_buffer: [512]u8 = undefined;
    var refusal = std.Io.File.stderr().writerStreaming(init.io, &refusal_buffer);
    const status = try runStoreCheck(init.io, selected, &out.interface, &refusal.interface);
    out.interface.flush() catch return error.Reported;
    refusal.interface.flush() catch return error.Reported;
    if (status == .done) return;
    recordExit(status);
    return error.Reported;
}

fn runStoreCheck(io: std.Io, selected: []const u8, out: *std.Io.Writer, refusal: *std.Io.Writer) !caller_exit.Status {
    const paths = try platform.resolveClientPaths(io, selected);
    if (paths.kind == .mysql) {
        try refusal.writeAll("rui: store check does not connect to a MySQL Store; run rui store check --engine mysql and run its statements through your own client\n");
        return .environment;
    }
    var path_buffer: [platform.max_database_path_bytes + 1:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{paths.database.slice()}, 0) catch return error.InvalidArguments;
    switch (try @import("store.zig").check_run.checkSqlite(path, out, refusal)) {
        .checked => |result| {
            if (result.breaking == 0) return .done;
            try refusal.print("rui: store check: {d} of {d} rules and references are broken by {d} rows\n", .{ result.breaking, result.checked, result.rows });
            return .refused;
        },
        .open_failed => try refusal.writeAll("rui: store check could not open the Store's SQLite file read-only; stop the Host first\n"),
        .check_failed => try refusal.writeAll("rui: store check could not run a statement; the Store file is damaged or not a Rui Store\n"),
        .format_mismatch => {},
    }
    return .environment;
}

test "SH-186 store check reads the Store its saved placement names, reports a broken one and refuses a MySQL one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &memory, .gpa = gpa, .io = io, .environ_map = &environment, .preopens = .empty };
    const check_run = @import("store.zig").check_run;
    var clean_tmp = std.testing.tmpDir(.{});
    defer clean_tmp.cleanup();
    const clean_file = try check_run.storeFileForTesting(&clean_tmp, io, @import("store.zig").schema_version, false);
    defer gpa.free(clean_file);
    var broken_tmp = std.testing.tmpDir(.{});
    defer broken_tmp.cleanup();
    const broken_file = try check_run.storeFileForTesting(&broken_tmp, io, @import("store.zig").schema_version, true);
    defer gpa.free(broken_file);
    const broken_lines = check_run.broken_row_lines;
    for ([_][]const u8{ "default", "moved", "mysql" }) |kind| {
        errdefer std.debug.print("placement {s}\n", .{kind});
        const dir = try std.fs.path.join(arena, &.{ tmp.root[0..tmp.root_len], kind });
        const data = try std.fs.path.join(arena, &.{ dir, "data" });
        var failure: start_report.Failure = undefined;
        try host_start.savedEdit(init, dir, "providers", "{}", &failure);
        const moved = std.mem.eql(u8, kind, "moved");
        if (moved) try host_start.savedEdit(init, dir, "store.sqlite.dir", data, &failure);
        if (std.mem.eql(u8, kind, "mysql")) try host_start.savedEdit(init, dir, "store.mysql.url", "env:PR5B_NEVER_RESOLVE_LOGIN", &failure);
        if (moved) (try std.Io.Dir.cwd().createDirPathOpen(io, data, .{ .permissions = .fromMode(0o700) })).close(io);
        const decoy = try std.fs.path.join(arena, &.{ dir, "rui.sqlite3" });
        if (!std.mem.eql(u8, kind, "mysql")) try std.Io.Dir.copyFileAbsolute(broken_file, decoy, io, .{});
        if (moved) try std.Io.Dir.copyFileAbsolute(clean_file, try std.fs.path.join(arena, &.{ data, "rui.sqlite3" }), io, .{});
        var out_buffer: [1024]u8 = undefined;
        var refusal_buffer: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buffer);
        var refusal: std.Io.Writer = .fixed(&refusal_buffer);
        const status = try runStoreCheck(io, dir, &out, &refusal);
        if (std.mem.eql(u8, kind, "default")) {
            try std.testing.expectEqual(caller_exit.Status.refused, status);
            try std.testing.expectEqualStrings(broken_lines, out.buffered());
        } else if (moved) {
            try std.testing.expectEqual(caller_exit.Status.done, status);
            try std.testing.expectEqualStrings("", out.buffered());
            try std.testing.expectEqualStrings("", refusal.buffered());
        } else {
            try std.testing.expectEqual(caller_exit.Status.environment, status);
            try std.testing.expectEqualStrings("", out.buffered());
            try std.testing.expect(std.mem.indexOf(u8, refusal.buffered(), "MySQL") != null);
        }
    }
}

fn inspectAction(init: std.process.Init, requester: client.Requests, store: ?[]const u8, reference: []const u8, target: u64) !void {
    const io = init.io;
    var selected_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const selected = try selectedStore(init, store, &selected_buffer);
    const file = try renderScratch(init);
    defer file.close(io);
    var buffer: client.ReplyBuffer = .{};
    const call = requester.readActionCallId(.{ .selected = selected }, reference, target, file, &buffer) catch |err| return readTransportFailure(io, selected, err);
    if (call == .command) {
        try writeCommandReply(io, call.command, .stdout, .read);
        return error.ActionReadFailed;
    }
    const call_bytes = call.answer.bytes;
    const arguments = requester.readActionArguments(.{ .selected = selected }, reference, target, file, &buffer) catch |err| return readTransportFailure(io, selected, err);
    if (arguments == .command) {
        try writeCommandReply(io, arguments.command, .stdout, .read);
        return error.ActionReadFailed;
    }
    var line: [96]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&line, "{{\"action\":\"{d}\",\"call_id\":\"", .{target}));
    try writeJsonFileAt(io, file, 0, call_bytes, true);
    try std.Io.File.stdout().writeStreamingAll(io, "\",\"arguments\":\"");
    try writeJsonFileAt(io, file, call_bytes, arguments.answer.bytes, true);
    return std.Io.File.stdout().writeStreamingAll(io, "\"}\n");
}

fn writeJsonFileAt(io: std.Io, file: std.Io.File, start: u64, length: u64, escape_unicode: bool) !void {
    var output_buffer: [protocol.content_window_bytes]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    var chunk: [protocol.content_window_bytes + 3]u8 = undefined;
    var offset: u64 = 0;
    var carry: usize = 0;
    while (offset < length) {
        const n = try file.readPositionalAll(io, chunk[carry..][0..@intCast(@min(length - offset, chunk.len - carry))], start + offset);
        if (n == 0) return error.TruncatedResult;
        offset += n;
        const available = carry + n;
        var complete = available;
        if (escape_unicode and offset < length) {
            const lead = utf8_validation.scalarStart(chunk[0..available], available - 1);
            const width = try std.unicode.utf8ByteSequenceLength(chunk[lead]);
            if (lead + width > available) complete = lead;
        }
        try std.json.Stringify.encodeJsonStringChars(chunk[0..complete], .{ .escape_unicode = escape_unicode }, &writer.interface);
        carry = available - complete;
        std.mem.copyForwards(u8, chunk[0..carry], chunk[complete..available]);
    }
    if (carry != 0) return error.TruncatedResult;
    try writer.flush();
}

const resource_list = blk: {
    var list: []const u8 = "";
    for (std.meta.tags(cli_args.Resource), 0..) |resource, index| list = list ++ (if (index == 0) "" else ", ") ++ @tagName(resource);
    break :blk list;
};

const usage_text =
    \\usage:
    \\  rui [--store PATH] [--connection chatgpt] [--model MODEL]
    \\    Create a fresh live terminal conversation in the current directory. Bash runs
    \\    without asking by default. Enter Message text in the terminal editor.
    \\    Open Settings > Keys for the key list.
    \\  rui RESOURCE --help
    \\
++ "    Resources: " ++ resource_list ++ ".\n" ++
    \\  rui RESOURCE COMMAND --help
    \\    Installed operation help owns exact options. Help needs no Host or credentials.
    \\  rui profile status | enable [--limit-mib N | --memory] | disable | read [--last N] | memory [--last N] | clear
    \\  rui upgrade [--check] [--store PATH]
    \\    Check/install published stable; restart every eligible running same-user Host.
    \\  rui --version
    \\    Print the release version and source revision.
    \\
    \\For agents and scripts, session start creates a Session with its first Message;
    \\session send addresses an existing ID. Both read exact Message text from stdin
    \\and return on admission, not completion. Set instructions separately using
    \\session configure --instructions - with instructions on stdin.
    \\Reads observe once; request wait polls the original request until ended or needing
    \\permission; request read-result streams only the original saved answer.
    \\Mutation receipts and metadata are JSON. Diagnostics use stderr.
    \\Non-interactive calls never implicitly start a Host or sign in. Administration is explicit.
    \\After uncertainty, inspect or recover the original handle or record, never a new key.
    \\A nonzero exit can follow acceptance. Inspection never admits work; recovery can.
    \\Exit statuses: 0 done; 1 unclassified failure, read stderr;
    \\  2 invalid fresh invocation, nothing sent; 3 saved refusal;
    \\  4 admission unconfirmed: rui request recover HANDLE, never resubmit;
    \\  5 retry unchanged later; 6 repair environment, retry unchanged.
    \\Multiple outcomes choose: 4 > 1 > 6 > 5 > 3 > 2 > 0.
    \\Store selection: --store, saved defaults, then HOME/.local/share/rui/store.
    \\Generated captures: HOME/.config/rui/requests. Use explicit --record and --key
    \\to retain a pre-known identity even if every notice and receipt is lost.
    \\
;

fn usage() error{InvalidArguments} {
    return error.InvalidArguments;
}

test "post-command hold signals only after work and exits on release" {
    const ready = try testPipe();
    defer closeDescriptor(ready[0]);
    const release = try testPipe();
    defer closeDescriptor(release[1]);
    const thread = try std.Thread.spawn(.{}, postCommandHoldDescriptors, .{ ready[1], release[0] });

    var signal: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(ready[0], &signal, signal.len));
    try std.testing.expectEqual(@as(u8, 1), signal[0]);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(release[1], &[_]u8{1}, 1));
    thread.join();
}

test "post-command hold reports release-pipe cleanup" {
    const ready = try testPipe();
    defer closeDescriptor(ready[0]);
    const release = try testPipe();
    closeDescriptor(release[1]);
    try std.testing.expectError(error.PostCommandHoldClosed, postCommandHoldDescriptors(ready[1], release[0]));
}

test "render scratch has no named payload and refuses failed unlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try createRenderScratch(io, tmp.dir, false);
    defer file.close(io);
    try file.writeStreamingAll(io, "private answer");
    var directory = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    try std.testing.expect((try iterator.next(io)) == null);

    try std.testing.expectError(error.RenderScratchCleanupFailed, createRenderScratch(io, tmp.dir, true));
    iterator = directory.iterate();
    const abandoned = (try iterator.next(io)).?;
    try std.testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile(io, abandoned.name, .{})).size);
}

fn testPipe() ![2]std.posix.fd_t {
    var descriptors: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&descriptors) != 0) return error.TestPipeFailed;
    return descriptors;
}

fn closeDescriptor(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

const LaunchFixture = struct {
    const Scenario = enum { success, os_error, refusal, settings_refusal, timeout, missing_key, already_ready, incompatible, closed, full, identity, competitor, competitor_pending, competitor_absent, competitor_died, access, interrupted, migration_success, migration_timeout, migration_both, migration_eof, migration_final };
    scenario: Scenario,
    launches: usize = 0,
    observations: usize = 0,
    reads: usize = 0,
    pauses: usize = 0,
    clock: i96 = 0,
    startup_fd: c_int = -1,
    openai: bool = true,
    codex_route: protocol.Route = .chatgpt_device,
    chatgpt: bool = false,
    store_identity: ?[]const u8 = null,
    assignments: usize = 0,
    report_fd: c_int = -1,
    report_reads: usize = 0,
    deadline_valid: bool = true,
    migrated_deadline: ?i96 = null,
    migration_announced: bool = false,
    output: ?std.Io.File = null,
    terminal: bool = false,
    live_checks: usize = 0,
    live_output_valid: bool = true,
    exact_identity: bool = true,
    delay_refusal: bool = false,
    const migrating = "rui: backing up and migrating " ++ HostStartupWait.migrating_tag;
    const migrated = "rui: migrated " ++ HostStartupWait.migrated_tag;
    const refusal = "Store needs a compatible Rui: observed schema 200, supported schema 199. [store_format_unsupported]\n";
    const identity = "Store identity differs. [store_identity_mismatch]\n";
    const competitor = "Another Host owns this Store. [store_locked]\n";
    const note = "startup notice after readiness\n";

    fn ops(self: *LaunchFixture) host_start.Ops {
        return .{ .context = self, .observe = LaunchFixture.observe, .launch = LaunchFixture.launch, .verify = LaunchFixture.verify, .read = LaunchFixture.read, .now = LaunchFixture.now, .pause = LaunchFixture.pause };
    }
    fn cast(raw: ?*anyopaque) *LaunchFixture {
        return @ptrCast(@alignCast(raw.?));
    }
    fn observe(raw: ?*anyopaque, _: std.Io, paths: *const platform.Paths, until: ?i128) protocol_reply.HostStatus {
        const self = cast(raw);
        self.observations += 1;
        if (until) |deadline| {
            const expected = self.migrated_deadline orelse if (self.migration_announced) self.clock - std.time.ns_per_s + HostStartupWait.readiness_ns else HostStartupWait.readiness_ns;
            self.deadline_valid = self.deadline_valid and deadline == expected;
        }
        if (self.scenario == .access) return .access_failure;
        if (self.scenario == .incompatible) return .incompatible;
        const ready = self.scenario == .already_ready or (self.launches != 0 and switch (self.scenario) {
            .success, .missing_key, .competitor, .migration_final => true,
            .competitor_pending => self.reads >= 2,
            .migration_success => self.reads >= 21,
            .migration_both => self.reads >= 2,
            else => false,
        });
        if (!ready) return if (self.scenario == .competitor_died and self.launches != 0 and self.reads == 1) .owned_unavailable else .unavailable;
        var store = paths.store_identity;
        if (self.store_identity) |value| store.set(value) catch unreachable;
        return .{ .ready = .{ .store = store, .instance = @splat(1), .active_capacity = 4, .started_at = 1, .custody_occupied = 0, .paused = false, .capabilities = .{ .bash = true, .connections = protocol.connectionsOfRoutes(.{ .codex = self.codex_route, .openai = if (self.openai and (self.launches != 0 or self.scenario == .already_ready)) .key_file else .unserved, .chatgpt = if (self.chatgpt) .chatgpt_plan else .unserved }) } } };
    }
    fn verify(raw: ?*anyopaque, _: std.Io, _: *const platform.Paths, pid: c_int, started: u64, _: []const u8, _: ?i128, _: *protocol_reply.HostInfoFacts) bool {
        return cast(raw).exact_identity and cast(raw).scenario != .competitor and pid == 42 and started == 12;
    }
    fn launch(raw: ?*anyopaque, _: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, argc: usize, _: c_int, fd: *c_int, report_fd: *c_int, pid: *c_int, started: *c_ulonglong) c_int {
        pid.* = 42;
        started.* = 12;
        const self = cast(raw);
        self.launches += 1;
        std.debug.assert(argc >= 5 and (argc - 5) % 2 == 0);
        std.debug.assert(std.mem.eql(u8, std.mem.span(argv[1].?), "host"));
        std.debug.assert(std.mem.eql(u8, std.mem.span(argv[2].?), "serve"));
        std.debug.assert(std.mem.eql(u8, std.mem.span(argv[3].?), "--store"));
        var at: usize = 5;
        while (at < argc) : (at += 2) {
            if (std.mem.eql(u8, std.mem.span(argv[at].?), "--" ++ settings_handoff.input_option)) continue;
            std.debug.assert(std.mem.eql(u8, std.mem.span(argv[at].?), "--set"));
            self.assignments += 1;
        }
        report_fd.* = std.c.dup(2);
        std.debug.assert(report_fd.* >= 0);
        self.report_fd = report_fd.*;
        fd.* = std.c.dup(2);
        std.debug.assert(fd.* >= 0);
        self.startup_fd = fd.*;
        return if (self.scenario == .os_error) 13 else 0;
    }
    fn read(raw: ?*anyopaque, fd: c_int, bytes: []u8) isize {
        const self = cast(raw);
        if (fd == self.report_fd) {
            self.report_reads += 1;
            if (self.delay_refusal) return -@as(isize, @backingInt(std.posix.E.AGAIN));
            if (self.report_reads != 1) return 0;
            const failure: ?start_report.Failure = switch (self.scenario) {
                .settings_refusal => .init(.settings_invalid, "invalid test setting"),
                .competitor, .competitor_pending, .competitor_absent, .competitor_died => .init(.store_locked, "another Host owns this Store"),
                else => null,
            };
            if (failure) |value| {
                var buffer: [start_report.max_line_bytes]u8 = undefined;
                const line = start_report.line(&value, &buffer);
                @memcpy(bytes[0..line.len], line);
                return @intCast(line.len);
            }
            return 0;
        }
        self.reads += 1;
        if (self.delay_refusal and self.scenario == .competitor) return -@as(isize, @backingInt(std.posix.E.AGAIN));
        switch (self.scenario) {
            .migration_success, .migration_timeout, .migration_both, .migration_eof, .migration_final => {
                const text: []const u8 = switch (self.scenario) {
                    .migration_success, .migration_timeout => switch (self.reads) {
                        1 => "rui: backing up and migrating [store_",
                        2 => "migrating]\n",
                        20 => migrated,
                        else => return -@as(isize, @backingInt(std.posix.E.AGAIN)),
                    },
                    .migration_both => if (self.reads == 1) migrating ++ migrated else return -@as(isize, @backingInt(std.posix.E.AGAIN)),
                    .migration_eof => if (self.reads == 1) migrating else return 0,
                    .migration_final => if (self.reads == 2) migrating else return -@as(isize, @backingInt(std.posix.E.AGAIN)),
                    else => unreachable,
                };
                if (self.scenario != .migration_final) self.migration_announced = self.reads >= (if (self.scenario == .migration_success or self.scenario == .migration_timeout) @as(usize, 2) else 1);
                if (std.mem.indexOf(u8, text, HostStartupWait.migrated_tag) != null) self.migrated_deadline = self.clock + HostStartupWait.readiness_ns;
                @memcpy(bytes[0..text.len], text);
                return @intCast(text.len);
            },
            else => {},
        }
        if (self.scenario == .timeout or self.scenario == .interrupted) return -@as(isize, @backingInt(std.posix.E.AGAIN));
        if (self.scenario == .closed) return 0;
        if (self.scenario == .full and self.reads == 1) {
            @memset(bytes, 'x');
            return @intCast(bytes.len);
        }
        if (self.reads == 1 and (self.scenario == .success or self.scenario == .missing_key)) return -@as(isize, @backingInt(std.posix.E.AGAIN));
        const text = switch (self.scenario) {
            .refusal => if (self.reads == 1) refusal else "",
            .identity => if (self.reads == 1) identity else "",
            .competitor, .competitor_pending, .competitor_absent, .competitor_died => if (self.reads == 1) competitor else "",
            .success, .missing_key => if (self.reads == 2) note else "",
            else => "",
        };
        const length = @min(bytes.len, text.len);
        @memcpy(bytes[0..length], text[0..length]);
        return @intCast(length);
    }
    fn now(raw: ?*anyopaque, _: std.Io) i96 {
        const self = cast(raw);
        const at = self.clock;
        self.clock += std.time.ns_per_s;
        return at;
    }
    fn pause(raw: ?*anyopaque, _: std.Io, _: u64) !void {
        const self = cast(raw);
        self.pauses += 1;
        if (self.migration_announced) if (self.output) |file| {
            var bytes: [8192]u8 = undefined;
            const length = try file.readPositionalAll(std.testing.io, &bytes, 0);
            self.live_checks += 1;
            self.live_output_valid = self.live_output_valid and std.mem.count(u8, bytes[0..length], HostStartupWait.migrating_tag) == @intFromBool(self.terminal);
        };
        if (self.scenario == .interrupted) return error.Cancelled;
    }
};

test "Host launch owner returns one result for terminal and screen across its whole outcome domain" {
    const saved_status = exit_status;
    defer exit_status = saved_status;
    const Case = struct { scenario: LaunchFixture.Scenario, kind: ?Overview.HostLaunch.Failure.Kind = null, err: ?anyerror = null, words: []const u8 = "", terminal: []const u8 = "", success: bool = false, typed: bool = false };
    const cases = [_]Case{
        .{ .scenario = .success, .success = true, .terminal = LaunchFixture.note },
        .{ .scenario = .migration_success, .success = true, .terminal = LaunchFixture.migrating },
        .{ .scenario = .migration_timeout, .kind = .readiness_timeout, .err = error.HostReadinessUnconfirmed, .words = "start timed out", .terminal = LaunchFixture.migrated },
        .{ .scenario = .migration_both, .success = true, .terminal = LaunchFixture.migrated },
        .{ .scenario = .migration_eof, .kind = .child_refused, .err = error.HostStartupFailed, .words = "refused to start", .terminal = LaunchFixture.migrating },
        .{ .scenario = .migration_final, .success = true, .terminal = LaunchFixture.migrating },
        .{ .scenario = .os_error, .kind = .os_launch, .err = error.HostLaunchFailed, .words = "could not start", .terminal = "OS error 13" },
        .{ .scenario = .refusal, .kind = .store_format, .err = error.HostStartupFailed, .words = "needs a compatible Rui", .terminal = LaunchFixture.refusal },
        .{ .scenario = .timeout, .kind = .readiness_timeout, .err = error.HostReadinessUnconfirmed, .words = "start timed out", .terminal = "readiness unconfirmed after 10 seconds" },
        .{ .scenario = .missing_key, .success = true, .terminal = LaunchFixture.note },
        .{ .scenario = .already_ready, .success = true },
        .{ .scenario = .closed, .kind = .child_closed, .err = error.HostStartupFailed, .words = "quit on start", .terminal = "Child closed its startup channel" },
        .{ .scenario = .full, .kind = .startup_full, .err = error.HostReadinessUnconfirmed, .words = "start unconfirmed", .terminal = "Startup output reached 8 KiB" },
        .{ .scenario = .identity, .kind = .store_identity, .err = error.StoreIdentityMismatch, .words = "not the same Store", .terminal = LaunchFixture.identity },
        .{ .scenario = .competitor, .success = true },
        .{ .scenario = .competitor_pending, .success = true },
        .{ .scenario = .competitor_absent, .kind = .child_refused, .err = error.HostStartupFailed, .words = "refused to start", .terminal = "another Host owns this Store", .typed = true },
        .{ .scenario = .competitor_died, .kind = .child_refused, .err = error.HostStartupFailed, .words = "refused to start", .terminal = "another Host owns this Store", .typed = true },
        .{ .scenario = .access, .kind = .store_access, .err = error.StoreAccessFailed, .words = "can't read Store" },
        .{ .scenario = .interrupted, .kind = .interrupted, .err = error.Cancelled, .words = "start interrupted" },
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory = try tmp.dir.createDirPathOpen(io, "store", .{ .permissions = .fromMode(0o700) });
    defer directory.close(io);
    var store_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store_length = try directory.realPath(io, &store_buffer);
    const store = store_buffer[0..store_length];
    for (cases) |case| for (std.enums.values(enum { owner, screen, terminal, quiet })) |surface| {
        errdefer std.debug.print("scenario={s} caller={s}\n", .{ @tagName(case.scenario), @tagName(surface) });
        var environment = std.process.Environ.Map.init(std.testing.allocator);
        defer environment.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var init: std.process.Init = undefined;
        init.io = io;
        init.gpa = std.testing.allocator;
        init.arena = &arena;
        init.environ_map = &environment;
        var fixture: LaunchFixture = .{ .scenario = case.scenario };
        const stdout = try tmp.dir.createFile(io, "stdout", .{ .read = true });
        defer stdout.close(io);
        const stderr_file = try tmp.dir.createFile(io, "stderr", .{ .read = true });
        defer stderr_file.close(io);
        fixture.output = stderr_file;
        fixture.terminal = surface == .terminal or surface == .quiet;
        var summary: ?Overview.HostLaunch = null;
        var terminal_error: ?anyerror = null;
        {
            const saved_stdout = std.c.dup(1);
            if (saved_stdout < 0) return error.TestDupFailed;
            defer closeDescriptor(saved_stdout);
            const saved_stderr = std.c.dup(2);
            if (saved_stderr < 0) return error.TestDupFailed;
            defer closeDescriptor(saved_stderr);
            if (std.c.dup2(stdout.handle, 1) != 1) return error.TestRedirectFailed;
            defer std.debug.assert(std.c.dup2(saved_stdout, 1) == 1);
            if (std.c.dup2(stderr_file.handle, 2) != 2) return error.TestRedirectFailed;
            defer std.debug.assert(std.c.dup2(saved_stderr, 2) == 2);
            switch (surface) {
                .owner => {
                    var result: HostLaunchResult = .failed(.setup, error.HostLaunchFailed);
                    launchHost(init, .{ .dir = store, .assignments = &.{"tools.bash.timeoutMs=1000"} }, fixture.ops(), null, &result);
                    summary = result.summary();
                    if (case.typed) {
                        try std.testing.expectEqual(.store_locked, result.outcome.failed.detail.refusal.code);
                        try std.testing.expectEqual(.store_locked, summary.?.failed.refusal.?.code);
                        try std.testing.expectEqualStrings("another Host owns this Store", result.outcome.failed.detail.refusal.message.slice());
                        try std.testing.expect(fixture.clock >= HostStartupWait.readiness_ns);
                        try std.testing.expectEqual(fixture.reads + 1, fixture.observations);
                    }
                    if (case.scenario == .competitor_pending) {
                        try std.testing.expect(result.outcome == .ready);
                        try std.testing.expect(result.outcome.ready.adopted);
                        try std.testing.expect(fixture.pauses > 0);
                        try std.testing.expectEqual(fixture.reads, fixture.observations);
                    }
                    if (fixture.migrated_deadline != null) {
                        try std.testing.expect(result.wait.?.phase == .migrated);
                        try std.testing.expectEqual(fixture.migrated_deadline.?, result.wait.?.phase.migrated);
                        try std.testing.expect(std.mem.indexOf(u8, result.startup(), HostStartupWait.migrating_tag) != null);
                        try std.testing.expect(std.mem.indexOf(u8, result.startup(), HostStartupWait.migrated_tag) != null);
                    }
                    if (case.scenario == .migration_eof or case.scenario == .migration_final) try std.testing.expect(result.wait.?.phase == .migrating);
                    if (case.scenario == .full) try std.testing.expectEqual(@as(usize, 8192), result.startup_len);
                    if (case.scenario == .refusal) try std.testing.expectEqualStrings(LaunchFixture.refusal, result.startup());
                    if (case.scenario == .success) try std.testing.expectEqualStrings(LaunchFixture.note, result.startup());
                },
                .screen => summary = startOverviewHostUsing(init, store, fixture.ops()),
                .terminal, .quiet => if (startHostRequest(init, .{ .dir = store, .assignments = &.{"tools.bash.timeoutMs=1000"} }, surface == .quiet, fixture.ops())) |facts| {
                    try std.testing.expectEqualStrings(store, facts.store.slice());
                } else |err| {
                    terminal_error = err;
                },
            }
        }
        try std.testing.expect(fixture.deadline_valid);
        try std.testing.expectEqual(true, fixture.live_output_valid);
        if (case.scenario == .migration_success or case.scenario == .migration_timeout or case.scenario == .migration_both) try std.testing.expect(fixture.live_checks > 0);
        if (case.scenario == .migration_success or case.scenario == .migration_timeout) try std.testing.expect(fixture.clock > HostStartupWait.readiness_ns);
        if (case.scenario == .migration_timeout) try std.testing.expect(fixture.clock >= fixture.migrated_deadline.?);
        const launches: usize = switch (case.scenario) {
            .already_ready, .access => 0,
            else => 1,
        };
        try std.testing.expectEqual(launches, fixture.launches);
        if (launches != 0) {
            try std.testing.expectEqual(if (surface == .screen) @as(usize, 0) else 1, fixture.assignments);
            try std.testing.expect(std.c.fcntl(fixture.report_fd, std.c.F.GETFD) < 0);
            try std.testing.expect(std.c.fcntl(fixture.startup_fd, std.c.F.GETFD) < 0);
        }
        if (case.scenario == .timeout) try std.testing.expect(fixture.pauses > 0);
        var out: [8192]u8 = undefined;
        const out_length = try stdout.readPositionalAll(io, &out, 0);
        var diagnostics: [16384]u8 = undefined;
        const diagnostic_length = try stderr_file.readPositionalAll(io, &diagnostics, 0);
        const text = diagnostics[0..diagnostic_length];
        if (surface == .terminal or surface == .quiet) {
            const expected_error: ?anyerror = if (case.typed) error.Reported else case.err;
            try std.testing.expectEqual(expected_error, terminal_error);
            try std.testing.expectEqual(case.typed or (case.success and surface == .terminal), out_length != 0);
            if (case.success) {
                if (surface == .terminal) try std.testing.expect(std.mem.indexOf(u8, out[0..out_length], "\"status\":\"ready\"") != null);
                try std.testing.expectEqual(case.scenario == .already_ready or case.scenario == .competitor or case.scenario == .competitor_pending, std.mem.indexOf(u8, text, "running Host keeps its settings") != null);
            }
            if (case.terminal.len != 0) try std.testing.expect(std.mem.indexOf(u8, text, case.terminal) != null);
            if (fixture.migration_announced or case.scenario == .migration_final) try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, HostStartupWait.migrating_tag));
            if (fixture.migrated_deadline != null) try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, HostStartupWait.migrated_tag));
            if (case.scenario == .competitor or case.scenario == .competitor_pending) try std.testing.expect(std.mem.indexOf(u8, text, "store_locked") == null);
        } else {
            try std.testing.expectEqual(@as(usize, 0), out_length);
            try std.testing.expectEqual(@as(usize, 0), diagnostic_length);
            try std.testing.expectEqual(case.success, summary.? == .ready);
            try std.testing.expectEqualStrings(case.words, summary.?.words());
            if (case.kind) |kind| {
                try std.testing.expectEqual(kind, summary.?.failed.kind);
                try std.testing.expectEqual(case.err.?, summary.?.failed.err);
            }
        }
    };
}

test "parser diagnostic hands off its complete line without a smaller format buffer" {
    const descriptors = try testPipe();
    defer closeDescriptor(descriptors[0]);
    {
        defer closeDescriptor(descriptors[1]);
        const saved = std.c.dup(2);
        if (saved < 0) return error.TestRedirectFailed;
        defer closeDescriptor(saved);
        if (std.c.dup2(descriptors[1], 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved, 2) == 2);
        const grammar: [1200]u8 = @splat('a');
        reportParseProblem(.{ .code = .count_malformed, .token = "set", .value = "bad", .accepted = .{ .grammar = &grammar } }, "host", "start", null);
    }
    var bytes: [2048]u8 = undefined;
    const count = std.c.read(descriptors[0], &bytes, bytes.len);
    if (count < 0) return error.TestReadFailed;
    const line = bytes[0..@intCast(count)];
    try std.testing.expect(line.len > 1200);
    try std.testing.expect(std.mem.startsWith(u8, line, "rui host start: --set bad: "));
    try std.testing.expect(std.mem.endsWith(u8, line, "Nothing was captured or sent. [count_malformed]\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
}

test "a saved rejection code this build does not know keeps the answer and says so" {
    const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"configuration_reply\",\"answer\":{\"status\":\"rejected\",\"replayed\":false,\"session\":\"k7m2qx\",\"code\":\"future_cause\",\"missing\":null},\"execution\":{\"status\":\"unavailable\",\"reason\":\"direct_reply_does_not_wait_for_model_processing\"}}";
    var reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = body }, "k7m2qx", .configure);
    try reply.context.store.set("/s");
    try reply.context.key.set("saved");
    reply.context.kind = .configure;
    var storage: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    try writeSavedRejection(&out, reply);
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "rui session configure: Rui saved a rejection whose code this rui build does not know"));
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "[rejection_unrecognized]\n"));
    try std.testing.expectEqual(caller_exit.Status.refused, caller_exit.forCode(.saved_refusal, savedRejectionCode(try reply.answer)));
    out = .fixed(&storage);
    try std.testing.expectError(error.MutationNotAccepted, presentMutationReply(&out, reply, .json));
    try std.testing.expectEqualStrings("{\"context\":{\"store\":\"/s\",\"session\":\"k7m2qx\",\"key\":\"saved\",\"kind\":\"configure\"},\"answer\":{\"status\":\"rejected\",\"replayed\":false,\"session\":\"k7m2qx\",\"code\":\"future_cause\"}}\n", out.buffered());
}

test "native promotion saved refusals keep their catalog code and refused exit" {
    inline for (.{"source_stopped"}) |code| {
        const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"action_background_reply\",\"answer\":{\"status\":\"rejected\",\"replayed\":true,\"session\":\"k7m2qx\",\"action\":\"42\",\"code\":\"" ++ code ++ "\"}}";
        var reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = body }, "k7m2qx", .{ .action_background = 42 });
        try reply.context.store.set("/s");
        try reply.context.key.set("saved");
        reply.context.kind = .action_background;
        var storage: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeSavedRejection(&out, reply);
        try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "rui action background: "));
        try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "[" ++ code ++ "]\n"));
        try std.testing.expectEqual(caller_exit.Status.refused, caller_exit.forCode(.saved_refusal, savedRejectionCode(try reply.answer)));
        out = .fixed(&storage);
        try std.testing.expectError(error.MutationNotAccepted, presentMutationReply(&out, reply, .json));
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"code\":\"" ++ code ++ "\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"replayed\":true") != null);
    }
}

test "saved CLI rejection goldens preserve JSON and explain permission and missing settings" {
    const cases = [_]struct { code: []const u8, session: []const u8, missing: []const u8 = "null", json_missing: []const u8 = "", line: []const u8 }{
        .{ .code = "unsupported_permission_mode", .session = "k7m2qx", .line = "rui session configure: --permission-mode: Rui has no such permission mode. Accepted: ask, bypass. Next: Use one of the accepted values. This rejection was saved and replays as saved; a resend needs a new key. [unsupported_permission_mode]\n" },
        .{ .code = "missing_settings", .session = "", .missing = "[\"workspace\",\"connection\"]", .json_missing = ",\"missing\":[\"workspace\",\"connection\"]", .line = "rui session configure: --workspace, --connection: A new Session is missing a Workspace and a connection. Accepted: a model, a Workspace or parent, and a connection when the Host serves several. Next: Supply each missing setting with its option, a preset or a parent. This rejection was saved and replays as saved; a resend needs a new key. [missing_settings]\n" },
    };
    for (cases) |case| {
        var wire: [1024]u8 = undefined;
        const body = try std.fmt.bufPrint(&wire, "{{\"version\":\"{s}\",\"type\":\"configuration_reply\",\"answer\":{{\"status\":\"rejected\",\"replayed\":true,\"session\":\"{s}\",\"code\":\"{s}\",\"message\":null,\"missing\":{s}}},\"execution\":{{\"status\":\"unavailable\",\"reason\":\"direct_reply_does_not_wait_for_model_processing\"}}}}", .{ protocol.wire_version, case.session, case.code, case.missing });
        var reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = body }, case.session, .configure);
        try reply.context.store.set("/s");
        try reply.context.key.set("saved");
        reply.context.kind = .configure;
        var storage: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeSavedRejection(&out, reply);
        try std.testing.expectEqualStrings(case.line, out.buffered());
        try std.testing.expectEqual(caller_exit.Status.refused, caller_exit.forCode(.saved_refusal, savedRejectionCode(try reply.answer)));
        out = .fixed(&storage);
        try std.testing.expectError(error.MutationNotAccepted, presentMutationReply(&out, reply, .json));
        var expected: [1024]u8 = undefined;
        const json = try std.fmt.bufPrint(&expected, "{{\"context\":{{\"store\":\"/s\",\"session\":\"{s}\",\"key\":\"saved\",\"kind\":\"configure\"}},\"answer\":{{\"status\":\"rejected\",\"replayed\":true,\"session\":\"{s}\",\"code\":\"{s}\"{s}}}}}\n", .{ case.session, case.session, case.code, case.json_missing });
        try std.testing.expectEqualStrings(json, out.buffered());
    }
}

test "CLI read remedies distinguish busy pending and internal failures" {
    const cases = [_]struct { status: u16 = 503, kind: []const u8, code: []const u8, expected: ?caller_exit.Status }{
        .{ .kind = "busy", .code = "ordinary_capacity_exhausted", .expected = .later },
        .{ .kind = "result_unavailable", .code = "result_not_ready", .expected = .later },
        .{ .kind = "invocation_error", .code = "canonical_store_failure", .expected = null },
        .{ .status = 500, .kind = "invocation_error", .code = "canonical_store_failure", .expected = .unclassified },
        .{ .status = 507, .kind = "observation_error", .code = "ReportScratchExhausted", .expected = .unclassified },
        .{ .kind = "result_unavailable", .code = "result_not_found", .expected = null },
    };
    for (cases) |case| {
        var failure: protocol_reply.ReadFailure = .{ .status = case.status, .diagnostic = .{ .type = .{}, .code = .{} } };
        try failure.diagnostic.type.set(case.kind);
        try failure.diagnostic.code.set(case.code);
        try std.testing.expectEqual(case.expected, readFailureStatus(failure));
    }
}

test "stop-all refusal and uncertain recovery golden aggregates to exit four" {
    const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_stop_reply\",\"answer\":{\"status\":\"rejected\",\"replayed\":false,\"session\":\"k7m2qx\",\"code\":\"unknown_session\"},\"completion\":{\"status\":\"unavailable\"}}";
    const reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = body }, "k7m2qx", .session_stop);
    var context: protocol_reply.MutationIdentity = .{ .kind = .session_stop };
    try context.key.set("uncertain-handle");
    var storage: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    try writeSavedRejection(&out, reply);
    try writeUnconfirmed(&out, context, .generated, error.TruncatedResponse);
    try std.testing.expectEqualStrings("rui session stop: --session: No Session with this ID exists in this Store. Accepted: an existing Session ID from rui session list. Next: Select the right --store and an ID from rui session list, or create a Session with rui session start. This rejection was saved and replays as saved; a resend needs a new key. [unknown_session]\nrui: admission not confirmed (internal_unexpected); do not replace uncertain work. Recover it with rui request recover uncertain-handle. Never resubmit with a new key. [reply_unconfirmed]\n", out.buffered());
    const refused = caller_exit.forCode(.saved_refusal, savedRejectionCode(try reply.answer));
    const uncertain = caller_exit.forCode(.unconfirmed, .reply_unconfirmed);
    try std.testing.expectEqual(caller_exit.Status.unconfirmed, refused.merge(uncertain));
    try std.testing.expectEqual(caller_exit.Status.unconfirmed, uncertain.merge(refused));
}

test "CLI inspect selector dependencies give command help rather than tool guidance" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
    const cases = [_][]const []const u8{
        &.{ "--session", "k7m2qx", "--failed-response", "body", "--operation", "1" },
    };
    for (cases) |args| {
        var refusal: cli_args.Refusal = undefined;
        const parsed = try cli_args.Command.session_inspect.definition().parse(args, arena.allocator(), &refusal);
        try std.testing.expectEqual(null, parsed.missing());
        if (inspect(init, &parsed)) |_| return error.ExpectedRefusal else |err| {
            try std.testing.expectEqual(error.InvalidArguments, err);
            const code = caller_error.of(err);
            var bytes: [1024]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            try caller_error.writeLine(&out, code, .{ .resource = "session", .operation = "inspect" });
            try std.testing.expectEqualStrings("rui session inspect: The command arguments are invalid. Accepted: options and values listed by rui session inspect --help. Next: Correct the invocation using this command's help. Nothing was captured or sent. [invocation_invalid]\n", out.buffered());
            try std.testing.expectEqual(caller_exit.Status.invalid, caller_exit.forCode(.not_sent, code));
        }
    }
}

test "CLI boundary classifies local failures with repair lines and exits" {
    const Case = struct { err: anyerror, code: caller_error.Code, exit: u8, phrase: []const u8 };
    const cases = [_]Case{
        .{ .err = error.HostNotServing, .code = .host_not_serving, .exit = 6, .phrase = "No Host serves this Store." },
        .{ .err = error.HostStopping, .code = .host_stopping, .exit = 5, .phrase = "The Host for this Store is shutting down and no longer accepts requests." },
        .{ .err = error.IncompatibleHost, .code = .host_incompatible, .exit = 6, .phrase = "Run rui host restart --all" },
        .{ .err = error.WrongWireVersion, .code = .host_incompatible, .exit = 6, .phrase = "different Rui version" },
        .{ .err = error.InvalidStorePath, .code = .store_path_malformed, .exit = 2, .phrase = "Supply --store PATH" },
        .{ .err = error.InvalidStore, .code = .store_path_malformed, .exit = 2, .phrase = "canonical form is at most 492 bytes" },
        .{ .err = error.StoreUnavailable, .code = .store_unavailable, .exit = 6, .phrase = "permissions to 0700" },
        .{ .err = error.InvalidRuiAddress, .code = .peer_context_invalid, .exit = 2, .phrase = "unset RUI_STORE RUI_ADDRESS RUI_SENDER_HANDLE" },
        .{ .err = error.UnsupportedSelectionProvider, .code = .selection_provider_unsupported, .exit = 6, .phrase = "Accepted: a connection name the selected Store serves." },
        .{ .err = error.UnsupportedSelectionModel, .code = .selection_model_unsupported, .exit = 6, .phrase = "rui defaults configure --clear-model" },
        .{ .err = error.SavedPreferenceStoreInvalid, .code = .preferences_invalid, .exit = 6, .phrase = "HOME/.config/rui/preferences" },
        .{ .err = error.SavedPreferenceProviderInvalid, .code = .preferences_invalid, .exit = 6, .phrase = "repair or remove that file" },
        .{ .err = error.SavedPreferenceModelInvalid, .code = .preferences_invalid, .exit = 6, .phrase = "repair or remove that file" },
        .{ .err = error.SavedPreferenceProviderRequired, .code = .preferences_invalid, .exit = 6, .phrase = "repair or remove that file" },
        .{ .err = error.InvalidPreferences, .code = .preferences_invalid, .exit = 6, .phrase = "HOME/.config/rui/preferences" },
        .{ .err = error.UnsupportedPreferencesVersion, .code = .preferences_invalid, .exit = 6, .phrase = "repair or remove that file" },
        .{ .err = error.PreferencesUnavailable, .code = .preferences_unavailable, .exit = 6, .phrase = "preferences file (0600)" },
        .{ .err = error.InsecurePreferenceDirectory, .code = .preferences_unavailable, .exit = 6, .phrase = "HOME/.config/rui (0700)" },
        .{ .err = error.PreferenceStoreChanged, .code = .preference_store_changed, .exit = 6, .phrase = "rui defaults inspect to confirm the Store" },
        .{ .err = error.InvalidPreferenceStore, .code = .preference_store_invalid, .exit = 2, .phrase = "rui defaults configure --store PATH" },
        .{ .err = error.UnsupportedPreferenceProvider, .code = .preference_provider_invalid, .exit = 2, .phrase = "--connection chatgpt or --connection openai." },
        .{ .err = error.InvalidPreferenceModel, .code = .preference_model_invalid, .exit = 2, .phrase = "1-256 printable non-space ASCII bytes" },
        .{ .err = error.PreferenceProviderRequired, .code = .preference_provider_required, .exit = 2, .phrase = "Saving a default model requires a provider." },
        .{ .err = error.HomeUnavailable, .code = .home_unavailable, .exit = 6, .phrase = "Set HOME to your absolute home directory" },
        .{ .err = error.InvalidModel, .code = .model_id_malformed, .exit = 2, .phrase = "1-256 printable non-space ASCII bytes" },
        .{ .err = error.InteractiveTerminalRequired, .code = .terminal_required, .exit = 2, .phrase = "terminal input and output with cursor addressing" },
        .{ .err = error.EmptyMessageInput, .code = .message_empty, .exit = 2, .phrase = "Provide nonempty Message text or an image" },
        .{ .err = error.EnvironmentTooLarge, .code = .environment_too_large, .exit = 2, .phrase = "Unset or shorten the largest variables" },
        .{ .err = error.Unexpected, .code = .internal_unexpected, .exit = 1, .phrase = "report this code with the command" },
        .{ .err = error.CrossStorePeerSend, .code = .internal_unexpected, .exit = 1, .phrase = "internal fault" },
    };
    for (cases) |case| {
        const code = caller_error.of(case.err);
        try std.testing.expectEqual(case.code, code);
        try std.testing.expectEqual(case.exit, @backingInt(caller_exit.forCode(.not_sent, code)));
        var bytes: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try caller_error.writeLine(&writer, code, .{ .resource = "session", .operation = "start", .store = "/private/store", .not_sent = false });
        const line = writer.buffered();
        try std.testing.expect(std.mem.indexOf(u8, line, case.phrase) != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "Store: \"/private/store\".") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, " Next: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "Nothing was captured") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    }
    try std.testing.expectEqual(caller_error.Code.store_unavailable, caller_error.of(error.StoreUnavailable));
}

test "Session inspection keeps a missing output file distinct from a missing Host socket" {
    const wire = @import("testing/fake_host.zig");
    const Host = struct {
        pub fn answer(_: @This(), fd: std.posix.fd_t) !void {
            var buffer: [8192]u8 = undefined;
            _ = try wire.readRequest(fd, &buffer) orelse return;
            wire.respond(fd, "200 OK", "application/json", "", "{}");
        }
    };
    const Output = struct {
        attempted: bool = false,

        pub fn feed(self: *@This(), _: []const u8) !void {
            self.attempted = true;
            return error.FileNotFound;
        }

        pub fn run(self: *@This(), _: Host, _: std.Io.Dir, store: []const u8) !void {
            var reply: client.ReplyBuffer = .{};
            for (std.enums.values(protocol.ReportProfile)) |profile| {
                self.attempted = false;
                try std.testing.expectError(error.FileNotFound, inspectReport(std.testing.io, store, "k7m2qx", profile, self, &reply));
                try std.testing.expect(self.attempted);
            }
        }
    };
    var output: Output = .{};
    try wire.withHost(Host{}, &output);
}

test "Host transport classification requires Store lock evidence" {
    const Case = struct { err: anyerror, free: anyerror, held: anyerror };
    const cases = [_]Case{
        .{ .err = error.FileNotFound, .free = error.HostNotServing, .held = error.HostStopping },
        .{ .err = error.ConnectionRefused, .free = error.HostNotServing, .held = error.HostStopping },
        .{ .err = error.UnixConnectFailed, .free = error.HostNotServing, .held = error.UnixConnectFailed },
        .{ .err = error.ConnectionResetByPeer, .free = error.HostNotServing, .held = error.ConnectionResetByPeer },
        .{ .err = error.BrokenPipe, .free = error.HostNotServing, .held = error.BrokenPipe },
        .{ .err = error.TruncatedResponse, .free = error.HostNotServing, .held = error.TruncatedResponse },
        .{ .err = error.WriteFailed, .free = error.WriteFailed, .held = error.WriteFailed },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.free, classifyHostTransportFailure(case.err, .free));
        try std.testing.expectEqual(case.held, classifyHostTransportFailure(case.err, .held));
        try std.testing.expectEqual(case.err, classifyHostTransportFailure(case.err, .failure));
        try std.testing.expectEqual(@as(u8, if (case.free == error.HostNotServing) 6 else 1), @backingInt(caller_exit.knownError(case.free)));
        try std.testing.expectEqual(@as(u8, if (case.held == error.HostStopping) 5 else 1), @backingInt(caller_exit.knownError(case.held)));
        try std.testing.expectEqual(caller_exit.Status.unclassified, caller_exit.knownError(classifyHostTransportFailure(case.err, .failure)));
    }

    const code = caller_error.of(error.HostStopping);
    try std.testing.expectEqual(caller_error.Code.host_stopping, code);
    try std.testing.expectEqual(caller_error.Act.wait, caller_error.facts(code).act);
    try std.testing.expectEqual(null, caller_error.facts(code).input);
    var bytes: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try caller_error.writeLine(&writer, code, .{ .resource = "session", .operation = "inspect", .store = "/private/store", .not_sent = false });
    try std.testing.expectEqualStrings("rui session inspect: The Host for this Store is shutting down and no longer accepts requests. Store: \"/private/store\". Next: Wait for it to exit, then start it again with rui host start --store PATH and retry. [host_stopping]\n", writer.buffered());
}

test "MySQL Host unavailability uses settings-based repair without lock claims" {
    const code = caller_error.of(error.MysqlHostUnavailable);
    try std.testing.expectEqual(caller_error.Code.mysql_host_unavailable, code);
    try std.testing.expectEqual(caller_error.Act.operate, caller_error.facts(code).act);
    try std.testing.expectEqual(caller_exit.Status.environment, caller_exit.knownError(error.MysqlHostUnavailable));
    var bytes: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try caller_error.writeLine(&writer, code, .{ .resource = "host", .operation = "start", .store = "0123456789abcdef0123456789abcdef", .not_sent = false });
    try std.testing.expectEqualStrings("rui host start: The launched MySQL Host for this Store is unavailable. Store: \"0123456789abcdef0123456789abcdef\". Next: Check this Store's settings-based Host and RUI_RUNTIME_DIR, then retry unchanged. [mysql_host_unavailable]\n", writer.buffered());
}

test "CLI boundary keeps Store and transport failures distinct" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "private", .fromMode(0o700));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path);
    const root = path[0..root_len];
    var store_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_bytes, "{s}/private", .{root});
    try std.testing.expectEqual(error.HostNotServing, readTransportFailure(io, store, error.FileNotFound));
    try std.testing.expectEqualStrings(store, failure_held.store.?);
    const witness = failure_held.store.?.ptr;
    for (0..3) |_| {
        try std.testing.expectEqual(error.HostNotServing, readTransportFailure(io, store, error.ConnectionRefused));
        try std.testing.expectEqual(witness, failure_held.store.?.ptr);
    }
    try tmp.dir.deleteDir(io, "private");
    try std.testing.expectEqual(error.StoreUnavailable, readTransportFailure(io, store, error.FileNotFound));
    try std.testing.expectEqual(error.StoreUnavailable, storeFailure(error.InsecureDirectoryPermissions));
    try std.testing.expectEqual(error.StoreUnavailable, storeFailure(error.AccessDenied));
    try std.testing.expectEqual(error.InvalidStorePath, storeFailure(error.NameTooLong));
    try std.testing.expectEqual(error.PreferencesUnavailable, preferenceFailure(error.AccessDenied));
    try std.testing.expectEqual(error.WriteFailed, readTransportFailure(io, store, error.WriteFailed));
}

test "CLI boundary retains malformed Store display bytes without validating the witness" {
    for ([_][]const u8{ "", "bad\xff", "bad\npath", @as([491]u8, @splat('a')) ++ "雪" }) |path| {
        holdStore(path);
        try std.testing.expect(failure_held.store.?.len <= protocol.max_store_bytes);
        var bytes: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try caller_error.writeLine(&writer, .store_path_malformed, failure_held);
        try std.testing.expect(std.unicode.utf8ValidateSlice(writer.buffered()));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, writer.buffered(), "\n"));
        try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "[store_path_malformed]\n"));
    }
    try std.testing.expectError(error.InvalidStorePath, validateStoreSpelling("bad\xff"));
    try std.testing.expectError(error.InvalidStorePath, validateStoreSpelling(""));
}

test "CLI boundary preserves Store selector provenance for Host administration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_bytes);
    var path_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_bytes, "{s}/absent", .{root_bytes[0..root_len]});
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    const previous = failure_held;
    defer failure_held = previous;
    for ([_][]const u8{ "start", "status" }) |operation| {
        failure_held = .{ .resource = "host", .operation = operation, .not_sent = false };
        try std.testing.expectEqualStrings(path, try rememberStore(init, path, false));
        try std.testing.expectError(error.StoreUnavailable, rememberStore(init, path, true));
        try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "absent", .{}));
    }
    failure_held = .{ .resource = "session", .operation = "list", .not_sent = false };
    try std.testing.expectError(error.StoreUnavailable, rememberStore(init, path, false));
}

test "host status and start classify a Host's reply however late it comes" {
    const Frozen = struct {
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(0);
        }
    };
    const Peer = struct {
        listener: *std.Io.net.Server,
        replies: []const []const u8,
        answered: usize = 0,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            for (self.replies) |reply| self.answer(reply) catch |err| {
                self.failure = err;
                return;
            };
        }

        fn answer(self: *@This(), reply: []const u8) !void {
            const io = std.testing.io;
            try readable(self.listener.socket.handle);
            const connection = try self.listener.accept(io);
            defer connection.close(io);
            const fd = connection.socket.handle;
            var request: [4096]u8 = undefined;
            var used: usize = 0;
            const body_start = while (true) {
                if (std.mem.indexOf(u8, request[0..used], "\r\n\r\n")) |end| break end + 4;
                used += try receive(fd, request[used..]);
            };
            const field = "\r\nContent-Length: ";
            const at = (std.mem.indexOf(u8, request[0..body_start], field) orelse return error.TestRequestLengthMissing) + field.len;
            const length = try std.fmt.parseInt(usize, request[at .. at + std.mem.indexOfScalar(u8, request[at..body_start], '\r').?], 10);
            while (used < body_start + length) used += try receive(fd, request[used..]);
            var sent: usize = 0;
            while (sent < reply.len) {
                const n = std.c.send(fd, reply[sent..].ptr, reply.len - sent, 0);
                if (n <= 0) return error.TestReplyFailed;
                sent += @intCast(n);
            }
            self.answered += 1;
        }

        fn readable(fd: std.posix.fd_t) !void {
            var poll_fd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&poll_fd, 1, 10_000) <= 0) return error.TestPeerWaitFailed;
        }

        fn receive(fd: std.posix.fd_t, buffer: []u8) !usize {
            try readable(fd);
            const n = std.c.recv(fd, buffer.ptr, buffer.len, 0);
            if (n <= 0) return error.TestRequestTruncated;
            return @intCast(n);
        }
    };
    const incompatible = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nX-Rui-Wire-Version: " ++ protocol.other_wire_version ++ "\r\n\r\n{}";
    const fenced_body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"host_unavailable\",\"code\":\"dispatch_fenced\"}";
    const fenced = std.fmt.comptimePrint("HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n", .{fenced_body.len}) ++ fenced_body;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_bytes);
    var store_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_bytes, "{s}/store", .{root_bytes[0..root_len]});
    var lease = try platform.StoreLease.acquire(io, store);
    defer lease.release();
    try lease.prepareForServing(false);
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(lease.paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);
    var peer: Peer = .{ .listener = &listener, .replies = &.{ incompatible, incompatible, fenced } };
    const thread = try std.Thread.spawn(.{}, Peer.run, .{&peer});
    var joined = false;
    defer if (!joined) thread.join();

    var vtable = io.vtable.*;
    vtable.now = Frozen.now;
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = .{ .userdata = io.userdata, .vtable = &vtable }, .environ_map = &environment, .preopens = .empty };
    const args = [_][]const u8{ "--store", store };
    var problem: cli_args.Refusal = undefined;
    const parsed = try cli_args.Command.host_status.definition().parse(&args, arena.allocator(), &problem);
    const previous = failure_held;
    defer failure_held = previous;

    const output = try tmp.dir.createFile(io, "stdout", .{ .read = true });
    defer output.close(io);
    const diagnostics = try testPipe();
    defer closeDescriptor(diagnostics[0]);
    var newer_status: anyerror!void = undefined;
    var newer_start: anyerror!protocol_reply.HostInfoFacts = undefined;
    var fenced_status: anyerror!void = undefined;
    {
        defer closeDescriptor(diagnostics[1]);
        const saved_stdout = std.c.dup(1);
        if (saved_stdout < 0) return error.TestDupFailed;
        defer closeDescriptor(saved_stdout);
        const saved_stderr = std.c.dup(2);
        if (saved_stderr < 0) return error.TestDupFailed;
        defer closeDescriptor(saved_stderr);
        if (std.c.dup2(output.handle, 1) != 1) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved_stdout, 1) == 1);
        if (std.c.dup2(diagnostics[1], 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved_stderr, 2) == 2);
        failure_held = .{ .resource = "host", .operation = "status", .not_sent = false };
        newer_status = host(init, .host_status, &parsed);
        failure_held = .{ .resource = "host", .operation = "start", .not_sent = false };
        newer_start = startHostRequest(init, .{ .dir = store }, false, .{});
        failure_held = .{ .resource = "host", .operation = "status", .not_sent = false };
        fenced_status = host(init, .host_status, &parsed);
    }
    thread.join();
    joined = true;
    try std.testing.expectEqual(@as(?anyerror, null), peer.failure);
    try std.testing.expectEqual(@as(usize, 3), peer.answered);

    try std.testing.expectError(error.IncompatibleHost, newer_status);
    try std.testing.expectError(error.IncompatibleHost, newer_start);
    try fenced_status;
    var stdout_bytes: [1024]u8 = undefined;
    const stdout_len = try output.readPositionalAll(io, &stdout_bytes, 0);
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"host_status\",\"status\":";
    try std.testing.expectEqualStrings(prefix ++ "\"incompatible\"}\n" ++ prefix ++ "\"owned_unavailable\"}\n", stdout_bytes[0..stdout_len]);
    var stderr_bytes: [4096]u8 = undefined;
    var stderr_len: usize = 0;
    while (true) {
        const n = std.c.read(diagnostics[0], stderr_bytes[stderr_len..].ptr, stderr_bytes.len - stderr_len);
        if (n < 0) return error.TestReadFailed;
        if (n == 0) break;
        stderr_len += @intCast(n);
    }
    try std.testing.expect(std.mem.indexOf(u8, stderr_bytes[0..stderr_len], "does not speak this rui's protocol") != null);
}

test "archive mutation presentation preserves requested intent and pending settlement" {
    inline for (.{ true, false }) |archived| {
        const wire = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_archive_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"archived\":" ++ (if (archived) "true" else "false") ++ "},\"completion\":{\"status\":\"" ++ (if (archived) "pending" else "completed") ++ "\"}}";
        var reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = wire }, "k7m2qx", .{ .session_archive = .{ .archived = archived } });
        try reply.context.store.set("/store");
        try reply.context.key.set("archive-key");
        reply.context.kind = .session_archive;
        var buffer: [1024]u8 = undefined;
        var json = std.Io.Writer.fixed(&buffer);
        try presentMutationReply(&json, reply, .json);
        try std.testing.expectEqualStrings("{\"context\":{\"store\":\"/store\",\"session\":\"k7m2qx\",\"key\":\"archive-key\",\"kind\":\"session_archive\"},\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"archived\":" ++ (if (archived) "true" else "false") ++ "},\"completion\":{\"status\":\"" ++ (if (archived) "pending" else "completed") ++ "\"}}\n", json.buffered());
        var human = std.Io.Writer.fixed(&buffer);
        try presentMutationReply(&human, reply, .human);
        try std.testing.expect(std.mem.endsWith(u8, human.buffered(), if (archived) "archived: true; completion: pending\n" else "archived: false; completion: completed\n"));
    }
}

test "chat info edits produce sparse typed Session configuration without slash parsing" {
    var tools_buffer: InfoTools = undefined;
    const effort = try infoConfiguration("/store", "k7m2qx", &.{ .effort = .high }, &tools_buffer);
    try std.testing.expectEqualStrings("/store", effort.store);
    try std.testing.expectEqualStrings("k7m2qx", effort.session.named);
    try std.testing.expect(effort.reasoning_effort.present);
    try std.testing.expectEqualStrings("high", effort.reasoning_effort.value.?);
    const reset = try infoConfiguration("/store", "k7m2qx", &.{ .effort = null }, &tools_buffer);
    try std.testing.expect(reset.reasoning_effort.present and reset.reasoning_effort.value == null);
    for ([_]@FieldType(status_page.Session, "permission"){ .ask, .bypass }) |mode| {
        const permission = try infoConfiguration("/store", "k7m2qx", &.{ .permission = mode }, &tools_buffer);
        try std.testing.expect(permission.permission_mode.present);
        try std.testing.expectEqualStrings(@tagName(mode), permission.permission_mode.value);
        try std.testing.expect(!permission.model.present and !permission.provider.present and !permission.workspace.present and !permission.label.present and !permission.reasoning_effort.present);
    }
    const none = try infoConfiguration("/store", "k7m2qx", &.{ .tools = .{} }, &tools_buffer);
    try std.testing.expectEqual(@as(usize, 0), none.tools.?.names.len);
    try std.testing.expectEqual(@as(usize, 0), none.loaded_tools.?.names.len);
    const selected_edit: ChatInfo.Edit = .{ .tools = .{ .allowed = try protocol.ToolsField.of(&.{ "bash", "skill", "web_search" }) } };
    const selected = try infoConfiguration("/store", "k7m2qx", &selected_edit, &tools_buffer);
    try std.testing.expectEqualStrings("bash", selected.tools.?.names[0]);
    try std.testing.expectEqualStrings("skill", selected.tools.?.names[1]);
    try std.testing.expectEqualStrings("web_search", selected.tools.?.names[2]);
    const mcp_edit: ChatInfo.Edit = .{ .tools = .{ .allowed = try .of(&.{"none"}), .loaded = try .of(&.{"none"}) } };
    const mcp = try infoConfiguration("/store", "k7m2qx", &mcp_edit, &tools_buffer);
    try std.testing.expectEqualStrings("none", mcp.tools.?.names[0]);
    try std.testing.expectEqualStrings("none", mcp.loaded_tools.?.names[0]);
    const model = try infoConfiguration("/store", "k7m2qx", &.{ .model = "future-chat" }, &tools_buffer);
    try std.testing.expect(model.model.present and !model.provider.present);
    try std.testing.expectEqualStrings("future-chat", model.model.value);
    const label = try infoConfiguration("/store", "k7m2qx", &.{ .label = "lane \"four\"" }, &tools_buffer);
    try std.testing.expect(label.label.present);
    try std.testing.expectEqualStrings("lane \"four\"", label.label.value.?);
    const clear = try infoConfiguration("/store", "k7m2qx", &.{ .label = "" }, &tools_buffer);
    try std.testing.expect(clear.label.present and clear.label.value == null);
}

test "Sign-in activation does not borrow the terminal diagnostic channel" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_bytes[0..try tmp.dir.realPath(io, &home_bytes)];
    var store_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_bytes, "{s}/store", .{home});
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"rui"};
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    try std.testing.expect(stderr.tryAcquire());
    defer stderr.release();
    try std.testing.expectError(error.HostModelUnavailable, activateOverview(init, .{ .store = store, .provider = "codex", .model = product_defaults.recommended_model }, null));
    try std.testing.expect(!stderr.tryAcquire());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "store", .{}));
}

test "Host launch activation preserves refusal timeout warnings and an unserved selection for reporting" {
    const Case = struct {
        scenario: LaunchFixture.Scenario,
        provider: protocol.Provider = .openai,
        openai: bool = true,
        kind: ?HostLaunchResult.Cause.Kind = null,
        terminal: []const u8,
        words: []const u8,
        retry: bool = true,
    };
    const cases = [_]Case{
        .{ .scenario = .refusal, .kind = .store_format, .terminal = LaunchFixture.refusal, .words = "Host needs a compatible Rui", .retry = false },
        .{ .scenario = .timeout, .kind = .readiness_timeout, .terminal = "do not kill or reclaim an uncertain owner", .words = "Host start timed out" },
        .{ .scenario = .already_ready, .openai = false, .kind = .provider_unserved, .terminal = "does not serve the selected provider", .words = "Host does not serve this provider", .retry = false },
    };
    const io = std.testing.io;
    for (cases) |case| {
        errdefer std.debug.print("activation scenario={s}\n", .{@tagName(case.scenario)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory = try tmp.dir.createDirPathOpen(io, "store", .{ .permissions = .fromMode(0o700) });
        defer directory.close(io);
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
        var store_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const store = store_buffer[0..try directory.realPath(io, &store_buffer)];
        var environment: std.process.Environ.Map = .init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const argv = [_][*:0]const u8{"rui"};
        const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &argv }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
        try provider_login.key(init, "sk-launch-reporting-test");
        var credentials_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&credentials_path, "{s}/.config/rui/codex.json", .{home});
        var record: codex_credentials.Record = .{ .generation = 0, .account_id = .{}, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 4_102_444_800, .refreshed_at = 1 };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&record));
        try record.account_id.set(codex_auth.fixture_account_id);
        try record.id_token.set(codex_auth.fixture_id_token);
        try record.access_token.set(codex_auth.fixture_access_token);
        try record.refresh_token.set("fixture-refresh");
        var scratch: codex_credentials.Scratch = undefined;
        try codex_credentials.install(path, &record, null, &scratch);
        var fixture: LaunchFixture = .{ .scenario = case.scenario, .openai = case.openai };
        const activation = try activateOverviewUsing(init, .{ .store = store, .provider = @tagName(case.provider), .model = product_defaults.recommended_model }, .{ .host = fixture.ops() });
        try std.testing.expectEqual(true, activation.launch != null);
        const launch = &activation.launch.?;
        try std.testing.expectEqual(case.kind == null, launch.outcome == .ready);
        if (case.kind) |kind| {
            try std.testing.expectEqual(kind, launch.outcome.failed.cause.kind);
            try std.testing.expectEqualStrings(store, launch.outcome.failed.store.slice());
        }
        if (case.scenario == .refusal) try std.testing.expectEqualStrings(LaunchFixture.refusal, launch.startup());
        const diagnostic_file = try tmp.dir.createFile(io, "diagnostics", .{ .read = true });
        defer diagnostic_file.close(io);
        var reported_error: ?anyerror = null;
        {
            const saved = std.c.dup(2);
            if (saved < 0) return error.TestDupFailed;
            defer closeDescriptor(saved);
            if (std.c.dup2(diagnostic_file.handle, 2) != 2) return error.TestRedirectFailed;
            defer std.debug.assert(std.c.dup2(saved, 2) == 2);
            reportHostLaunch(io, launch, true, false, 0) catch |err| {
                reported_error = err;
            };
        }
        if (case.kind != null) {
            try std.testing.expectEqual(launch.outcome.failed.cause.err, reported_error.?);
        } else try std.testing.expect(reported_error == null);
        var bytes: [host_launch.max_report_bytes]u8 = undefined;
        const n = try diagnostic_file.readPositionalAll(io, &bytes, 0);
        try std.testing.expect(std.mem.indexOf(u8, bytes[0..n], case.terminal) != null);
        if (case.scenario == .refusal) try std.testing.expect(std.mem.indexOf(u8, bytes[0..n], store) != null);
        const failure = launch.summary().failed;
        var said: [128]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, try std.fmt.bufPrint(&said, "Host {s}", .{failure.words()}), case.words) != null);
        try std.testing.expectEqual(case.retry, failure.next() != null);
        try std.testing.expectEqual(if (case.scenario == .already_ready) @as(usize, 0) else 1, fixture.launches);
    }
}

fn saveScopedOpenAI(init: std.process.Init, store: []const u8) !void {
    var failure: start_report.Failure = undefined;
    _ = try host_start.editSavedConnection(init, store, provider_route.nameOf(.openai), .{ .standard_openai = "only-scoped-key" }, &failure);
}

test "Host launch guided activation attaches after restarting an adopted or incompatible Host" {
    const Restart = struct {
        const activation = @import("host_activation.zig");
        const current: activation.Outcome = .{ .already_ready = .{ .instance = @splat(1), .pid = 1, .settings_matched = true } };
        const restarted: activation.Outcome = .{ .ready = .{ .instance = @splat(1), .pid = 2, .settings_matched = true } };
        var outcome: activation.Outcome = undefined;
        var expected_store: []const u8 = undefined;
        var token: client.Cancellation = .{};
        var calls: usize = 0;
        var host_gone: bool = false;
        var launch_fixture: *LaunchFixture = undefined;

        fn handover(_: std.process.Init, _: []const u8, store: []const u8, progress: ?HostLaunchProgress) !activation.Selected {
            try std.testing.expect(launch_fixture.scenario == .incompatible);
            try std.testing.expect(progress == null);
            launch_fixture.scenario = .already_ready;
            return finish(store);
        }

        fn run(raw: ?*anyopaque, _: std.process.Init, _: []const u8, store: []const u8, cancellation: *const client.Cancellation) !activation.Selected {
            try std.testing.expect(LaunchFixture.cast(raw) == launch_fixture and launch_fixture.scenario != .incompatible);
            try std.testing.expect(cancellation == &token);
            return finish(store);
        }

        fn finish(store: []const u8) !activation.Selected {
            try std.testing.expectEqualStrings(expected_store, store);
            calls += 1;
            if (outcome == .ready) launch_fixture.openai = true;
            if (host_gone) launch_fixture.scenario = .success;
            return .{ .outcome = outcome };
        }
    };
    const Case = struct {
        scenario: LaunchFixture.Scenario = .already_ready,
        exact: bool = true,
        delayed: bool = false,
        openai: bool = true,
        host_gone: bool = false,
        launches: usize = 0,
        restart: @import("host_activation.zig").Outcome = Restart.current,
        failure: ?[]const u8 = null,
    };
    for ([_]Case{
        .{ .scenario = .success, .launches = 1 },
        .{ .scenario = .success, .exact = false, .launches = 1 },
        .{},
        .{ .restart = Restart.restarted },
        .{ .scenario = .incompatible, .restart = Restart.restarted },
        .{ .scenario = .incompatible, .restart = Restart.restarted, .host_gone = true, .failure = "replacement Host observed" },
        .{ .scenario = .incompatible, .restart = .{ .unsupported = .of(.not_start_eligible) }, .failure = "different Rui version" },
        .{ .scenario = .incompatible, .restart = .not_needed, .host_gone = true, .launches = 1 },
        .{ .restart = .{ .ready = .{ .instance = @splat(1), .pid = 2, .settings_matched = false } }, .failure = "settings not verified" },
        .{ .restart = .{ .ready = .{ .instance = @splat(2), .pid = 2, .settings_matched = true } }, .failure = "replacement Host observed" },
        .{ .host_gone = true, .restart = Restart.restarted, .failure = "replacement Host observed" },
        .{ .restart = .{ .already_ready = .{ .instance = @splat(2), .pid = 1, .settings_matched = true } }, .failure = "replacement Host observed" },
        .{ .restart = .not_needed, .host_gone = true, .launches = 1 },
        .{ .restart = .not_needed, .failure = "replacement Host observed" },
        .{ .restart = .superseded, .failure = "newer build already running" },
        .{ .restart = .{ .already_ready = .{ .instance = @splat(1), .pid = 1, .settings_matched = false } }, .failure = "settings not verified" },
        .{ .openai = false, .restart = Restart.restarted },
        .{ .openai = false, .failure = "does not serve this provider" },
        .{ .restart = .cancelled, .failure = "activation cancelled" },
        .{ .restart = .{ .failed = .stopping }, .failure = "stop failed" },
        .{ .restart = .{ .unconfirmed = .verifying }, .failure = "verify unconfirmed" },
        .{ .restart = .{ .unsupported = .of(.application_owned) }, .failure = "application-owned Host" },
        .{ .restart = .{ .refused = .{ .stage = .checking, .failure = .init(.settings_invalid, "invalid") } }, .failure = "settings refused" },
        .{ .scenario = .competitor, .launches = 1 },
        .{ .scenario = .competitor, .delayed = true, .launches = 1 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        var environment: std.process.Environ.Map = .init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
        const store = try std.fs.path.join(arena.allocator(), &.{ home, "store" });
        try saveScopedOpenAI(init, store);
        var fixture: LaunchFixture = .{ .scenario = case.scenario, .exact_identity = case.exact, .delay_refusal = case.delayed, .openai = case.openai };
        Restart.launch_fixture = &fixture;
        Restart.expected_store = store;
        Restart.calls = 0;
        Restart.outcome = case.restart;
        Restart.host_gone = case.host_gone;
        const activation = try activateOverviewUsing(init, .{ .store = store, .provider = "openai", .model = "custom-model" }, .{ .host = fixture.ops(), .apply_settings = &Restart.token, .handover = Restart.handover, .restart = Restart.run });
        try std.testing.expectEqualStrings("custom-model", activation.binding.model.slice());
        try std.testing.expectEqualStrings("openai", activation.binding.provider.slice());
        const existing = case.scenario != .success or !case.exact;
        try std.testing.expectEqual(@as(usize, @intFromBool(existing)), Restart.calls);
        if (case.failure) |words| {
            try std.testing.expect(activation.launch.?.outcome == .failed);
            try std.testing.expectEqualStrings(words, activation.launch.?.summary().words());
        } else {
            try std.testing.expect(activation.launch.?.outcome == .ready);
            try std.testing.expectEqual(existing and !case.host_gone, activation.launch.?.outcome.ready.adopted);
        }
        try std.testing.expectEqual(case.launches, fixture.launches);
        try std.testing.expectEqual(@as(usize, 0), fixture.assignments);
        if (case.scenario == .success) try std.testing.expectEqualStrings(LaunchFixture.note, activation.launch.?.startup());
        if (case.scenario == .competitor) {
            try std.testing.expectEqual(@as(usize, 0), activation.launch.?.startup_len);
            var quiet: std.Io.Writer.Allocating = .init(arena.allocator());
            try host_launch.writeDiagnostics(&activation.launch.?, &quiet.writer, 0);
            try std.testing.expect(std.mem.indexOf(u8, quiet.written(), "store_locked") == null);
        }
        if (case.delayed) try std.testing.expect(fixture.report_reads != 0);
        var key_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try std.testing.expect(!try api_key.present(try credential_location.default(&environment, .openai, &key_path)));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(init.io, ".config/rui/preferences", .{}));
    }
}

test "Host launch saved MySQL preflight needs no running Host or login" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory = try tmp.dir.createDirPathOpen(io, "host", .{ .permissions = .fromMode(0o700) });
    defer directory.close(io);
    const file = try directory.createFile(io, "host.json", .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, "{\"store\":{\"mysql\":{\"url\":{\"env\":\"PR5B_UNRESOLVED_LOGIN\"}}}}");
    var buffer: [protocol.max_store_bytes]u8 = undefined;
    const dir = buffer[0..try directory.realPath(io, &buffer)];
    try std.testing.expectEqual(platform.Kind.mysql, (try host_start.savedPlacement(io, dir)).kind);
    try preflightNewSession(io, dir, true);
}

test "Host launch chosen usable bindings attach before startup document admission" {
    const Document = enum { missing, standard, custom, malformed, insecure, unreadable };
    const io = std.testing.io;
    const usable: provider_selection.Readinesses = .initFill(.configured);
    inline for ([_]protocol.Provider{ .codex, .chatgpt, .openai }) |provider| for ([_]bool{ false, true }) |saved_selector| for ([_]bool{ false, true }) |ready| for (std.enums.values(Document)) |document| {
        errdefer std.debug.print("chosen provider={s} saved={} ready={} document={s}\n", .{ @tagName(provider), saved_selector, ready, @tagName(document) });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
        var directory = try tmp.dir.createDirPathOpen(io, "store", .{ .permissions = .fromMode(0o700) });
        defer directory.close(io);
        var store_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const store = store_buffer[0..try directory.realPath(io, &store_buffer)];
        var environment: std.process.Environ.Map = .init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
        if (provider == .openai) {
            try provider_login.key(init, "fixture-global-key");
        } else {
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try provider_login.createConfigDirectory(init.io, home);
            const path = try credential_location.default(init.environ_map, provider, &path_buffer);
            const record = try init.gpa.create(codex_credentials.Record);
            defer init.gpa.destroy(record);
            record.* = .{ .generation = 0, .account_id = .{}, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 4_102_444_800, .refreshed_at = 1 };
            defer std.crypto.secureZero(u8, std.mem.asBytes(record));
            try record.account_id.set(codex_auth.fixture_account_id);
            try record.id_token.set(codex_auth.fixture_id_token);
            try record.access_token.set(codex_auth.fixture_access_token);
            try record.refresh_token.set("fixture-refresh");
            const scratch = try init.gpa.create(codex_credentials.Scratch);
            defer init.gpa.destroy(scratch);
            try codex_credentials.install(path, record, null, scratch);
        }
        if (saved_selector) _ = try preferences.update(home, .{ .provider = .{ .set = @tagName(provider) }, .model = .{ .set = "saved-model" } }, &usable);
        switch (document) {
            .missing => {},
            .unreadable => try directory.createDir(io, "host.json", .fromMode(0o700)),
            else => {
                const file = try directory.createFile(io, "host.json", .{ .permissions = .fromMode(0o600) });
                defer file.close(io);
                if (document == .insecure) try file.setPermissions(io, .fromMode(0o644));
                try std.testing.expectEqual(@as(u16, if (document == .insecure) 0o644 else 0o600), (try file.stat(io)).permissions.toMode() & 0o777);
                try file.writeStreamingAll(io, switch (document) {
                    .custom => "{\"providers\":{\"openai\":{\"endpoint\":\"https://custom.example/responses\"},\"codex\":{},\"chatgpt\":{}}}",
                    .malformed => "{",
                    else => "{}",
                });
            },
        }
        var fixture: LaunchFixture = .{ .scenario = if (ready) .already_ready else .success, .chatgpt = true };
        const entry = try init.gpa.create(OverviewEntry);
        defer init.gpa.destroy(entry);
        try prepareOverview(init, .{ .store = store, .provider = if (saved_selector) null else @tagName(provider), .model = "explicit-model" }, entry, .{ .host = fixture.ops() });
        try std.testing.expectEqualStrings(@tagName(provider), entry.binding.?.provider.slice());
        try std.testing.expectEqualStrings("explicit-model", entry.binding.?.model.slice());
        const invalid = document == .malformed or document == .insecure or document == .unreadable;
        const launch = &entry.launch.?;
        if (!ready and invalid) {
            try std.testing.expect(launch.outcome == .failed);
            try std.testing.expectEqual(HostLaunchResult.Cause.Kind.child_refused, launch.outcome.failed.cause.kind);
            try std.testing.expectEqual(error.HostStartupFailed, launch.outcome.failed.cause.err);
            try std.testing.expectEqual(start_report.StartError.settings_invalid, launch.outcome.failed.detail.refusal.code);
            try std.testing.expectEqualStrings(store, launch.outcome.failed.store.slice());
            try std.testing.expectEqual(@as(usize, 0), fixture.launches);
        } else {
            try std.testing.expect(launch.outcome == .ready);
            try std.testing.expectEqual(ready, launch.outcome.ready.adopted);
            try std.testing.expectEqual(@as(usize, if (ready) 0 else 1), fixture.launches);
        }
        if (ready) try std.testing.expectEqual(@as(usize, 1), fixture.observations);
        fixture = .{ .scenario = if (ready) .already_ready else .success, .chatgpt = true };
        try prepareOverview(init, .{ .store = store, .provider = if (saved_selector) null else @tagName(provider) }, entry, .{ .host = fixture.ops() });
        try std.testing.expectEqualStrings(@tagName(provider), entry.binding.?.provider.slice());
        const expected: []const u8 = if (saved_selector) "saved-model" else if (provider == .openai) "" else product_defaults.recommended_model;
        try std.testing.expectEqualStrings(expected, entry.binding.?.model.slice());
        try std.testing.expectEqual(ready or !invalid, entry.launch.?.outcome == .ready);
        if (entry.launch.?.outcome == .ready) {
            const facts = &entry.launch.?.outcome.ready.facts;
            const selectors: new_session_selection.Intent = .{ .store = store, .provider = if (saved_selector) null else @tagName(provider) };
            const attached = existingOverviewBinding(init, store, selectors, facts).?;
            try std.testing.expectEqualStrings(@tagName(provider), attached.provider.slice());
            try std.testing.expectEqualStrings(expected, attached.model.slice());
            const pinned = existingOverviewBinding(init, store, .{ .store = store, .provider = @tagName(provider), .model = "explicit-model" }, facts).?;
            try std.testing.expectEqualStrings("explicit-model", pinned.model.slice());
        }
    };
}

test "New chat facts launch an unauthenticated endpoint without a local credential" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
    const store = try std.fs.path.join(arena.allocator(), &.{ home, "store" });
    var directory = try tmp.dir.createDirPathOpen(init.io, "store", .{ .permissions = .fromMode(0o700) });
    defer directory.close(init.io);
    const entry = try init.gpa.create(OverviewEntry);
    defer init.gpa.destroy(entry);
    for ([_]LaunchFixture.Scenario{ .already_ready, .success }) |scenario| {
        if (scenario == .success) {
            const file = try directory.createFile(init.io, "host.json", .{ .permissions = .fromMode(0o600) });
            defer file.close(init.io);
            try file.writeStreamingAll(init.io,
                \\{"providers":{"codex":{"endpoint":"http://127.0.0.1:1/responses","unauthenticated":true}}}
            );
        }
        for ([_]?[]const u8{ null, "custom-model" }) |model| {
            var fixture: LaunchFixture = .{ .scenario = scenario, .codex_route = .endpoint, .openai = false };
            try prepareOverview(init, .{ .store = store, .model = model }, entry, .{ .host = fixture.ops() });
            try std.testing.expect(entry.launch != null and entry.launch.?.outcome == .ready);
            try std.testing.expectEqualStrings("codex", entry.binding.?.provider.slice());
            try std.testing.expectEqualStrings(model orelse "", entry.binding.?.model.slice());
            try std.testing.expectEqual(provider_selection.Readiness.missing, overviewProviderReady(init, store).get(provider_route.nameOf(.codex)));
        }
    }
}

test "Host launch scoped private keys start the Host before choosing a model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
    const store = try std.fs.path.join(arena.allocator(), &.{ home, "store" });
    try saveScopedOpenAI(init, store);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expect(!try api_key.present(try credential_location.default(&environment, .openai, &path_buffer)));
    const entry = try init.gpa.create(OverviewEntry);
    defer init.gpa.destroy(entry);
    var fixture: LaunchFixture = .{ .scenario = .already_ready };
    for ([_]?[]const u8{ null, "openai" }) |provider| {
        try prepareOverview(init, .{ .store = store, .provider = provider }, entry, .{ .host = fixture.ops() });
        try std.testing.expectEqualStrings("openai", entry.binding.?.provider.slice());
        try std.testing.expectEqualStrings("", entry.binding.?.model.slice());
        try std.testing.expect(entry.launch.?.outcome == .ready);
        const attached = existingOverviewBinding(init, store, .{ .store = store, .provider = provider }, &entry.launch.?.outcome.ready.facts).?;
        try std.testing.expectEqualStrings("openai", attached.provider.slice());
        try std.testing.expectEqualStrings("", attached.model.slice());
        try prepareOverview(init, .{ .store = store, .provider = provider, .model = "custom-model" }, entry, .{ .host = fixture.ops() });
        try std.testing.expectEqualStrings("custom-model", entry.binding.?.model.slice());
        try std.testing.expect(entry.launch.?.outcome == .ready);
        try std.testing.expectEqual(@as(usize, 0), fixture.launches);
    }
}

test "Host launch uses the ready Store identity for a remembered connection before checking what the Host serves" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
    const store = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
    try saveScopedOpenAI(init, store);
    var failure: start_report.Failure = undefined;
    try host_start.savedEdit(init, store, "store.mysql.url", "env:UNRESOLVED_LOGIN", &failure);
    const identity = "0123456789abcdef0123456789abcdef";
    const entry = try init.gpa.create(OverviewEntry);
    defer init.gpa.destroy(entry);
    const other = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const second = try host_start.editSavedConnection(init, store, @import("connection.zig").Name.parse("anthropic").?, .{ .anthropic = "synthetic-key" }, &failure);
    try std.testing.expect(second == .committed);
    const directory = try preferences.update(home, .{ .store = .{ .set = store } }, &.initFill(.configured));
    var idle: LaunchFixture = .{ .scenario = .success, .store_identity = identity };
    try prepareOverview(init, .{}, entry, .{ .host = idle.ops() });
    try std.testing.expect(entry.needsSignIn() and entry.launch == null);
    try std.testing.expectEqual(0, idle.launches);

    const remembered: preferences.LastChat = .{
        .store = try .from(identity),
        .connection = provider_route.nameOf(.openai),
        .model = try .from("remembered-model"),
        .effort = .high,
    };
    try std.testing.expect(try preferences.rememberChat(home, directory.defaults_revision, remembered, .keep));
    for ([_]bool{ true, false }) |running| {
        var fixture: LaunchFixture = .{ .scenario = if (running) .already_ready else .success, .store_identity = identity };
        try prepareOverview(init, .{}, entry, .{ .host = fixture.ops() });
        const binding = entry.binding orelse return error.TestExpectedBinding;
        try std.testing.expectEqualStrings("openai", binding.provider.slice());
        try std.testing.expectEqualStrings("remembered-model", binding.model.slice());
        try std.testing.expectEqual(@as(usize, if (running) 0 else 1), fixture.launches);
    }
    for ([_]bool{ false, true }) |openai| {
        var different: LaunchFixture = .{ .scenario = .already_ready, .store_identity = other, .openai = openai };
        try prepareOverview(init, .{}, entry, .{ .host = different.ops() });
        try std.testing.expect(entry.launch.?.outcome == .ready);
        try std.testing.expectEqual(!openai, entry.needsSignIn());
        if (openai) {
            const binding = entry.binding orelse return error.TestExpectedBinding;
            try std.testing.expectEqualStrings("openai", binding.provider.slice());
            try std.testing.expectEqualStrings("", binding.model.slice());
        }
    }

    var former: provider_selection.Readinesses = .initFill(.configured);
    former.set(@import("connection.zig").Name.parse("removed").?, .configured);
    const removed = try preferences.update(home, .{ .provider = .{ .set = "removed" } }, &former);
    try std.testing.expectError(error.UnsupportedSelectionProvider, prepareOverview(init, .{}, entry, .{ .host = idle.ops() }));
    try std.testing.expectEqual(0, idle.launches);
    try std.testing.expect(try preferences.rememberChat(home, removed.defaults_revision, remembered, .keep));
    try std.testing.expectError(error.UnsupportedSelectionProvider, prepareOverview(init, .{ .provider = "removed" }, entry, .{ .host = idle.ops() }));
    try std.testing.expectEqual(0, idle.launches);

    var mismatch: LaunchFixture = .{ .scenario = .success, .store_identity = other };
    try std.testing.expectError(error.UnsupportedSelectionProvider, prepareOverview(init, .{}, entry, .{ .host = mismatch.ops() }));
    try std.testing.expectEqual(1, mismatch.launches);
    var matching: LaunchFixture = .{ .scenario = .success, .store_identity = identity };
    try prepareOverview(init, .{}, entry, .{ .host = matching.ops() });
    try std.testing.expect(entry.launch.?.outcome == .ready);
    const resumed = existingOverviewBinding(init, store, .{ .store = store }, &entry.launch.?.outcome.ready.facts).?;
    for ([_]new_session_selection.Binding{ entry.binding.?, resumed }) |binding| {
        try std.testing.expectEqualStrings("openai", binding.provider.slice());
        try std.testing.expectEqualStrings("remembered-model", binding.model.slice());
    }

    var failed: LaunchFixture = .{ .scenario = .settings_refusal };
    try prepareOverview(init, .{}, entry, .{ .host = failed.ops() });
    try std.testing.expect(entry.binding == null and !entry.needsSignIn());
    const refusal = entry.launch.?.summary().failed;
    try std.testing.expectEqual(start_report.StartError.settings_invalid, refusal.refusal.?.code);
    try std.testing.expect(refusal.reason() != null);

    const defaults = try preferences.update(home, .{ .store = .{ .set = store }, .provider = .{ .set = "openai" }, .model = .{ .set = "saved-model" } }, &.initFill(.configured));
    try std.testing.expect(try preferences.rememberChat(home, defaults.defaults_revision, .{
        .store = try .from(identity),
        .connection = provider_route.nameOf(.codex),
        .model = try .from("remembered-model"),
        .effort = .high,
    }, .keep));
    for ([_]bool{ true, false }) |same| {
        var fixture: LaunchFixture = .{ .scenario = .already_ready, .openai = !same, .store_identity = if (same) identity else other };
        try prepareOverview(init, .{}, entry, .{ .host = fixture.ops() });
        try std.testing.expect(entry.launch.?.outcome == .ready);
        const attached = existingOverviewBinding(init, store, .{ .store = store }, &entry.launch.?.outcome.ready.facts).?;
        for ([_]new_session_selection.Binding{ entry.binding.?, attached }) |binding| {
            try std.testing.expectEqualStrings(if (same) "codex" else "openai", binding.provider.slice());
            try std.testing.expectEqualStrings(if (same) "remembered-model" else "saved-model", binding.model.slice());
        }
    }
}

test "Host selection round trips every Store placement and interface through defaults resume relaunch and guidance" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &memory, .gpa = gpa, .io = io, .environ_map = &environment, .preopens = .empty };
    const Kind = enum { sqlite, moved_sqlite, mysql };
    const mysql_identity = "0123456789abcdef0123456789abcdef";
    for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |explicit| {
        errdefer std.debug.print("selector kind={s} explicit={}\n", .{ @tagName(kind), explicit });
        const name = try std.fmt.allocPrint(arena, "{s}-{s}", .{ @tagName(kind), if (explicit) "explicit" else "default" });
        const dir = try std.fs.path.join(arena, &.{ tmp.root[0..tmp.root_len], name });
        const data = try std.fs.path.join(arena, &.{ dir, "data" });
        const home = try std.fs.path.join(arena, &.{ dir, "home" });
        const interface = try std.fs.path.join(arena, &.{ dir, "interface" });
        var failure: start_report.Failure = undefined;
        try host_start.savedEdit(init, dir, "providers", "{}", &failure);
        switch (kind) {
            .sqlite => {},
            .moved_sqlite => try host_start.savedEdit(init, dir, "store.sqlite.dir", data, &failure),
            .mysql => try host_start.savedEdit(init, dir, "store.mysql.url", "env:PR5B_NEVER_RESOLVE_LOGIN", &failure),
        }
        if (explicit) try host_start.savedEdit(init, dir, "interface.dir", interface, &failure);
        var home_dir = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{ .permissions = .fromMode(0o700) });
        home_dir.close(io);
        try environment.put("HOME", home);
        const paths = try platform.resolveClientPaths(io, dir);
        try std.testing.expectEqualStrings(dir, paths.host_directory.slice());
        try std.testing.expectEqualStrings(dir, paths.selector());
        try std.testing.expectEqualStrings(switch (kind) {
            .sqlite => dir,
            .moved_sqlite => data,
            .mysql => "",
        }, paths.store_identity.slice());
        const readiness: preferences.Readinesses = .initFill(.configured);
        _ = try preferences.update(home, .{ .store = .{ .set = dir } }, &readiness);
        const saved = try preferences.load(home);
        try std.testing.expectEqualStrings(dir, saved.store.slice());
        const selected = try platform.resolveClientPaths(io, saved.store.slice());
        try std.testing.expectEqualStrings(paths.socket.slice(), selected.socket.slice());
        try std.testing.expectEqualStrings(paths.store_identity.slice(), selected.store_identity.slice());
        try preflightNewSession(io, saved.store.slice(), true);
        for ([_]bool{ false, true }) |ready| {
            errdefer std.debug.print("resume ready={}\n", .{ready});
            const preflight = preflightExistingOverview(io, saved.store.slice());
            if (std.meta.isError(preflight)) std.debug.print("placement-only resume preflight unexpectedly required Host readiness\n", .{});
            try std.testing.expect(!std.meta.isError(preflight));
            const admitted = try preflight;
            try std.testing.expectEqualStrings(dir, admitted.selector());
            var fixture: LaunchFixture = .{ .scenario = if (ready) .already_ready else .success, .store_identity = if (kind == .mysql) mysql_identity else null };
            const result = try gpa.create(HostLaunchResult);
            defer gpa.destroy(result);
            result.* = .{ .outcome = .{ .failed = .{ .cause = .{ .kind = .setup, .err = error.FixtureUninitialized } } } };
            host_start.spawn(init, .{ .dir = admitted.selector() }, fixture.ops(), null, result);
            try std.testing.expect(result.outcome == .ready);
            try std.testing.expectEqual(if (ready) @as(usize, 0) else 1, fixture.launches);
            try std.testing.expectEqualStrings(dir, result.outcome.ready.selector.slice());
            try std.testing.expectEqualStrings(if (kind == .mysql) mysql_identity else paths.store_identity.slice(), result.outcome.ready.facts.store.slice());
            var command: std.Io.Writer.Allocating = .init(gpa);
            defer command.deinit();
            try writeRetainedHostNotice(&command.writer, result.outcome.ready.selector.slice(), .assignments);
            var word: std.Io.Writer.Allocating = .init(gpa);
            defer word.deinit();
            try TerminalText.writeShellWord(&word.writer, dir);
            try std.testing.expect(std.mem.endsWith(u8, command.written(), try std.fmt.allocPrint(arena, "{s}\n", .{word.written()})));
            const handoff = @import("relaunch_handoff.zig");
            const bytes = try handoff.encode(gpa, .{ .v = 1, .store = dir, .overview = .{ .bytes = "overview α", .cursor = 3 }, .drafts = &.{.{ .id = "aaaaaa", .snapshot = .{ .bytes = "draft β", .cursor = 2 } }}, .line = "Host restart receipt" });
            defer gpa.free(bytes);
            const path = try handoff.writeEncoded(init, home, bytes);
            defer gpa.free(path);
            try environment.put("RUI_RELAUNCH", path);
            const restored = (try RelaunchStartup.read(init, dir)).?;
            defer restored.handoff.deinit();
            try std.testing.expectEqualStrings(dir, restored.paths.selector());
            try std.testing.expectEqualStrings("draft β", restored.handoff.value.drafts[0].snapshot.bytes);
            try std.testing.expectEqualStrings("overview α", restored.handoff.value.overview.bytes);
            try std.testing.expectEqual(@as(usize, 3), restored.handoff.value.overview.cursor);
            var argv: [7][]const u8 = undefined;
            const args = relaunchArguments("/target/bin/rui", restored.paths.selector(), .{}, &argv);
            try std.testing.expectEqualStrings(dir, args[2]);
            var lease_paths = paths;
            lease_paths.host_directory.len = 0;
            lease_paths.store_identity = result.outcome.ready.facts.store;
            platform.retainReachableDirectory(&lease_paths, io, dir);
            try std.testing.expectEqualStrings(dir, lease_paths.selector());
        }
        try saveScopedOpenAI(init, dir);
        var unserved: LaunchFixture = .{ .scenario = .already_ready, .openai = false, .store_identity = if (kind == .mysql) mysql_identity else null };
        const entry = try gpa.create(OverviewEntry);
        defer gpa.destroy(entry);
        try prepareOverview(init, .{ .store = dir, .provider = "openai", .model = "test-model" }, entry, .{ .host = unserved.ops() });
        try std.testing.expectEqual(host_launch.Result.Cause.Kind.provider_unserved, entry.launch.?.outcome.failed.cause.kind);
        try std.testing.expectEqualStrings(dir, entry.launch.?.outcome.failed.store.slice());
    };
}
