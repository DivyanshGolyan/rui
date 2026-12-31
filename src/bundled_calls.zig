const std = @import("std");
const connection = @import("connection.zig");
const tool_record = @import("tool_record.zig");
const bash = @import("bash.zig");
const codecs = @import("codecs.zig");
const model_observation = @import("model_observation.zig");
const protocol = @import("protocol.zig");
const store_module = @import("store.zig");
const ModelLists = @import("ModelLists.zig");
const tools = @import("tools.zig");
const child_model_choice = @import("child_model_choice.zig");
const child_environment = @import("child_environment.zig");
const find_tools = @import("find_tools.zig");
const read_transcript = @import("read_transcript.zig");
const search_sessions = @import("search_sessions_tool.zig");
const session_skills = @import("session_skills.zig");
const session_id = @import("session_id.zig");
const stop_tool = @import("stop_action_tool.zig");
const action_page = @import("action_read.zig");
const Parked = @import("ready_set.zig").Parked;

const AgentSend = struct {
    parsed: store_module.Store.AgentMessage,
    lookup: store_module.LaneRead = undefined,
    send: ?store_module.MailHop = null,
};
const AgentSpawn = struct {
    args: tools.core_tools.StartAgent = undefined,
    choice: store_module.LaneRead = undefined,
    candidates: [connection.max_served]model_observation.Availability = undefined,
    route: ?store_module.Store.ModelConnectionChoice = null,
    inheritance: ?child_environment.Inheritance = null,
    prepared: session_skills.PreparedMessage = .{},
    birth: ?store_module.Birth = null,
    key: [128]u8 = undefined,
    result: [tool_record.HostToolSet.max_refusal_message_bytes]u8 = undefined,

    fn savedProvider(spawn: *const AgentSpawn) ?connection.Name {
        return if (spawn.choice.query.choice.answer) |found| found.provider else null;
    }
};

pub fn Bind(comptime Run: type, comptime NativeTurn: type, comptime Home: type) type {
    return struct {
        pub const CoreCall = struct {
            parked: Parked = undefined,
            target: *action_page.Request = undefined,
            result: *action_page.Read = undefined,
            memory: std.heap.ArenaAllocator,
            input: store_module.CoreActionInput,
            bytes: []u8 = &.{},
            reader: ?store_module.ContentReader = null,
            skill: protocol.SkillRequest = .{},
            snapshot: ModelLists.Snapshot = undefined,
            transcript: ?*read_transcript.Reading = null,
            remote: ?*store_module.LaneUnit.TranscriptLoan = null,
            message: ?*AgentSend = null,
            spawn: ?*AgentSpawn = null,
            parked_on: ?*const store_module.LaneLoan = null,

            pub fn deinit(call: *CoreCall) void {
                if (call.reader) |*reader| reader.close();
                const allocator = call.memory.child_allocator;
                if (call.spawn) |spawn| if (spawn.inheritance) |*inheritance| inheritance.deinit(allocator);
                call.memory.deinit();
                allocator.destroy(call);
            }

            fn argumentLength(call: *const CoreCall) !?usize {
                const len = call.input.arguments.reference.length;
                const max: usize = switch (call.input.tool) {
                    .curr_time => 256,
                    .stop_action => tools.core_tools.stop_action_max_argument_bytes,
                    .search_sessions => search_sessions.max_argument_bytes,
                    .read_transcript => tools.core_tools.read_transcript_max_argument_bytes,
                    .list_models => 4096,
                    .skill => tools.core_tools.skill_max_argument_bytes,
                    .find_tools => tools.core_tools.find_tools_max_argument_bytes,
                    .list_mcp_servers, .configure_mcp_server => @import("host_settings.zig").max_document_bytes,
                    .start_agent => tools.core_tools.start_agent_max_argument_bytes,
                    .message_agent => return std.math.cast(usize, len) orelse error.CorruptStore,
                };
                return if (len <= max) @intCast(len) else null;
            }

            pub fn read(call: *CoreCall, native: *NativeTurn, home: *Home) !void {
                if (try call.argumentLength()) |len| call.bytes = try call.memory.allocator().alloc(u8, len);
                return call.advanceArguments(native, home, 0, {});
            }

            fn advanceArguments(call: *CoreCall, native: *NativeTurn, home: *Home, offset: usize, received: anyerror!void) !void {
                const unit = &home.link.unit;
                if (!try unit.readable(call.input.binding.session, "core call arguments", received)) return home.clearCore();
                if (offset == call.bytes.len) return executeCore(home, native);
                if (offset == 0) {
                    call.reader = @as(store_module.ContentReader, undefined);
                    call.reader.?.openReply(native.run.shared.store.locate(unit.lane, call.input.arguments), false);
                }
                try call.window(unit, offset);
            }

            fn window(call: *CoreCall, unit: *store_module.LaneUnit, start: usize) !void {
                const end = @min(call.bytes.len, start + store_module.ContentReader.content_window_bytes);
                _ = try unit.submit(.{ .arguments = .{ .reader = &call.reader.?, .start = start, .into = call.bytes[start..end] } });
            }

            fn execute(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit) !void {
                const arena = call.memory.allocator();
                const bytes = call.bytes;
                const too_long = call.input.arguments.reference.length > bytes.len;
                const binding = call.input.binding;
                switch (call.input.tool) {
                    .stop_action => {
                        const parsed: stop_tool.Parsed = if (too_long) .{ .rejected = "arguments exceed 4096 bytes" } else try stop_tool.parse(arena, bytes);
                        if (parsed == .rejected) return call.resolve(run, unit, false, try stop_tool.refusal(arena, parsed.rejected));
                        call.target = try arena.create(action_page.Request);
                        call.target.* = .{ .session = call.input.session, .action_id = parsed.action };
                        _ = try unit.submit(.{ .stop = .{ .binding = binding, .target = parsed.action, .faults = run.shared.probes.storeFaults(.action_result) } });
                    },
                    .search_sessions => switch (try search_sessions.parse(arena, if (too_long) null else bytes)) {
                        .rejected => |message| return call.resolve(run, unit, false, message),
                        .request => |request| {
                            const page = try arena.create(@import("session_search.zig").Page);
                            const found = try search_sessions.answer(arena, page, unit.searchCorpus(&request, page));
                            return call.resolve(run, unit, found.succeeded, found.text);
                        },
                    },
                    .read_transcript => {
                        const outline = try arena.create(read_transcript.Reading);
                        outline.* = .{};
                        call.transcript = outline;
                        const check: tools.core_tools.ReadTranscriptCheck = if (too_long) .{ .rejected = "the arguments take more than 4096 bytes" } else try tools.core_tools.checkReadTranscript(arena, bytes, &outline.arguments);
                        if (check == .rejected) return call.resolve(run, unit, false, try read_transcript.refusal(arena, check.rejected));
                        const question = try outline.start(arena, call.input.session.slice());
                        try call.submitTranscript(run, unit, .{ .transcript = question });
                    },
                    .curr_time => {
                        if (!try CurrentTime.valid(arena, bytes)) return call.resolve(run, unit, false, CurrentTime.refusal);
                        const buf = try arena.create([64]u8);
                        try call.resolve(run, unit, true, @import("codecs/responses_clock.zig").answer(std.Io.Clock.real.now(run.shared.io).toSeconds(), buf));
                    },
                    .list_models => {
                        const request = try ListModels.parse(arena, bytes) orelse return call.resolve(run, unit, false, ListModels.refusal);
                        call.snapshot = try ListModels.snapshotFor(run, arena, &call.input, request);
                        _ = try unit.submit(.{ .catalog = .{ .arena = arena, .need = try call.snapshot.selection(arena) } });
                    },
                    .skill => {
                        const check: tools.core_tools.StartAgentCheck = if (too_long) .{ .rejected = "the arguments take more than 4096 bytes" } else try tools.core_tools.checkSkill(arena, bytes, &call.skill);
                        if (check == .rejected) return call.settleSkill(run, unit, .{ .failed = .{ .code = .skills_unavailable, .bytes = check.rejected } });
                        _ = try unit.submit(.{ .skill_context = .{ .arena = arena, .session = call.input.session.slice(), .reload = call.skill.operation == .reload } });
                    },
                    .find_tools => {
                        const query = try arena.create(find_tools.Call);
                        query.* = if (too_long) .{ .refusal = tools.core_tools.find_tools_too_long } else try find_tools.parse(arena, bytes);
                        if (query.reloads()) query.words.report = try findToolsReload(run, arena);
                        _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .find_tools = .{ .binding = binding, .arena = arena, .words = &query.words, .refusal = query.refusal } } } });
                    },
                    .message_agent => {
                        const message = try arena.create(AgentSend);
                        message.* = .{ .parsed = try .parse(arena, bytes) };
                        call.message = message;
                        const target = message.parsed.id.slice();
                        if (!session_id.valid(target)) return call.postMessage(run, null);
                        message.lookup = .{ .query = .{ .birth = .{ .target = target } } };
                        try call.lend(run, run.shared.store.bindToRef(target), &message.lookup.loan, target);
                    },
                    .start_agent => {
                        const spawn = try arena.create(AgentSpawn);
                        spawn.* = .{};
                        call.spawn = spawn;
                        const check: tools.core_tools.StartAgentCheck = if (too_long)
                            .{ .rejected = std.fmt.comptimePrint("the arguments take more than {d} bytes", .{tools.core_tools.start_agent_max_argument_bytes}) }
                        else
                            try tools.core_tools.checkStartAgentWithPresets(arena, bytes, run.settings.presets, &spawn.args);
                        if (check == .rejected) return call.refuseStart(run, unit, check.rejected);
                        const args = &spawn.args;
                        try args.inheritCallingRoute(call.input.calling_model.slice(), call.input.calling_connection);
                        const configured = args.namedProvider();
                        if (!args.explicit_model) return call.chooseModel(run, unit, .{ .inherited_or_preset = configured orelse call.input.calling_connection });
                        if (configured) |name| return call.chooseModel(run, unit, .{ .explicit = name });
                        spawn.choice = .{ .query = .{ .choice = .{ .session = call.input.session.slice(), .model = args.requestedModel() } } };
                        try call.lend(run, unit.lane, &spawn.choice.loan, call.input.session.slice());
                    },
                    .list_mcp_servers, .configure_mcp_server => unreachable,
                }
            }

            fn lend(call: *CoreCall, run: *Run, target: *store_module.Store.WaitingLane, loan: *store_module.LaneLoan, session: []const u8) !void {
                call.parked_on = try target.lend(loan, session, store_module.LaneUnit.dispatchWake(run.shared.lifecycle.dispatchSender()));
            }

            pub fn resumeParked(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit) !enum { pending, finished } {
                call.parked_on = null;
                switch (call.input.tool) {
                    .read_transcript => try call.resumeTranscript(run, unit, call.remote.?.result()),
                    .message_agent => {
                        const message = call.message.?;
                        if (message.send) |*hop| {
                            try Home.settled(hop.loan.result);
                            return .finished;
                        }
                        try message.lookup.loan.result;
                        try call.postMessage(run, if (message.lookup.query.birth.answer) |found| found.birth_id else null);
                    },
                    .start_agent => {
                        const spawn = call.spawn.?;
                        if (spawn.birth) |*birth| {
                            try Home.settled(birth.loan.result);
                            return .finished;
                        }
                        try spawn.choice.loan.result;
                        if (run.shared.model_lists.request(.use).wake) run.shared.lifecycle.wakeDispatch();
                        const arena = call.memory.allocator();
                        call.snapshot = try run.shared.model_lists.capture(arena, .{ .discovery = .{ .model = spawn.args.requestedModel() } });
                        _ = try unit.submit(.{ .catalog = .{ .arena = arena, .need = try call.snapshot.selection(arena) } });
                    },
                    .find_tools, .list_models, .search_sessions, .skill, .stop_action, .curr_time, .list_mcp_servers, .configure_mcp_server => unreachable,
                }
                return .pending;
            }

            fn postMessage(call: *CoreCall, run: *Run, birth: ?u64) !void {
                const message = call.message.?;
                message.send = .sending(.{ .binding = call.input.binding, .target = message.parsed.id.slice(), .birth = birth, .message = message.parsed.text }, run.shared.probes.storeFaults(.action_result));
                call.parked_on = try message.send.?.dispatch(run.shared.store, store_module.LaneUnit.dispatchWake(run.shared.lifecycle.dispatchSender()));
            }

            fn chooseModel(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, request: child_model_choice.Request) !void {
                const spawn = call.spawn.?;
                const model = spawn.args.requestedModel();
                const transition = child_model_choice.transition(request, model, run.shared.usage);
                const accepted = switch (transition) {
                    .start => |accepted| accepted,
                    .fail => |*failure| {
                        if (failure.refresh) |*refresh| {
                            for (refresh.connections()) |name| _ = run.shared.model_lists.request(.{ .live = name });
                            run.shared.lifecycle.wakeDispatch();
                        }
                        return call.refuseStart(run, unit, failure.kind.reason());
                    },
                };
                if (accepted.remember) |name| {
                    spawn.route = .{ .model = model, .connection = try spawn.args.useProvider(name) };
                }
                _ = try unit.submit(.{ .skill_context = .{ .arena = call.memory.allocator(), .session = call.input.session.slice(), .reload = false } });
            }

            fn refuseStart(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, reason: []const u8) !void {
                const text = try std.fmt.allocPrint(call.memory.allocator(), "Rui could not start the agent: {s}. Nothing was started.", .{reason});
                try call.resolve(run, unit, false, text);
            }

            fn birthAgent(call: *CoreCall, run: *Run, workspace: []const u8) !void {
                const arena = call.memory.allocator();
                const spawn = call.spawn.?;
                const store = run.shared.store;
                const session = call.input.session.slice();
                spawn.inheritance = try child_environment.Inheritance.init(run.shared.environments, session, run.shared.allocator, arena);
                const committed = spawn.inheritance.?.messageCallback();
                spawn.prepared = try session_skills.prepareCreation(arena, run.shared.allocator, run.shared.io, workspace, run.settings.bash_facts.home, .{ .bytes = spawn.args.task });
                var input: store_module.BirthInput = .{
                    .io = store.io,
                    .served = undefined,
                    .tools = undefined,
                    .binding = call.input.binding,
                    .caller = session,
                    .task = undefined,
                    .attached = undefined,
                    .configuration = undefined,
                    .committed = committed,
                    .initial_skills = spawn.prepared.initial,
                    .captured = if (spawn.prepared.captured) |*value| value else null,
                    .choice = spawn.route,
                    .result_buffer = &spawn.result,
                };
                spawn.args.describe(&input);
                spawn.birth = store_module.agentBirth(store, input, &spawn.key, run.shared.probes.storeFaults(.action_result));
                call.parked_on = try spawn.birth.?.dispatch(store, store_module.LaneUnit.dispatchWake(run.shared.lifecycle.dispatchSender()));
            }

            fn submitTranscript(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, request: store_module.LaneUnit.Request) !void {
                const target = run.shared.store.bindToRef(call.transcript.?.request.session.slice());
                if (target == unit.lane) {
                    _ = try unit.submit(request);
                    return;
                }
                const job = call.remote orelse try call.memory.allocator().create(store_module.LaneUnit.TranscriptLoan);
                call.parked_on = try job.post(target, call.transcript.?.request.session.slice(), run.shared.lifecycle.dispatchSender(), request);
                call.remote = job;
            }

            fn resumeTranscript(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, completed: anyerror!store_module.LaneUnit.Result) !void {
                call.advanceTranscript(run, unit, completed) catch |err| {
                    call.remote = null;
                    const answer = try call.transcript.?.failure(call.memory.allocator(), err);
                    try call.resolve(run, unit, answer.succeeded, answer.text);
                };
            }

            fn advanceTranscript(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, completed: anyerror!store_module.LaneUnit.Result) !void {
                const arena = call.memory.allocator();
                const transcript = call.transcript.?;
                if (try transcript.acceptRound(arena, try completed)) |request| return call.submitTranscript(run, unit, request);
                if (transcript.nextWindow()) |win| {
                    const target = run.shared.store.bindToRef(transcript.request.session.slice());
                    try call.submitTranscript(run, unit, win.request(run.shared.store, target, &call.reader));
                    return;
                }
                call.remote = null;
                return call.resolve(run, unit, true, try transcript.finish(arena));
            }

            fn resolve(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, succeeded: bool, text: []const u8) !void {
                _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .resolve_core = .{ .binding = call.input.binding, .code = if (succeeded) .succeeded else .failed, .result = text } } } });
            }

            fn settleSkill(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, value: store_module.CapturedSkill) !void {
                const arena = call.memory.allocator();
                const captured = try arena.create(store_module.CapturedSkill);
                captured.* = value;
                _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .settle_skill = .{ .binding = call.input.binding, .allocator = arena, .captured = captured } } } });
            }
        };

        pub fn findToolsReload(run: *Run, arena: std.mem.Allocator) ![]const u8 {
            const asked = try run.execution.askMcpLists(arena, null);
            defer arena.free(asked);
            var out: std.Io.Writer.Allocating = .init(arena);
            try find_tools.writeReload(&out.writer, asked);
            return out.written();
        }

        const CurrentTime = struct {
            const refusal = "Expected an empty object.";

            fn valid(arena: std.mem.Allocator, bytes: []const u8) !bool {
                _ = std.json.parseFromSliceLeaky(struct {}, arena, bytes, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return false,
                };
                return true;
            }
        };

        pub const ListModels = struct {
            const refusal = "Use an optional connection name or model ID, and an optional boolean refresh.";

            fn snapshotFor(run_state: *Run, arena: std.mem.Allocator, input: *const store_module.CoreActionInput, request: Request) !ModelLists.Snapshot {
                const query: ModelLists.Query = if (request.model) |id| .{ .model = id } else .{ .connection = request.connection orelse input.calling_connection };
                const lists = run_state.shared.model_lists;
                const receipt = lists.request(if (request.refresh) .{ .manual = switch (query) {
                    .connection => |name| name,
                    .model => null,
                } } else .use);
                if (receipt.wake) run_state.shared.lifecycle.wakeDispatch();
                return lists.capture(arena, .{ .discovery = query });
            }

            fn render(run_state: *Run, arena: std.mem.Allocator, snapshot: ModelLists.Snapshot, facts: []const @import("model_catalog.zig").Entry) ![]const u8 {
                var out: std.Io.Writer.Allocating = .init(arena);
                try out.writer.writeAll("{");
                _ = try snapshot.write(&out.writer, facts, run_state.shared.usage);
                try out.writer.writeAll(",\"presets\":[");
                for (run_state.settings.presets, 0..) |preset, index| {
                    if (index != 0) try out.writer.writeByte(',');
                    try std.json.Stringify.encodeJsonString(preset.name, .{}, &out.writer);
                }
                try out.writer.writeAll("]}");
                return out.written();
            }

            pub const Request = struct {
                connection: ?connection.Name = null,
                model: ?[]const u8 = null,
                refresh: bool = false,
            };

            fn read(store: *store_module.Store, arena: std.mem.Allocator, input: *const store_module.CoreActionInput) !?Request {
                if (input.arguments.reference.length > 4096) return null;
                const bytes = try arena.alloc(u8, @intCast(input.arguments.reference.length));
                try store.readCoreArguments(input, bytes);
                return parse(arena, bytes);
            }

            pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !?Request {
                const Parsed = struct { connection: ?[]const u8 = null, model: ?[]const u8 = null, refresh: bool = false };
                const parsed = std.json.parseFromSliceLeaky(Parsed, arena, bytes, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
                if (parsed.connection != null and parsed.model != null) return null;
                if (parsed.model) |id| if (!@import("model_capability.zig").validModelSyntax(id)) return null;
                return .{
                    .connection = if (parsed.connection) |name| connection.Name.parse(name) orelse return null else null,
                    .model = parsed.model,
                    .refresh = parsed.refresh,
                };
            }
        };

        fn executeCore(home: *Home, native: *NativeTurn) !void {
            const call = home.core_call.?;
            const run = native.run;
            switch (call.input.tool) {
                .list_mcp_servers, .configure_mcp_server => {
                    defer home.clearCore();
                    return home.link.local.manage(native.attempts, native.results(), &home.link.unit, run.settings.mcp_management, &call.input, call.bytes);
                },
                else => {
                    try call.execute(run, &home.link.unit);
                    home.park();
                },
            }
        }

        fn stopResult(result: @FieldType(store_module.LaneUnit.Result, "stopped")) !stop_tool.Next {
            const outcome = result catch |err| return if (err == error.StaleActionAttemptBinding) .done else err;
            return stop_tool.afterStop(outcome);
        }

        pub fn finish(native: *NativeTurn, home: *Home, completed: store_module.LaneUnit.Result) !void {
            const run = native.run;
            const unit = &home.link.unit;
            switch (completed) {
                .stopped => |result| {
                    const call = home.core_call.?;
                    const arena = call.memory.allocator();
                    switch (try stopResult(result)) {
                        .done => home.clearCore(),
                        .refused => |reason| return call.resolve(run, unit, false, try stop_tool.refusal(arena, reason)),
                        .read => {
                            call.result = try arena.create(action_page.Read);
                            _ = try unit.submit(.{ .action_read = .{ .arena = arena, .request = call.target, .out = call.result } });
                        },
                    }
                    return;
                },
                .action_read => |result| {
                    try result;
                    const call = home.core_call.?;
                    return call.resolve(run, unit, true, try stop_tool.render(call.memory.allocator(), call.result));
                },
                .transcript, .parts => {
                    try home.core_call.?.resumeTranscript(run, unit, completed);
                    return home.park();
                },
                .skill_context => |result| {
                    const call = home.core_call.?;
                    const context = try result;
                    if (call.input.tool == .start_agent) {
                        try call.birthAgent(run, context.workspace);
                        return home.park();
                    }
                    const capture = try session_skills.captureFrom(call.memory.allocator(), run.shared.allocator, run.shared.io, context.workspace, context.catalog, &call.skill, run.settings.bash_facts.home, .{ .latest = context.latest });
                    return call.settleSkill(run, unit, capture);
                },
                .catalog => |result| {
                    const call = home.core_call.?;
                    if (call.input.tool == .start_agent) {
                        const spawn = call.spawn.?;
                        return call.chooseModel(run, unit, .{ .lookup = .{ .saved = spawn.savedProvider(), .candidates = call.snapshot.observeModel(try result, run.shared.usage, &spawn.candidates) } });
                    }
                    const text = try ListModels.render(run, call.memory.allocator(), call.snapshot, try result);
                    return call.resolve(run, unit, true, text);
                },
                .arguments => |a| {
                    if (home.core_call) |call| {
                        std.debug.assert(a.reader == &call.reader.?);
                        if (call.transcript != null) {
                            try call.resumeTranscript(run, unit, completed);
                            return home.park();
                        }
                        return call.advanceArguments(native, home, @intCast(a.start + a.length), a.result);
                    }
                    try a.result;
                    bash.Preparation.acceptWindow(a.reader, a.start, a.length);
                    return;
                },
                else => unreachable,
            }
        }
    };
}
