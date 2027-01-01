const std = @import("std");
const os = @import("os");
const socket_os = os.socket;
const platform = @import("platform.zig");
const protocol = @import("protocol.zig");
const mutation_answer = @import("mutation_answer.zig");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");
const command_spec = @import("command_spec.zig");
const core_tools = @import("core_tools.zig");
const failed_responses = @import("failed_responses.zig");
const host_drain = @import("host_drain.zig");
const host_reply = @import("host_reply.zig");
const named_scratch = @import("named_scratch.zig");
const output_retention = @import("output_retention.zig");
const SessionEnvironments = @import("SessionEnvironments.zig");
const InputCapture = @import("InputCapture.zig");
const server_import = @import("server_import.zig");
const server_mcp_relist = @import("server_mcp_relist.zig");
const ModelLists = @import("ModelLists.zig");
const ConnectionUsage = @import("ConnectionUsage.zig");
const UsageAsks = @import("UsageAsks.zig");
const server_host = @import("server_host.zig");
const execution_owner = @import("execution_owner.zig");
const server_reply = @import("server_reply.zig");
const server_mcp_settings = @import("server_mcp_settings.zig");
const TestObservation = @import("TestObservation.zig");
const session_list_reply = @import("session_list_reply.zig");
const session_report_reply = @import("session_report_reply.zig");
const store_module = @import("store.zig");
const line_intake = @import("line_intake.zig");
const intake_transitions = @import("intake_transitions.zig");
const host_request = @import("host_request.zig");
const wire_request = @import("wire_request.zig");
const heap_unfilled = @import("heap_unfilled.zig");
const activity_reply = @import("activity_reply.zig");
const builtin = @import("builtin");
const TestParts = if (builtin.is_test) @import("server_host_testing.zig").TestParts else void;
const sendReply = server_reply.sendReply;
const Fixture = if (builtin.is_test) @import("server_host_testing.zig").Fixture else void;
const Lifecycle = server_host.Lifecycle;
const Probes = server_host.Probes;
const Answer = server_reply.Answer;
const Reply = server_reply.Reply;
const ControlTiming = server_reply.ControlTiming;
const refuse = server_reply.refuse;
const createUnfilled = heap_unfilled.createUnfilled;
const nowNs = server_host.nowNs;

pub const Prepared = struct {
    socket: std.posix.fd_t,
    drop: DropMode,
    instance: ?protocol.InstanceId,
    needs_instance: bool,
    number: u64,
    accepted_at_ns: u64,
    request: *wire_request.Request,
    environment: ?*SessionEnvironments.Offer,
    parts: ?@import("InputCapture.zig").Loan,
    retained_scratch: *?named_scratch.Owner,
};

pub const DropMode = enum { none, before_admission, during_admission, after_commit };

pub const Shared = struct {
    mcp_management: ?*@import("mcp_management.zig").Manager = null,
    io: std.Io,
    allocator: std.mem.Allocator,
    lease: *platform.StoreLease,
    store: *store_module.Store,
    lifecycle: *Lifecycle,
    probes: *Probes,
    retention: *output_retention.Queue,
    model_lists: *ModelLists,
    usage: *ConnectionUsage,
    usage_asks: *UsageAsks,
    scratch_used: *const std.atomic.Value(u64),
    environments: ?*SessionEnvironments,
    open_lines: ?*const line_intake.OpenLines = null,
};

pub const Facts = struct {
    instance: protocol.InstanceId,
    intake_capacity: usize,
    descriptor_soft_limit: ?usize,
    started_at: u64,
    settings_digest: ?@import("host_settings_handoff.zig").Digest,
    served: protocol.Served,
    presets: []const core_tools.Preset,
    bash_home: ?[]const u8,
};

fn factsOf(usage: *ConnectionUsage, entries: []const provider_route.Entry, out: []protocol.UsageFact) void {
    for (entries, out) |entry, *fact| fact.* = usage.fact(entry.name);
}

const skill_owner = @import("session_skills.zig");
const agents_md = @import("agents_md.zig");
const Install = struct {
    environments: *SessionEnvironments,
    offer: *SessionEnvironments.Offer,

    fn callback(self: *Install, environments: ?*SessionEnvironments, allocator: std.mem.Allocator, command: *const wire_request.MessageCommand, offer: ?*SessionEnvironments.Offer, inheritance: *@import("child_environment.zig").Inheritance, scratch: std.mem.Allocator) !?store_module.Store.MessageCommitted {
        if (command.configuration) |*config| if (config.parent.state == .value) {
            inheritance.* = try .init(environments, config.parent.value.slice(), allocator, scratch);
            return inheritance.messageCallback();
        };
        self.* = .{ .environments = environments orelse return null, .offer = offer.? };
        return .{ .context = self, .call = call };
    }

    fn configured(environments: ?*SessionEnvironments, allocator: std.mem.Allocator, command: *const wire_request.ConfigureCommand, scratch: std.mem.Allocator) !@import("child_environment.zig").Inheritance {
        if (command.session.len != 0 or command.configuration.parent.state != .value) return .{ .environments = null };
        return .init(environments, command.configuration.parent.value.slice(), allocator, scratch);
    }

    fn call(context: *anyopaque, admission: store_module.Store.MessageAdmission) void {
        const install: *@This() = @ptrCast(@alignCast(context));
        install.environments.offer(admission.session, .{
            .origin = if (admission.from_peer) .peer else .person,
            .admission = admission.admission_id,
        }, install.offer);
    }
};

const ModelRead = struct { snapshot: ModelLists.Snapshot, generation: u64 };
const ServiceRead = struct { request: *store_module.ClientRequest, models: *ModelRead };

pub const Client = struct {
    request: store_module.ClientRequest,
    models: ModelRead = undefined,
    importing: ?*server_import.ItemFlow = null,
    capture: ?*store_module.SessionReportCapture = null,
    report: ?*SessionReportState = null,
    timing: ControlTiming = undefined,
    install: Install = undefined,
    inheritance: @import("child_environment.zig").Inheritance = .{ .environments = null },
    configuration: *const wire_request.ConfigureCommand = undefined,
    preset: ?*store_module.PresetDecision = null,
    reload: ?*store_module.CapturedSkill = null,

    pub fn init(replies: *Replies, wake: store_module.ClientRequest.Wake) Client {
        return .{
            .request = .{ .store = replies.store, .wake = wake, .memory = .init(replies.allocator) },
        };
    }

    pub fn deinit(client: *Client) void {
        if (client.importing) |flow| flow.deinit();
        if (client.capture) |capture| capture.deinit();
        if (client.report) |state| state.capture.deinit();
        client.inheritance.deinit(client.request.memory.child_allocator);
        client.request.deinit();
    }

    pub fn ready(client: *const Client) bool {
        return client.request.state() == .returned;
    }

    pub fn pending(client: *const Client) bool {
        return client.request.state() != .idle;
    }

    fn savedSource(request: *const wire_request.Request) store_module.ClientRequest.SavedSource {
        return switch (request.*) {
            .read_result => |*command| .{ .result = command.key.slice() },
            inline .read_action_arguments, .read_action_call_id => |*command, tag| .{ .action = .{
                .session = command.session.slice(),
                .id = command.action_id,
                .field = if (tag == .read_action_call_id) .call_id else .arguments,
            } },
            else => unreachable,
        };
    }

    pub fn prepare(client: *Client, self: *Replies, reply: *Reply, prepared: Prepared) !void {
        const service = switch (prepared.request.*) {
            .configure, .message, .session_stop, .session_archive, .model_interruption, .permission_decision, .inspect_session, .read_result, .read_action, .read_action_arguments, .read_action_call_id, .session_pin, .session_retry, .action_background, .action_stop, .action_publish, .app_call_claim, .app_call_result, .history_import_begin, .history_import_item, .history_import_seal => false,
            .diagnostics, .model_list, .skill_suggestions => true,
            else => return self.prepare(reply, prepared),
        };
        if (!client.pending() and !try self.admit(reply, prepared)) return;
        const result = if (service)
            self.replyService(reply, prepared.request, .{ .request = &client.request, .models = &client.models })
        else
            client.advance(self, reply, prepared);
        result catch |err| switch (err) {
            error.SessionDamaged => return self.refuseRead(reply, "client request", err),
            error.MultiLaneRequiresExistingSession => switch (prepared.request.*) {
                .read_action, .read_action_call_id, .read_action_arguments => return self.actionError(reply, error.ActionNotFound),
                else => return err,
            },
            error.MultiLaneDispatchUnavailable => return refuse(reply, 503, .host_unavailable, "multi_lane_dispatch_unavailable"),
            error.StoreFenced => {
                self.fenceIfStoreFailed("client request", err);
                return refuse(reply, 503, .host_unavailable, "multi_lane_dispatch_unavailable");
            },
            else => return err,
        };
    }

    fn advance(client: *Client, replies: *Replies, reply: *Reply, prepared: Prepared) !void {
        const request = &client.request;
        switch (prepared.request.*) {
            .history_import_begin, .history_import_item, .history_import_seal => return replies.replyHistoryImport(reply, prepared, request, &client.importing),
            else => {},
        }
        const result = request.collect() catch |err| {
            if (err == error.SessionNotFound and prepared.request.* == .configure) return client.unknownSession(replies);
            return replies.requestFailed(reply, prepared.request, err);
        };
        if (result == .redirected) return;
        switch (prepared.request.*) {
            .read_action => |*command| {
                if (result == .start) return request.submitRead(.{ .action_page = command });
                try replyJson(reply, 200, protocol.action_read_reply.max_bytes, host_reply.renderActionRead, .{result.action_page});
            },
            .read_result, .read_action_arguments, .read_action_call_id => {
                if (result == .start) {
                    const capture = try request.arena().create(store_module.SessionReportCapture);
                    client.capture = capture;
                    (ReportScratch{ .replies = replies }).begin(capture, prepared.number) catch |err| {
                        if (err == error.ReportScratchCleanupFailed) return ReportScratch.cleanupFailed(replies, reply, "content scratch cleanup", err);
                        return replies.refuseRead(reply, "content capture", err);
                    };
                    return request.submitRead(.{ .saved_content = .{
                        .capture = capture,
                        .source = savedSource(prepared.request),
                    } });
                }
                const report = client.capture.?.seal() catch |err| return replies.refuseRead(reply, "content capture", err);
                _ = try reply.start(.{ .report = .{ .status = 200, .content_type = "text/plain; charset=utf-8", .value = report } }, .{});
            },
            .action_publish => |*command| {
                if (result == .action_publish) return Replies.answerPublication(reply, .from(result.action_publish));
                return replies.replyActionPublish(reply, command, request);
            },
            .app_call_claim => |*command| return replies.replyAppCallClaim(reply, command, request, result),
            .app_call_result => |*command| return replies.replyAppCallResult(reply, command, request, result),
            .inspect_session => |*inspect| {
                const session = inspect.session.slice();
                switch (inspectStep(inspect, result == .start)) {
                    .unknown => return replies.requestFailed(reply, prepared.request, error.SessionNotFound),
                    .read_failed => |selection| return request.submitRead(.{ .report = .{
                        .session = session,
                        .failed = .{ .operation = selection.operation, .attempt = selection.attempt },
                    } }),
                    .answer_failed => |selection| {
                        const binding = result.report.? catch |err| return replies.failedResponseRefused(reply, err);
                        return replies.replyFailedResponse(reply, binding, selection.part, prepared.number);
                    },
                    .read => |profile| {
                        const state = try request.arena().create(SessionReportState);
                        state.begin(replies, prepared.number) catch |err| return replies.reportFailure(reply, err);
                        client.report = state;
                        if (profile == .full) return request.submitRead(.{ .report = .{ .session = session, .full = &state.reply } });
                        return request.inspect(session, &state.reply);
                    },
                    .answer => return replies.sendInspection(reply, inspect, client.report.?),
                }
            },
            inline .session_stop, .session_archive, .model_interruption, .session_pin, .session_retry, .action_background, .action_stop, .permission_decision => |*command, tag| {
                const kind = comptime @field(command_spec.CommandKind, @tagName(tag));
                const op = comptime @field(store_module.ClientRequest.Operation, @tagName(tag));
                if (result == .start) {
                    client.timing = .init(replies.probes, replies.io, command.key, @tagName(tag), prepared.accepted_at_ns);
                    return request.write(op, command, {}, replies.probes.storeFaults(.{ .control = client.timing.storeTrace() }));
                }
                return replies.answerControl(reply, prepared.drop, kind, controlSubject(kind, command), @field(result, @tagName(tag)), client.timing, command.key.slice());
            },
            .configure => |*command| {
                if (result != .configure) return client.configure(replies, command, result);
                _ = try replies.answerMutation(reply, prepared.drop, .configure, command.session.slice(), result.configure);
            },
            .message => |*command| {
                if (result != .message) {
                    const input = try skill_owner.messageStep(request, replies.allocator, replies.io, replies.bash_home, command, prepared.parts, result) orelse return;
                    return client.saveMessage(replies, command, prepared, input);
                }
                _ = try replies.answerMutation(reply, prepared.drop, .message, command.session.slice(), result.message);
            },
            else => unreachable,
        }
    }

    const InspectStep = union(enum) {
        unknown,
        read_failed: protocol.FailedResponseExport,
        answer_failed: protocol.FailedResponseExport,
        read: protocol.ReportProfile,
        answer,
    };

    fn inspectStep(inspect: *const protocol.InspectSession, starting: bool) InspectStep {
        if (starting and !@import("session_id.zig").valid(inspect.session.slice())) return .unknown;
        if (inspect.failed_response) |selection| return if (starting) .{ .read_failed = selection } else .{ .answer_failed = selection };
        return if (starting) .{ .read = inspect.profile } else .answer;
    }

    fn configure(client: *Client, replies: *Replies, original: *const wire_request.ConfigureCommand, result: store_module.ClientRequest.Result) !void {
        const request = &client.request;
        const alloc = request.arena();
        const session = original.session.slice();
        if (result == .start) {
            client.configuration = original;
            if (original.preset != null) {
                client.preset = try alloc.create(store_module.PresetDecision);
                client.configuration = try replies.resolvePreset(original, alloc, client.preset.?);
                if (client.preset.?.rejection != null) return client.saveConfigure(replies, null);
            }
        }
        const guidance = skill_owner.host orelse return client.saveConfigure(replies, null);
        switch (guidance.configureStep(original, &client.configuration.configuration, result)) {
            .read => |read| return request.submitRead(read),
            .unknown => return client.unknownSession(replies),
            .capture => |workspace| return client.saveConfigure(replies, try guidance.captureInitial(alloc, replies.allocator, replies.io, workspace, replies.bash_home)),
            .reload => {
                client.reload = try alloc.create(store_module.CapturedSkill);
                client.reload.?.* = try guidance.reloadCatalog(alloc, replies.allocator, replies.io, result.skills.workspace.slice(), replies.bash_home);
                if (client.reload.?.* == .reload) return request.submitRead(.{ .latest = session });
            },
            .latest => client.reload.?.reload.agents_md = try agents_md.changedSince(alloc, replies.allocator, replies.io, result.latest),
            .save => {},
        }
        return client.saveConfigure(replies, null);
    }

    fn unknownSession(client: *Client, replies: *Replies) !void {
        client.reload = try client.request.arena().create(store_module.CapturedSkill);
        client.reload.?.* = skill_owner.unknownSession();
        return client.saveConfigure(replies, null);
    }

    fn saveConfigure(client: *Client, replies: *Replies, initial: ?*const store_module.InitialSkills) !void {
        const command = client.configuration;
        const receipt = if (command.session.len == 0) try client.request.arena().create(@import("creation_receipt.zig").Configuration) else null;
        client.inheritance = try Install.configured(replies.environments, replies.allocator, command, client.request.arena());
        try client.request.write(.configure, command, .{ .committed = client.inheritance.creationCallback(), .initial = initial, .reload = client.reload, .preset = client.preset, .receipt = receipt }, replies.probes.storeFaults(.command));
    }

    fn saveMessage(client: *Client, replies: *Replies, command: *wire_request.MessageCommand, prepared: Prepared, input: skill_owner.PreparedMessage) !void {
        const alloc = client.request.arena();
        const receipt = if (command.configuration != null) try alloc.create(@import("creation_receipt.zig").Configuration) else null;
        const committed = try client.install.callback(replies.environments, replies.allocator, command, prepared.environment, &client.inheritance, alloc);
        const captured = if (input.captured) |value| captured: {
            const saved = try alloc.create(store_module.MessageCapture);
            saved.* = value;
            break :captured saved;
        } else null;
        try client.request.write(.message, command, .{ .initial = input.initial, .captured = captured, .committed = committed, .receipt = receipt, .parts = prepared.parts }, replies.probes.storeFaults(.command));
    }
};

pub const Replies = struct {
    mcp_management: ?*@import("mcp_management.zig").Manager = null,
    io: std.Io,
    allocator: std.mem.Allocator,
    lists: *ModelLists,
    usage: *ConnectionUsage,
    usage_asks: *UsageAsks,
    lease: *const platform.StoreLease,
    store: *store_module.Store,
    lifecycle: *Lifecycle,
    probes: *Probes,
    retention: *output_retention.Queue,
    execution: *execution_owner.Execution,
    scratch_used: *const std.atomic.Value(u64),
    instance: protocol.InstanceId,
    intake_capacity: usize,
    descriptor_soft_limit: ?usize,
    started_at: u64,
    settings_digest: ?@import("host_settings_handoff.zig").Digest,
    served: protocol.Served,
    presets: []const core_tools.Preset,
    environments: ?*SessionEnvironments,
    bash_home: ?[]const u8,
    open_lines: ?*const line_intake.OpenLines,

    live: bool = false,

    pub fn serveStore(self: *Replies) void {
        self.live = true;
    }

    fn fenceIfStoreFailed(self: *Replies, phase: []const u8, err: anyerror) void {
        if (self.store.isFenced()) self.lifecycle.fenceDispatch(phase, err);
    }

    pub fn init(shared: Shared, facts: Facts, execution_state: *execution_owner.Execution) Replies {
        return .{
            .io = shared.io,
            .allocator = shared.allocator,
            .lists = shared.model_lists,
            .usage = shared.usage,
            .usage_asks = shared.usage_asks,
            .lease = shared.lease,
            .store = shared.store,
            .lifecycle = shared.lifecycle,
            .probes = shared.probes,
            .retention = shared.retention,
            .execution = execution_state,
            .mcp_management = shared.mcp_management,
            .scratch_used = shared.scratch_used,
            .instance = facts.instance,
            .intake_capacity = facts.intake_capacity,
            .descriptor_soft_limit = facts.descriptor_soft_limit,
            .started_at = facts.started_at,
            .settings_digest = facts.settings_digest,
            .served = facts.served,
            .presets = facts.presets,
            .environments = shared.environments,
            .bash_home = facts.bash_home,
            .open_lines = shared.open_lines,
        };
    }

    fn denied(reply: *Reply, status: u16, kind: protocol.ErrorType, code: []const u8) bool {
        refuse(reply, status, kind, code);
        return false;
    }

    fn admit(self: *Replies, reply: *Reply, prepared: Prepared) !bool {
        const request = prepared.request;
        const admission: host_request.Request = .{
            .discovery = request.* == .host_info,
            .store = request.store(),
            .expected_store = self.lease.paths.store_identity.slice(),
            .asked = prepared.instance,
            .host = self.instance,
            .needs_instance = prepared.needs_instance,
        };
        admission.admit() catch |err| {
            const refusal: intake_transitions.Exchange.Refusal = .of(err, .other);
            return denied(reply, refusal.status, refusal.kind, refusal.code);
        };
        if (prepared.drop == .before_admission) return false;
        if (prepared.drop == .during_admission and socket_os.shutdown(prepared.socket, std.c.SHUT.RDWR) == .failed) {
            return error.InjectedDisconnectFailed;
        }
        if (self.live) switch (request.*) {
            .list_sessions, .observe_command, .session_search, .activity_page, .activity_search, .activity_content, .public_parts, .public_part_content => if (!self.store.crossHomeReady()) return denied(reply, 503, .host_unavailable, "multi_lane_dispatch_unavailable"),
            .inspect_session => |*inspect| {
                if (!self.store.acceptsClient("", inspect.session.slice())) return denied(reply, 503, .host_unavailable, "multi_lane_dispatch_unavailable");
            },
            inline .message, .configure, .session_stop, .session_archive, .model_interruption, .session_pin, .session_retry, .action_background, .action_stop, .permission_decision => |*command, tag| {
                var session = command.session.slice();
                if (session.len == 0) {
                    const config = switch (tag) {
                        .configure => &command.configuration,
                        .message => if (command.configuration) |*value| value else return error.InvalidMessage,
                        else => return error.InvalidSession,
                    };
                    if (config.parent.state == .value) {
                        if (!self.store.crossHomeReady()) return denied(reply, 503, .host_unavailable, "multi_lane_dispatch_unavailable");
                        session = config.parent.value.slice();
                    }
                }
                if (!self.store.acceptsClient(command.key.slice(), session)) return denied(reply, 503, .host_unavailable, "multi_lane_dispatch_unavailable");
            },
            else => {},
        };
        return true;
    }

    pub fn prepare(self: *Replies, reply: *Reply, prepared: Prepared) !void {
        if (!try self.admit(reply, prepared)) return;
        const request = prepared.request;
        const number = prepared.number;
        switch (request.*) {
            .host_info => try Replies.replyHostInfo(self, reply),
            .host_pause => |pause| try Replies.replyHostPause(self, reply, pause),
            .host_stop => |stop| try Replies.replyHostStop(self, reply, stop, prepared.drop),
            .configure, .message => unreachable,
            inline .session_stop, .session_archive, .session_pin, .session_retry, .model_interruption, .permission_decision, .action_background, .action_stop => |*command, tag| try Replies.replyControl(self, reply, prepared.drop, prepared.accepted_at_ns, comptime @field(command_spec.CommandKind, @tagName(tag)), command),
            .action_publish => |*command| try Replies.replyActionPublish(self, reply, command, null),
            .app_call_claim, .app_call_result => unreachable,
            .history_import_begin, .history_import_item, .history_import_seal => try self.replyHistoryImport(reply, prepared, null, null),
            .observe_command => |*command| try Replies.replyObserveCommand(self, reply, command),
            .read_result, .read_action_arguments, .read_action_call_id => unreachable,
            .read_action => |*command| try Replies.replyReadAction(self, reply, command),
            .inspect_session => |*request_value| try Replies.replyInspectSession(self, reply, request_value, number),
            .list_sessions => |*request_value| try Replies.replyListSessions(self, reply, request_value, number),
            .model_list, .diagnostics, .skill_suggestions => try self.replyService(reply, request, null),
            .session_search => |*command| try Replies.replySessionSearch(self, reply, command),
            .activity_page => |*command| try Replies.replyActivityPage(self, reply, command),
            .activity_search => |*command| try Replies.replyActivitySearch(self, reply, command),
            .public_parts => |*command| try Replies.replyPublicParts(self, reply, command, number),
            .public_part_content => |*command| try Replies.replyPublicPartContent(self, reply, command),
            .activity_content => |*command| try Replies.replyActivityContent(self, reply, command, number),
            .mcp_manage => |manage| try Replies.replyMcpManage(self, reply, manage.command),
            .tools_reload => |*reload| try Replies.replyToolsReload(self, reply, reload),
            .tools_status => try Replies.replyToolsStatus(self, reply),
        }
    }

    fn resolvePreset(self: *Replies, command: *const wire_request.ConfigureCommand, arena: std.mem.Allocator, decision: *store_module.PresetDecision) !*const wire_request.ConfigureCommand {
        const name = command.preset.?;
        decision.* = .{ .request_digest = command.presetRequestDigest() };
        if (command.session.len != 0) {
            decision.rejection = .preset_on_update;
            return command;
        }
        const preset = for (self.presets) |*entry| {
            if (std.mem.eql(u8, entry.name, name.slice())) break entry;
        } else {
            decision.rejection = .unknown_preset;
            return command;
        };
        const resolved = try arena.create(wire_request.ConfigureCommand);
        resolved.* = .{
            .store = command.store,
            .key = command.key,
            .session = command.session,
            .require_model = command.require_model,
            .reload_skills = command.reload_skills,
        };
        const checked = try core_tools.parseAgentSpec(arena, preset.spec, &resolved.configuration);
        std.debug.assert(checked == .accepted);
        overlayConfiguration(&resolved.configuration, &command.configuration);
        return resolved;
    }

    fn submitControl(self: *Replies, comptime kind: command_spec.CommandKind, command: *const @FieldType(wire_request.Request, @tagName(kind)), faults: store_module.Faults) host_reply.MutationResult(kind) {
        return switch (kind) {
            .session_stop => self.store.stopSession(command, faults),
            .session_archive => self.store.archiveSession(command, faults),
            .session_pin => self.store.pinSession(command, faults),
            .session_retry => self.store.retrySession(command, faults),
            .model_interruption => self.store.interruptModel(command, faults),
            .permission_decision => self.store.decidePermission(command, faults),
            .action_background => self.store.backgroundAction(.{ .command = command }, faults),
            .action_stop => self.store.requestActionStop(command, faults),
            .configure, .message => @compileError("control admission requires a control kind"),
        };
    }

    fn mutationAnswer(self: *Replies, allocator: std.mem.Allocator, drop: DropMode, comptime kind: command_spec.CommandKind, subject: host_reply.MutationSubject(kind), result: host_reply.MutationResult(kind)) !?Answer {
        if (result == .infrastructure_failure) {
            if (self.live and !self.store.isFenced()) return try Answer.json(allocator, 503, protocol.max_control_error_response_bytes, .reserved, host_reply.renderStatic, .{ protocol.ErrorType.host_unavailable, "multi_lane_dispatch_unavailable" });
            self.lifecycle.fenceDispatch(command_spec.spec(kind).fence_message, error.CanonicalStoreFailure);
        }
        if (drop == .after_commit and result != .infrastructure_failure and result != .session_damaged) return null;
        return try Answer.json(allocator, host_reply.httpStatus(result), @max(command_spec.spec(kind).Reply(protocol).max_bytes, protocol.max_control_error_response_bytes), .reserved, host_reply.renderMutationReply(kind), .{ subject, result });
    }

    fn answerMutation(self: *Replies, fd: *Reply, drop: DropMode, comptime kind: command_spec.CommandKind, subject: host_reply.MutationSubject(kind), result: host_reply.MutationResult(kind)) !bool {
        const answer = (try Replies.mutationAnswer(self, server_reply.allocatorOf(fd), drop, kind, subject, result)) orelse return false;
        _ = try fd.start(answer, .{});
        return true;
    }

    fn answerControl(self: *Replies, fd: *Reply, drop: DropMode, comptime kind: command_spec.CommandKind, subject: host_reply.MutationSubject(kind), result: host_reply.MutationResult(kind), timing: ControlTiming, key: []const u8) !void {
        comptime std.debug.assert(command_spec.spec(kind).is_control);
        if (result == .accepted) self.probes.traceSubject("control_accepted", "command_key", key);
        const answer = (try Replies.mutationAnswer(self, server_reply.allocatorOf(fd), drop, kind, subject, result)) orelse return;
        _ = try fd.start(answer, .{ .timing = timing });
    }

    noinline fn replyHostInfo(self: *Replies, fd: *Reply) !void {
        if (if (self.live) !self.lifecycle.acceptsPreparation() or self.store.isFenced() else !self.lifecycle.launchAllowed()) {
            const fence = @import("host_fence.zig");
            if (self.lifecycle.retainedCause()) |cause|
                return replyJson(fd, 503, fence.max_bytes, fence.render, .{ self.lease.paths.store_identity.slice(), self.instance, cause });
            return refuse(fd, 503, .host_unavailable, mutation_answer.fenced_code);
        }
        const entries = self.served.items();
        if (self.usage_asks.ask(@intCast(@max(std.Io.Clock.real.now(self.io).toSeconds(), 0)))) self.lifecycle.wakeDispatch();
        const allocator = server_reply.allocatorOf(fd);
        const facts = try allocator.alloc(protocol.UsageFact, entries.len);
        defer allocator.free(facts);
        factsOf(self.usage, entries, facts);
        try replyJson(fd, 200, protocol.max_host_info_response_bytes, host_reply.renderHostInfo, .{host_reply.HostInfo{
            .store = self.lease.paths.store_identity.slice(),
            .instance = self.instance,
            .active_capacity = self.execution.capacity(),
            .intake_capacity = self.intake_capacity,
            .descriptor_soft_limit = self.descriptor_soft_limit,
            .started_at = self.started_at,
            .custody_occupied = self.execution.facts().custody_occupied,
            .paused = self.lifecycle.turnsHeld(),
            .connections = entries,
            .facts = facts,
            .doublewrite = self.store.admissionDiagnostic().doublewrite,
            .settings_digest = self.settings_digest,
        }});
    }

    noinline fn replyHostPause(self: *Replies, fd: *Reply, pause: @FieldType(wire_request.Request, "host_pause")) !void {
        if (!self.lifecycle.launchAllowed()) return refuse(fd, 503, .host_unavailable, mutation_answer.fenced_code);
        self.lifecycle.setTurnsPaused(pause.paused);
        try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.host_pause_reply), host_reply.renderHostPause, .{self.lifecycle.turnsHeld()});
    }

    noinline fn replyHostStop(self: *Replies, fd: *Reply, stop: @FieldType(wire_request.Request, "host_stop"), drop: DropMode) !void {
        const bound = host_drain.Bound.seconds(stop.drain_seconds) catch unreachable;
        const answer = self.lifecycle.askStop(bound);
        if (answer == .stop_now) self.lifecycle.wakeListener();
        if (drop == .after_commit) return;
        switch (answer) {
            .stop_now, .already_stopping => try replyJson(fd, 200, protocol.host_stop_ack.len, protocol.JsonOut.append, .{protocol.host_stop_ack}),
            .drain => |drain| {
                const left_ms = (drain.until_ns -| nowNs(self.io)) / std.time.ns_per_ms;
                const until_unix_ms = (std.math.cast(u64, store_module.readUnixMilliseconds(self.io) catch 0) orelse 0) +| left_ms;
                try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.host_drain_reply), host_reply.renderHostDrain, .{until_unix_ms});
            },
        }
    }

    noinline fn replyControl(self: *Replies, fd: *Reply, drop: DropMode, accepted_at_ns: u64, comptime kind: command_spec.CommandKind, command: *const @FieldType(wire_request.Request, @tagName(kind))) !void {
        var timing = ControlTiming.init(self.probes, self.io, command.key, @tagName(kind), accepted_at_ns);
        const result = Replies.submitControl(self, kind, command, self.probes.storeFaults(.{ .control = timing.storeTrace() }));
        try Replies.answerControl(self, fd, drop, kind, controlSubject(kind, command), result, timing, command.key.slice());
    }

    noinline fn replyActionPublish(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "action_publish"), request: ?*store_module.ClientRequest) !void {
        if (command.text.length > protocol.max_action_value_bytes) return refuse(fd, 409, .invocation_error, "too_large");
        const alloc = if (request) |client| client.arena() else self.allocator;
        const bytes = try alloc.alloc(u8, @intCast(command.text.length));
        defer if (request == null) alloc.free(bytes);
        const count = try command.text.file.?.readPositionalAll(self.io, bytes, 0);
        if (count != bytes.len) return error.UnexpectedEndOfFile;
        if (request) |client| return client.submit(.{ .publish = .{ .handle = command.handle.slice(), .key = command.key.slice(), .bytes = bytes } });
        const result = self.store.publishActionValueFrom(null, command.handle.slice(), command.key.slice(), bytes, .{}) catch |err| return self.publicationFailed(fd, err);
        return answerPublication(fd, .from(result));
    }

    fn publicationFailed(self: *Replies, fd: *Reply, err: anyerror) !void {
        if (err == error.SessionDamaged) return self.refuseRead(fd, "action value publication", err);
        self.lifecycle.storeFailure(self.store, "action value publication", err);
        return answerPublication(fd, .fenced);
    }

    fn answerPublication(fd: *Reply, published: @import("action_publication.zig").Published) !void {
        switch (published) {
            .delivered, .held => |receipt| try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.action_publish_reply), renderActionValueReceipt, .{receipt}),
            .refused => |reason| return refuse(fd, 409, .invocation_error, @tagName(reason)),
            .fenced => return refuse(fd, 500, .invocation_error, "canonical_store_failure"),
        }
    }

    noinline fn replyAppCallClaim(self: *Replies, fd: *Reply, command: *const protocol.AppCallClaim, request: *store_module.ClientRequest, result: store_module.ClientRequest.Result) !void {
        const lines = self.open_lines orelse return refuse(fd, 409, .invocation_error, "line_closed");
        if (result == .app_cutoff) {
            if (result.app_cutoff) return request.submit(.{ .cut_off = lines.openLine() });
            self.lifecycle.wakeDispatch();
            return refuse(fd, 409, .invocation_error, "line_closed");
        }
        if (result == .start and (command.line > std.math.maxInt(u32) or !lines.contains(command.line))) return refuse(fd, 409, .invocation_error, "line_closed");
        const claimant = self.store.appClaimant(@intCast(command.line));
        const handle = claimant.handle(command.claim);
        if (result == .start) {
            const saved = try request.arena().create(@TypeOf(handle));
            saved.* = handle;
            return request.submit(.{ .claim = .{ .input = .{ .lane = command.lane.slice(), .served = command.served[0..command.served_len], .handle = saved, .clock = .{ .real = self.io }, .open = lines.openLine() }, .faults = self.probes.storeFaults(.command) } });
        }
        const call = switch (result.app_claim) {
            .mismatch => |name| return replyJson(fd, 200, comptime protocol.shapeBytes(protocol.app_call_mismatch_reply), renderAppCallMismatch, .{name.slice()}),
            .idle => return replyJson(fd, 200, comptime protocol.shapeBytes(protocol.app_call_claim_reply), renderAppCallClaim, .{@as(?protocol.ClaimedAppCall, null)}),
            .claimed => |held| held,
        };
        if (!lines.contains(command.line)) return request.submit(.{ .cut_off = lines.openLine() });
        var reply: protocol.ClaimedAppCall = .{ .handle = handle, .session = call.session.ref, .action_id = call.binding.action_id, .name = .{} };
        reply.name.set(call.name.slice()) catch unreachable;
        try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.app_call_claim_reply), renderAppCallClaim, .{@as(?protocol.ClaimedAppCall, reply)});
    }

    noinline fn replyAppCallResult(self: *Replies, fd: *Reply, command: *const @FieldType(wire_request.Request, "app_call_result"), request: *store_module.ClientRequest, result: store_module.ClientRequest.Result) !void {
        if (result == .app_settle) return self.answerAppResult(fd, result.app_settle);
        const handle = command.handle.slice()[0..store_module.app_call_handle_bytes];
        if (result == .start) return request.submit(.{ .held = handle });
        const call = result.held_call orelse return self.answerAppResult(fd, null);
        const bytes = try request.arena().alloc(u8, @intCast(command.text.length));
        const count = try command.text.file.?.readPositionalAll(self.io, bytes, 0);
        if (count != bytes.len) return error.UnexpectedEndOfFile;
        const code: store_module.ActionResolutionCode = switch (command.outcome) {
            .succeeded => .succeeded,
            .failed => .failed,
        };
        const item: store_module.Store.ActionSettleItem = .{ .binding = call.binding, .code = code, .result = .{
            .value = .{ .text = bytes },
            .claimant = handle,
            .evidence = .{ .primary = .{ .effect = .answered } },
        }, .faults = self.probes.storeFaults(.command) };
        return request.submit(.{ .settle = item });
    }

    fn answerAppResult(self: *Replies, fd: *Reply, settlement: ?store_module.ActionSettlement) !void {
        if (settlement != null) self.lifecycle.wakeDispatch();
        const settled = if (settlement) |answer| answer.kept else false;
        try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.app_call_result_reply), renderAppCallResult, .{settled});
    }

    fn importer(self: *Replies, retained: *?named_scratch.Owner, request_number: u64) server_import.Importer {
        return .{
            .io = self.io,
            .allocator = self.allocator,
            .store = self.store,
            .scratch_path = self.lease.paths.scratch.slice(),
            .budget = self.retention.sharedBudget(),
            .retained_scratch = retained,
            .served = &self.served,
            .request_number = request_number,
            .faults = self.probes.storeFaults(.command),
        };
    }

    noinline fn replyHistoryImport(self: *Replies, fd: *Reply, prepared: Prepared, request: ?*store_module.ClientRequest, pending: ?*?*server_import.ItemFlow) !void {
        self.advanceImport(fd, prepared, request, pending) catch |err| {
            if (request != null and (err == error.MultiLaneDispatchUnavailable or err == error.StoreFenced)) return err;
            if (prepared.request.* == .history_import_item) {
                if (err == error.InvalidHostToolSet) return refuse(fd, 409, .invocation_error, @tagName(server_import.Refusal.invalid_tool_name));
                if (err == error.StaleAttemptBinding) return refuse(fd, 409, .invocation_error, @tagName(server_import.Refusal.settlement_stale));
                switch (InputCapture.fault(err)) {
                    .caller => |refused| return refused,
                    .host => {},
                }
            }
            return self.refuseRead(fd, @tagName(prepared.request.*), err);
        };
    }

    fn advanceImport(self: *Replies, fd: *Reply, prepared: Prepared, request: ?*store_module.ClientRequest, pending: ?*?*server_import.ItemFlow) !void {
        var doors = self.importer(prepared.retained_scratch, prepared.number);
        var offline: ?*server_import.ItemFlow = null;
        const result = if (request) |r| try r.collect() else store_module.ClientRequest.Result.start;
        if (result == .redirected) return;
        switch (prepared.request.*) {
            .history_import_begin => |*command| switch (try doors.begin(command, request, result) orelse return) {
                .refused => |code| return refuse(fd, 409, .invocation_error, code),
                .answered => |begun| try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.history_import_begin_reply), renderHistoryImportBegun, .{begun}),
            },
            .history_import_item => |*command| switch (try doors.landItem(command, request, pending orelse &offline, result) orelse return) {
                .refused => |code| return refuse(fd, 409, .invocation_error, code),
                .answered => |landed| {
                    self.lifecycle.wakeDispatch();
                    try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.history_import_item_reply), renderHistoryImportLanded, .{landed});
                },
            },
            .history_import_seal => |*command| switch (try doors.seal(command, request, result) orelse return) {
                .refused => |code| return refuse(fd, 409, .invocation_error, code),
                .answered => |sealed| {
                    if (sealed.sealed) self.lifecycle.wakeDispatch();
                    try replyJson(fd, 200, comptime protocol.shapeBytes(protocol.history_import_seal_reply), renderHistoryImportSealed, .{sealed});
                },
            },
            else => unreachable,
        }
    }

    noinline fn replyObserveCommand(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "observe_command")) !void {
        var observation: store_module.Observed = undefined;
        self.store.observeCommand(command.key.slice(), command.since, &observation) catch |err| return Replies.refuseRead(self, fd, "command observation", err);
        switch (observation) {
            .full => self.probes.traceCommandObservation(command.key.slice(), "request_observation_full"),
            .not_modified => |token| if (command.since) |since| {
                self.probes.traceCommandObservation(command.key.slice(), if (token.generation > since.generation)
                    "request_observation_tier2"
                else
                    "request_observation_tier1");
            },
        }
        try replyJson(fd, 200, host_reply.commandObservationBytes(&observation), host_reply.renderCommandObservation, .{ command.key.slice(), &observation });
    }

    noinline fn replyReadAction(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "read_action")) !void {
        const value = try createUnfilled(self.allocator, @import("action_read.zig").Read);
        defer self.allocator.destroy(value);
        self.store.readAction(command, value) catch |err| return self.actionError(fd, err);
        try replyJson(fd, 200, protocol.action_read_reply.max_bytes, host_reply.renderActionRead, .{value});
    }

    noinline fn replyInspectSession(self: *Replies, fd: *Reply, request_value: *@FieldType(wire_request.Request, "inspect_session"), request_number: u64) !void {
        if (request_value.failed_response) |selection| {
            const binding = self.store.failedResponseBinding(request_value.session.slice(), selection.operation, selection.attempt) catch |err| return self.failedResponseRefused(fd, err);
            return self.replyFailedResponse(fd, binding, selection.part, request_number);
        }
        const state = createUnfilled(self.allocator, SessionReportState) catch |err| return self.reportFailure(fd, err);
        defer self.allocator.destroy(state);
        state.begin(self, request_number) catch |err| return self.reportFailure(fd, err);
        defer state.capture.deinit();
        self.store.readSessionReport(request_value.session.slice(), request_value.profile, &state.reply) catch |err| return self.reportFailure(fd, err);
        return self.sendInspection(fd, request_value, state);
    }

    fn reportFailure(self: *Replies, fd: *Reply, err: anyerror) void {
        if (err == error.ReportScratchCleanupFailed) return ReportScratch.cleanupFailed(self, fd, "session report scratch cleanup", err);
        return self.refuseRead(fd, "session inspection", err);
    }

    fn sendInspection(self: *Replies, fd: *Reply, request_value: *const protocol.InspectSession, state: *SessionReportState) !void {
        const report = state.capture.seal() catch |err| return self.reportFailure(fd, err);
        const gated = try fd.start(.{ .report = .{ .status = 200, .content_type = "application/json", .value = report } }, .{ .hold = self.probes.hooks.inspection_reply });
        self.probes.traceSubject("inspection_captured", "session", request_value.session.slice());
        if (gated) self.probes.traceSubject("test_gate_waiting", "path", self.probes.hooks.inspection_reply.gate_path.?);
    }

    noinline fn replyFailedResponse(self: *Replies, fd: *Reply, binding: store_module.AttemptBinding, part: protocol.FailedResponsePart, request_number: u64) !void {
        var storage: store_module.SessionReportCapture = undefined;
        const capture = (ReportScratch{ .replies = self }).capture(&storage, request_number, FailedResponseExport{
            .replies = self,
            .binding = binding,
            .part = part,
        }) catch |err| {
            if (err == error.ReportScratchCleanupFailed) return ReportScratch.cleanupFailed(self, fd, "failed response export scratch cleanup", err);
            return Replies.failedResponseRefused(self, fd, err);
        };
        _ = try fd.start(.{ .report = .{ .status = 200, .content_type = "application/octet-stream", .value = capture } }, .{});
    }

    fn failedResponseRefused(self: *Replies, fd: *Reply, err: anyerror) void {
        if (!self.store.isFenced()) switch (err) {
            error.ContentNotFound, error.FailedResponseNotFound, error.FailedResponseBodyOmitted, error.InvalidFailedResponseRecord, error.AmbiguousFailedResponse, error.ShortResponseCaptureRead => return refuse(fd, 409, .failed_response_unavailable, @errorName(err)),
            error.FailedResponseAccessDenied => return refuse(fd, 409, .failed_response_unavailable, "AccessDenied"),
            error.FailedResponseSymlink => return refuse(fd, 409, .failed_response_unavailable, "SymLinkLoop"),
            else => {},
        };
        return Replies.refuseRead(self, fd, "failed response identity", err);
    }

    noinline fn replyListSessions(self: *Replies, fd: *Reply, request_value: *@FieldType(wire_request.Request, "list_sessions"), request_number: u64) !void {
        if (request_value.since) |since| {
            if (request_value.changed == null and self.store.notModified(since)) {
                return replyJson(fd, 200, protocol.max_response_bytes, host_reply.renderSessionsNotModified, .{since});
            }
        }
        request_value.validate() catch |err| return Replies.refuseRead(self, fd, "Session list", err);
        var storage: store_module.SessionReportCapture = undefined;
        const page = (ReportScratch{ .replies = self }).capture(&storage, request_number, SessionListExport{ .replies = self, .request = request_value }) catch |err| {
            if (err == error.ReportScratchCleanupFailed) return ReportScratch.cleanupFailed(self, fd, "Session list scratch cleanup", err);
            return Replies.refuseRead(self, fd, "Session list", err);
        };
        _ = try fd.start(.{ .report = .{ .status = 200, .content_type = "application/json", .value = page } }, .{});
    }

    fn replyService(self: *Replies, reply: *Reply, request: *wire_request.Request, live: ?ServiceRead) !void {
        switch (request.*) {
            .model_list => |*command| {
                if (live) |read| {
                    const result = read.request.collect() catch |err| return self.refuseCatalog(reply, err);
                    if (result == .catalog) return self.sendModelList(reply, command, read.models.generation, read.models.snapshot, result.catalog);
                }
                return self.replyModelList(reply, command, live);
            },
            .skill_suggestions => |*command| {
                if (live) |read| if (command.session) |*session| {
                    const result = read.request.collect() catch |err| return self.refuseSuggestions(reply, self.skillReadError(err));
                    if (result == .start) return read.request.submitRead(.{ .skills = session.slice() });
                    return self.replySkillSuggestions(reply, command, result.skills);
                };
                return self.replySkillSuggestions(reply, command, null);
            },
            .diagnostics => |*command| {
                const read = live orelse return self.replyDiagnostics(reply, command);
                const result = read.request.collect() catch |err| return self.refuseDiagnostics(reply, err);
                if (result == .start) {
                    if (!@import("session_id.zig").valid(command.request.session.slice())) return self.refuseDiagnostics(reply, error.SessionNotFound);
                    return read.request.submitRead(.{ .diagnostics = &command.request });
                }
                return sendDiagnostics(reply, command.store.slice(), result.diagnostics);
            },
            else => unreachable,
        }
    }

    noinline fn replyDiagnostics(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "diagnostics")) !void {
        var page: @import("diagnostic_read.zig").Page = .{};
        self.store.readDiagnostics(&command.request, &page) catch |err| return self.refuseDiagnostics(fd, err);
        try sendDiagnostics(fd, command.store.slice(), &page);
    }

    fn refuseDiagnostics(self: *Replies, fd: *Reply, err: anyerror) void {
        switch (err) {
            error.SessionNotFound, error.InvalidCursor => refuse(fd, 409, .activity_unavailable, "DiagnosticsUnavailable"),
            else => self.refuseRead(fd, "diagnostics", err),
        }
    }

    fn sendDiagnostics(fd: *Reply, store: []const u8, page: *const @import("diagnostic_read.zig").Page) !void {
        const wire = @import("diagnostic_wire.zig");
        try replyJsonGrowing(fd, 200, wire.max_bytes, wire.render, .{ store, page });
    }

    noinline fn replySessionSearch(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "session_search")) !void {
        const search = @import("session_search.zig");
        const wire = @import("session_search_reply.zig");
        const page = try createUnfilled(self.allocator, search.Page);
        defer self.allocator.destroy(page);
        self.store.searchSessions(&command.request, page) catch |err| switch (err) {
            error.InvalidQuery, error.InvalidCursor => return refuse(fd, 409, .activity_unavailable, @errorName(err)),
            else => return Replies.refuseRead(self, fd, "session search", err),
        };
        try replyJsonGrowing(fd, 200, wire.max_bytes, wire.render, .{page});
    }

    noinline fn replyActivityPage(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "activity_page")) !void {
        const page = try createUnfilled(self.allocator, protocol.ActivityFacts);
        defer self.allocator.destroy(page);
        self.store.activityPage(command, page) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidCursor => return refuse(fd, 409, .activity_unavailable, @errorName(err)),
            else => return Replies.refuseRead(self, fd, "activity page", err),
        };
        try replyJson(fd, 200, host_reply.activityPageBytes(page), host_reply.renderActivityPage, .{page});
    }

    noinline fn replyActivitySearch(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "activity_search")) !void {
        const page = try createUnfilled(self.allocator, protocol.ActivitySearchFacts);
        defer self.allocator.destroy(page);
        self.store.searchActivity(command, page) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidCursor => return refuse(fd, 409, .activity_unavailable, @errorName(err)),
            else => return Replies.refuseRead(self, fd, "activity search", err),
        };
        try replyJson(fd, 200, activity_reply.max_search_bytes, host_reply.renderActivitySearch, .{page});
    }

    noinline fn replyPublicParts(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "public_parts"), request_number: u64) !void {
        var storage: store_module.SessionReportCapture = undefined;
        const report = (ReportScratch{ .replies = self }).capture(&storage, request_number, PublicPartsExport{ .replies = self, .command = command }) catch |err| switch (err) {
            error.ContentNotFound, error.ContentIsText => return refuse(fd, 409, .parts_unavailable, @errorName(err)),
            error.ReportScratchCleanupFailed => return ReportScratch.cleanupFailed(self, fd, "public parts scratch cleanup", err),
            else => return Replies.refuseRead(self, fd, "public parts", err),
        };
        _ = try fd.start(.{ .report = .{ .status = 200, .content_type = "application/json", .value = report } }, .{});
    }

    noinline fn replyPublicPartContent(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "public_part_content")) !void {
        const location = self.store.openPublicPart(command.session.slice(), command.owner, command.part, command.start) catch |err| switch (err) {
            error.ContentNotFound, error.ContentIsText, error.RangeOutOfBounds => return refuse(fd, 409, .parts_unavailable, @errorName(err)),
            else => return Replies.refuseRead(self, fd, "public part content", err),
        };
        self.deliverContent(fd, .{ .location = location, .start = command.start, .stream = command.stream });
    }

    noinline fn replyActivityContent(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "activity_content"), request_number: u64) !void {
        const body = self.store.openActivityBody(command) catch |err| switch (err) {
            error.ContentNotFound, error.ContentIsParts => return refuse(fd, 409, .activity_unavailable, @errorName(err)),
            else => return Replies.refuseRead(self, fd, "activity content", err),
        };
        const tools = switch (body) {
            .content => |stored| return self.deliverContent(fd, .{ .location = self.store.contentAt(self.store.bindToRef(command.session.slice()), stored), .start = 0, .stream = true }),
            .tool_set => |tools| tools,
        };
        var storage: store_module.SessionReportCapture = undefined;
        const report = (ReportScratch{ .replies = self }).capture(&storage, request_number, ToolSetExport{ .replies = self, .digest = tools.digest }) catch |err| switch (err) {
            error.ContentNotFound => return refuse(fd, 409, .activity_unavailable, @errorName(err)),
            error.ReportScratchCleanupFailed => return ReportScratch.cleanupFailed(self, fd, "tool set scratch cleanup", err),
            else => return Replies.refuseRead(self, fd, "tool set", err),
        };
        _ = try fd.start(.{ .report = .{ .status = 200, .content_type = "application/octet-stream", .value = report } }, .{});
    }

    noinline fn replySkillSuggestions(self: *Replies, fd: *Reply, command: *@FieldType(wire_request.Request, "skill_suggestions"), saved: ?*const store_module.Store.SkillsState) !void {
        const scope: @import("skill_suggestions.zig").Scope = if (command.session) |*session| .{ .session = session.slice() } else .{ .workspace = command.workspace.?.slice() };
        const prefix = command.prefix.slice();
        var page = if (saved) |state| try skill_owner.selectSuggestions(self.allocator, state.catalog, prefix) else self.readSkillSuggestions(self.allocator, scope, prefix) catch |err| return self.refuseSuggestions(fd, err);
        defer page.deinit(self.allocator);
        try replyJsonGrowing(fd, 200, protocol.skill_suggestions_reply.max_bytes, host_reply.renderSkillSuggestions, .{&page});
    }

    fn skillReadError(self: *Replies, err: anyerror) anyerror {
        if (!self.store.isFenced()) return err;
        self.lifecycle.fenceDispatch("skill suggestions", err);
        return error.CanonicalStoreFailure;
    }

    fn refuseSuggestions(self: *Replies, fd: *Reply, err: anyerror) !void {
        if (err == error.CanonicalStoreFailure) return refuse(fd, 500, .invocation_error, "canonical_store_failure");
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.SessionDamaged) return self.refuseRead(fd, "skill suggestions", err);
        return refuse(fd, 409, .activity_unavailable, if (err == error.SessionNotFound) "SessionNotFound" else "skills_unavailable");
    }

    noinline fn replyModelList(self: *Replies, fd: *Reply, request: *const @FieldType(wire_request.Request, "model_list"), client: ?ServiceRead) !void {
        if (request.mode == .list and self.lists.request(.list).wake) self.lifecycle.wakeDispatch();
        var generation: u64 = request.generation orelse 0;
        if (request.mode == .refresh) {
            if (!self.lifecycle.launchAllowed()) return refuse(fd, 503, .host_unavailable, mutation_answer.fenced_code);
            const receipt = self.lists.request(.{ .manual = request.connection.? });
            generation = receipt.generation orelse return refuse(fd, 400, .invocation_error, "unknown_connection");
            if (receipt.wake) self.lifecycle.wakeDispatch();
        }
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = if (client) |c| c.request.arena() else arena.allocator();
        const snapshot: ModelLists.Snapshot = switch (request.mode) {
            .list, .snapshot => try self.lists.capture(a, .{ .providers = null }),
            .resolve => try self.lists.capture(a, .{ .resolve = .{ .name = request.connection.?, .id = request.model.?.slice() } }),
            .observe => if (std.mem.eql(u8, &request.instance.?, &self.instance))
                try self.lists.capture(a, .{ .providers = .{ .name = request.connection.?, .generation = generation } })
            else
                try self.lists.capture(a, .status),
            .refresh => .{ .catalog_status = .pending },
        };
        const need = try snapshot.selection(a);
        if (need.providers.len == 0 and need.keys.len == 0) return self.sendModelList(fd, request, generation, snapshot, &.{});
        if (client) |c| {
            c.models.* = .{ .snapshot = snapshot, .generation = generation };
            return c.request.submitRead(.{ .catalog = need });
        }
        const facts = self.store.readModelCatalog(a, need) catch |err| return self.refuseCatalog(fd, err);
        return self.sendModelList(fd, request, generation, snapshot, facts);
    }

    fn refuseCatalog(self: *Replies, fd: *Reply, err: anyerror) !void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        self.lifecycle.fenceDispatch("model catalog", err);
        return refuse(fd, 500, .invocation_error, "canonical_store_failure");
    }

    fn sendModelList(self: *Replies, fd: *Reply, request: *const @FieldType(wire_request.Request, "model_list"), generation: u64, snapshot: ModelLists.Snapshot, facts: []const @import("model_catalog.zig").Entry) !void {
        if (request.mode == .list or request.mode == .snapshot or request.mode == .resolve) return replyJsonGrowing(fd, 200, protocol.model_list_reply.maxBytes(facts) + snapshot.manualBytes(), renderModelList, .{ snapshot, self.usage, facts });
        return replyJsonGrowing(fd, 200, protocol.model_refresh_reply.maxBytes(facts) + snapshot.manualBytes(), renderModelRefresh, .{ snapshot, self.usage, self.instance, request, generation, facts });
    }

    pub fn readSkillSuggestions(self: *Replies, allocator: std.mem.Allocator, scope: @import("skill_suggestions.zig").Scope, prefix: []const u8) !@import("skill_suggestions.zig").Page {
        return @import("session_skills.zig").suggestions(allocator, self.allocator, self.io, self.store, scope, prefix, self.bash_home) catch |err| {
            return if (scope == .session) self.skillReadError(err) else err;
        };
    }

    noinline fn replyMcpManage(self: *Replies, fd: *Reply, command: []const u8) !void {
        if (!self.lifecycle.launchAllowed()) return refuse(fd, 503, .host_unavailable, mutation_answer.fenced_code);
        const manager = self.mcp_management orelse return refuse(fd, 503, .host_unavailable, "mcp_unavailable");
        const bytes = try manager.execute(server_reply.allocatorOf(fd), command);
        _ = try fd.start(.{ .rendered = .{ .status = 200, .bytes = bytes } }, .{});
    }

    noinline fn replyToolsReload(self: *Replies, fd: *Reply, request: *const @FieldType(wire_request.Request, "tools_reload")) !void {
        if (!self.lifecycle.launchAllowed()) return refuse(fd, 503, .host_unavailable, mutation_answer.fenced_code);
        const allocator = server_reply.allocatorOf(fd);
        const asked = try self.execution.askMcpLists(allocator, if (request.server) |name| name.slice() else null);
        defer allocator.free(asked);
        if (request.server != null and asked.len == 0) return refuse(fd, 400, .invocation_error, "unknown_mcp_server");
        try replyJsonGrowing(fd, 200, protocol.tools_reload_reply.maxBytes(asked.len), host_reply.renderToolsReload, .{ self.instance, asked });
    }

    noinline fn replyToolsStatus(self: *Replies, fd: *Reply) !void {
        const allocator = server_reply.allocatorOf(fd);
        const rows = try self.execution.mcpStatuses(allocator);
        defer allocator.free(rows);
        try replyJsonGrowing(fd, 200, protocol.tools_status_reply.maxBytes(rows.len), host_reply.renderToolsStatus, .{ self.instance, rows });
    }

    fn deliverContent(self: *Replies, fd: *Reply, content: @FieldType(Answer, "content")) void {
        _ = fd.start(.{ .content = content }, .{}) catch |err| {
            fd.deinit();
            return self.refuseRead(fd, "reply content", err);
        };
    }

    fn requestFailed(self: *Replies, reply: *Reply, request: *const wire_request.Request, err: anyerror) !void {
        if (err == error.MultiLaneDispatchUnavailable) return err;
        switch (request.*) {
            .read_result => self.resultError(reply, err),
            .read_action => self.actionError(reply, err),
            .read_action_arguments => self.actionContentError(reply, false, err),
            .read_action_call_id => self.actionContentError(reply, true, err),
            .action_publish => return self.publicationFailed(reply, err),
            .app_call_result => if (err == error.StaleActionAttemptBinding) return self.answerAppResult(reply, null) else self.refuseRead(reply, "app call result", err),
            .app_call_claim => self.refuseRead(reply, "app call claim", err),
            .inspect_session => |*inspect| if (inspect.failed_response != null) self.failedResponseRefused(reply, err) else self.reportFailure(reply, err),
            else => return err,
        }
    }

    fn resultError(self: *Replies, fd: *Reply, err: anyerror) void {
        switch (err) {
            error.ResultNotFound => return refuse(fd, 409, .result_unavailable, "result_not_found"),
            error.ResultNotReady => return refuse(fd, 409, .result_unavailable, "result_not_ready"),
            error.ResultFailed => return refuse(fd, 409, .result_unavailable, "result_failed"),
            error.ResultDeleted => return refuse(fd, 409, .result_unavailable, "result_deleted"),
            else => return Replies.refuseRead(self, fd, "result observation", err),
        }
    }

    fn actionError(self: *Replies, fd: *Reply, err: anyerror) void {
        switch (err) {
            error.ActionNotFound => return refuse(fd, 404, .action_unavailable, "action_not_found"),
            error.InvalidCursor => return refuse(fd, 400, .action_unavailable, "invalid_cursor"),
            else => return Replies.refuseRead(self, fd, "Action status observation", err),
        }
    }

    fn actionContentError(self: *Replies, fd: *Reply, call_id: bool, err: anyerror) void {
        switch (err) {
            error.ActionNotFound => return refuse(fd, 404, .action_unavailable, "action_not_found"),
            error.ContentNotFound => return refuse(fd, 409, .action_unavailable, @errorName(err)),
            else => return Replies.refuseRead(self, fd, if (call_id) "Action call identity observation" else "Action argument observation", err),
        }
    }

    fn refuseRead(self: *Replies, reply: *Reply, phase: []const u8, err: anyerror) void {
        if (self.store.isFenced()) {
            self.lifecycle.fenceDispatch(phase, err);
            return refuse(reply, 500, .invocation_error, "canonical_store_failure");
        }
        refuse(reply, if (err == error.ReportScratchExhausted) 507 else 500, .observation_error, @errorName(err));
    }
};

const ReportScratch = struct {
    replies: *Replies,

    fn begin(self: ReportScratch, storage: *store_module.SessionReportCapture, request_number: u64) !void {
        storage.* = .{ .io = self.replies.io, .writer = null, .budget = self.replies.retention.sharedBudget() };
        try storage.create(self.replies.lease.paths.scratch.slice(), request_number, self.replies.probes.fails(.report_unlink));
    }

    fn capture(self: ReportScratch, storage: *store_module.SessionReportCapture, request_number: u64, producer: anytype) !store_module.SessionReport {
        try self.begin(storage, request_number);
        errdefer storage.deinit();
        try producer.produce(storage);
        return storage.seal();
    }

    fn cleanupFailed(replies: *Replies, reply: *Reply, phase: []const u8, err: anyerror) void {
        replies.lifecycle.fenceDispatch(phase, err);
        refuse(reply, 500, .observation_error, "report_scratch_cleanup_failed");
    }
};

const FailedResponseExport = struct {
    replies: *Replies,
    binding: store_module.AttemptBinding,
    part: protocol.FailedResponsePart,

    fn produce(self: FailedResponseExport, storage: *store_module.SessionReportCapture) !void {
        try failed_responses.exportRecord(self.replies.io, self.replies.lease.store_dir, self.binding, self.part, storage);
    }
};

const SessionReportState = struct {
    capture: store_module.SessionReportCapture,
    reply: session_report_reply.Reply(store_module.SessionReportCapture),

    fn begin(state: *SessionReportState, replies: *Replies, number: u64) !void {
        try (ReportScratch{ .replies = replies }).begin(&state.capture, number);
        state.reply.init(&state.capture, replies.execution.facts());
    }
};

const SessionListExport = struct {
    replies: *Replies,
    request: *const protocol.ListSessions,

    fn produce(self: SessionListExport, storage: *store_module.SessionReportCapture) !void {
        const reply = try createUnfilled(self.replies.allocator, session_list_reply.Reply(store_module.SessionReportCapture));
        defer self.replies.allocator.destroy(reply);
        reply.capture = storage;
        reply.rows = 0;
        const list_pages = try createUnfilled(self.replies.allocator, store_module.SessionListPages);
        defer self.replies.allocator.destroy(list_pages);
        try self.replies.store.readSessionList(self.request, reply, list_pages);
    }
};

const ToolSetExport = struct {
    replies: *Replies,
    digest: [32]u8,

    fn produce(self: ToolSetExport, storage: *store_module.SessionReportCapture) !void {
        var saved = try self.replies.store.readToolSet(self.replies.allocator, self.digest);
        defer saved.deinit(self.replies.allocator);
        var line: std.Io.Writer.Allocating = .init(self.replies.allocator);
        defer line.deinit();
        try storage.append("[");
        for (saved.records, saved.unavailable, 0..) |*record, unavailable, index| {
            line.clearRetainingCapacity();
            if (index != 0) try line.writer.writeByte(',');
            try writeToolDefinition(&line.writer, record, unavailable);
            try storage.append(line.written());
        }
        try storage.append("]");
    }
};

fn writeToolDefinition(out: *std.Io.Writer, record: *const @import("tool_record.zig").Record, unavailable: store_module.SavedHostToolSet.Unavailable) !void {
    const unavailable_json = protocol.AvailableContentJson.unavailable_shape[0];
    try out.writeAll("{\"name\":");
    try std.json.Stringify.value(record.name, .{}, out);
    try out.writeAll(",\"server\":");
    try std.json.Stringify.value(if (record.server.len == 0) null else record.server, .{}, out);
    try out.writeAll(",\"description\":");
    if (unavailable.description) try out.writeAll(unavailable_json) else try std.json.Stringify.value(record.description, .{}, out);
    try out.writeAll(",\"input_schema\":");
    try out.writeAll(if (unavailable.input_schema) unavailable_json else if (record.input_schema.len == 0) "null" else record.input_schema);
    try out.writeByte('}');
}

test "a tool definition is JSON for a built-in, an MCP tool and a provider tool without a schema" {
    const tool_record = @import("tool_record.zig");
    const records = [_]tool_record.Record{
        tool_record.web_search_record,
        .{ .name = "docs_search", .description = "Search \"docs\"", .input_schema = "{\"type\":\"object\"}", .owner = .mcp, .server = "docs" },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for (&records) |*record| {
        out.clearRetainingCapacity();
        try writeToolDefinition(&out.writer, record, .{});
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(record.name, parsed.value.object.get("name").?.string);
    }
    try std.testing.expectEqualStrings("{\"name\":\"docs_search\",\"server\":\"docs\",\"description\":\"Search \\\"docs\\\"\",\"input_schema\":{\"type\":\"object\"}}", out.written());
    out.clearRetainingCapacity();
    try writeToolDefinition(&out.writer, &records[1], .{ .description = true, .input_schema = true });
    try std.testing.expectEqualStrings("{\"name\":\"docs_search\",\"server\":\"docs\",\"description\":{\"type\":\"unavailable\"},\"input_schema\":{\"type\":\"unavailable\"}}", out.written());
}

const PublicPartsExport = struct {
    replies: *Replies,
    command: *const protocol.PublicParts,

    fn produce(self: PublicPartsExport, storage: *store_module.SessionReportCapture) !void {
        var reader = try store_module.PublicParts.Reader.init(self.command.session, self.command.owner);
        defer reader.deinit();
        var writer: protocol.public_parts_reply.Writer(store_module.SessionReportCapture) = .{ .capture = storage, .session = self.command.session.slice() };
        while (true) switch (try self.replies.store.readPublicParts(&reader)) {
            .pending => {},
            .certified => |value| try writer.head(value),
            .part => |part| try writer.part(part),
            .done => break,
        };
        try writer.finish();
    }
};

fn overlayConfiguration(base: *wire_request.Configuration, override: *const wire_request.Configuration) void {
    inline for (@import("session_settings.zig").spec_entries) |entry| {
        const field = &@field(override, entry.field);
        if (field.state != .omitted) @field(base, entry.field) = field.*;
    }
    if (override.preferences) |preferences| base.preferences = preferences;
}

test "CM-67 host info reads each served connection's usage and account by its name, in served order" {
    var usage: ConnectionUsage = .init(std.testing.io);
    const week: @import("provider.zig").AllowanceWindow = .{ .used = .{ .value = 7 }, .minutes = .{ .value = 10080 } };
    const work = connection.Name.parse("work").?;
    usage.nameAccount(work, 0, "ada@example.com");
    usage.record(.{ .headers = .{ .binding = std.mem.zeroes(@FieldType(@import("provider.zig").AllowanceObservation, "binding")), .provider = work, .status = 200, .observed_at = 9, .primary = week, .secondary = .{} } });
    var served: provider_route.Served = .{};
    try served.put(.{ .name = connection.Name.parse("codex").?, .label = provider_route.Label.parse("ChatGPT").?, .route = .chatgpt_plan, .formats = .{ .fixed = .{ .codec = .@"openai-responses/3", .web_search = true } } });
    try served.put(.{ .name = work, .label = provider_route.Label.parse("ChatGPT").?, .route = .chatgpt_device, .formats = .{ .fixed = .{ .codec = .@"openai-responses/2", .web_search = true } } });
    var facts: [2]protocol.UsageFact = undefined;
    factsOf(&usage, served.items(), &facts);
    try std.testing.expectEqualDeep(protocol.UsageFact{}, facts[0]);
    try std.testing.expectEqual(@as(u64, 9), facts[1].reading.?.observed_at);
    try std.testing.expectEqualStrings("ada@example.com", facts[1].account.slice());
}

fn modelListPolicy(name: connection.Name) connection.Connection {
    return .{
        .name = name,
        .label = "Work",
        .base_url = "https://work.example/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"openai-responses/2", .web_search = false }},
        .assign = &.{},
        .models = .{ .catalog_provider = "openai", .list = .catalog, .allow = null },
    };
}

test "MRF-10 the model-list reply marks a model under the connection that refused it, a success clears the mark, and a newer epoch ends it" {
    const io = std.testing.io;
    const providers_module = @import("providers.zig");
    const catalog = @import("model_catalog.zig");
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    const policy = modelListPolicy(work);
    var served: providers_module.Providers = .{};
    try served.table.set(work, .{ .policy = &policy, .formats = .testingResponses("https://work.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-work" } } });
    try served.table.set(home, .{ .policy = &policy, .formats = .testingResponses("https://home.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-home" } } });
    var lists: ModelLists = .init(io, std.testing.allocator, &served);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const snapshot = try lists.capture(arena.allocator(), .{ .providers = null });
    var usage: ConnectionUsage = .init(io);
    const facts: []const catalog.Entry = &.{.{ .id = "gpt-6-sol", .context_window = null, .efforts = .{}, .provider = "openai" }};
    const sol = "{\"id\":\"gpt-6-sol\",\"known\":true,\"refused\":";
    var bytes: [8192]u8 = undefined;

    usage.begin(work, 1);
    usage.begin(home, 1);
    usage.noteModelOutcome(work, "gpt-6-sol", 1, .refused);
    {
        var out = std.Io.Writer.fixed(&bytes);
        try renderModelList(.{ .writer = &out }, snapshot, &usage, facts);
        try std.testing.expectEqualStrings(
            protocol.model_list_reply.head ++
                "[{\"connection\":\"work\",\"source\":\"catalog\",\"catalog_provider\":\"openai\",\"models\":[" ++ sol ++ "[\"work\"],\"context_window\":null,\"efforts\":[]}]}," ++
                "{\"connection\":\"home\",\"source\":\"catalog\",\"catalog_provider\":\"openai\",\"models\":[" ++ sol ++ "[],\"context_window\":null,\"efforts\":[]}]}]" ++
                comptime protocol.model_list_reply.suffix(.idle),
            out.buffered(),
        );
    }

    usage.noteModelOutcome(work, "gpt-6-sol", 1, .served);
    {
        var out = std.Io.Writer.fixed(&bytes);
        try renderModelList(.{ .writer = &out }, snapshot, &usage, facts);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"refused\":[\"work\"]") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), sol ++ "[]") != null);
    }

    usage.noteModelOutcome(work, "gpt-6-sol", 1, .refused);
    usage.begin(work, 2);
    {
        var out = std.Io.Writer.fixed(&bytes);
        try renderModelList(.{ .writer = &out }, snapshot, &usage, facts);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"refused\":[\"work\"]") == null);
    }
}

test "a model-list render neither records nor clears a refusal, however often it is read" {
    const io = std.testing.io;
    const providers_module = @import("providers.zig");
    const catalog = @import("model_catalog.zig");
    const work = connection.Name.parse("work").?;
    const policy = modelListPolicy(work);
    var served: providers_module.Providers = .{};
    try served.table.set(work, .{ .policy = &policy, .formats = .testingResponses("https://work.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-work" } } });
    var lists: ModelLists = .init(io, std.testing.allocator, &served);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const snapshot = try lists.capture(arena.allocator(), .{ .providers = null });
    var usage: ConnectionUsage = .init(io);
    const facts: []const catalog.Entry = &.{.{ .id = "gpt-6-sol", .context_window = null, .efforts = .{}, .provider = "openai" }};
    const marked = "\"refused\":[\"work\"]";
    var bytes: [8192]u8 = undefined;

    usage.begin(work, 1);
    for (0..2) |_| {
        var out = std.Io.Writer.fixed(&bytes);
        try renderModelList(.{ .writer = &out }, snapshot, &usage, facts);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), marked) == null);
    }
    usage.noteModelOutcome(work, "gpt-6-sol", 1, .refused);
    for (0..2) |_| {
        var out = std.Io.Writer.fixed(&bytes);
        try renderModelList(.{ .writer = &out }, snapshot, &usage, facts);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), marked) != null);
    }
}

test "a refresh observation names why a connection's model list could not be read, and only then" {
    const io = std.testing.io;
    const providers_module = @import("providers.zig");
    const protocol_reply = @import("protocol_reply.zig");
    const work = connection.Name.parse("work").?;
    var served: providers_module.Providers = .{};
    try served.table.set(work, .{ .formats = .testingResponses("https://work.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-work" } }, .list = .openai });
    var lists: ModelLists = .init(io, std.testing.allocator, &served);
    defer lists.deinit();
    var usage: ConnectionUsage = .init(io);
    const instance: protocol.InstanceId = @splat(0xab);
    var bytes: [8192]u8 = undefined;
    const Case = struct { result: anyerror![]const u8, status: protocol.ModelRefreshStatus, cause: protocol.ModelRefreshCause };
    const cases = [_]Case{
        .{ .result = error.ListingUnauthorized, .status = .failed, .cause = .unauthorized },
        .{ .result = error.ListingNotFound, .status = .failed, .cause = .not_found },
        .{ .result = "{\"data\":[{\"id\":\"m\"}]}", .status = .succeeded, .cause = .none },
    };
    for (cases) |case| {
        const generation = lists.request(.{ .live = work }).generation.?;
        try std.testing.expectEqual(generation, lists.startRefresh(work).?);
        lists.finish(.{ .live = .{ .name = work, .generation = generation, .body = case.result } });
        var request: @FieldType(wire_request.Request, "model_list") = .{ .mode = .observe, .connection = work, .instance = instance, .generation = generation };
        var out = std.Io.Writer.fixed(&bytes);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const snapshot = try lists.capture(arena.allocator(), .{ .providers = .{ .name = work, .generation = generation } });
        try renderModelRefresh(.{ .writer = &out }, snapshot, &usage, instance, &request, generation, &.{});
        var reply = try protocol_reply.modelRefresh(std.testing.allocator, out.buffered(), .{ .instance = instance, .generation = generation });
        defer reply.menu.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.status, reply.status);
        try std.testing.expectEqual(case.cause, reply.cause);
    }
}

test "preset overlay retains or replaces the whole preferences object" {
    var base: wire_request.Configuration = .{ .preferences = .{} };
    base.preferences.?.reasoning_effort.state = .value;
    try base.preferences.?.reasoning_effort.value.set("high");
    overlayConfiguration(&base, &.{});
    try std.testing.expectEqualStrings("high", base.preferences.?.reasoning_effort.value.slice());
    overlayConfiguration(&base, &.{ .preferences = .{} });
    try std.testing.expectEqual(protocol.FieldState.omitted, base.preferences.?.reasoning_effort.state);
}

pub const testing_parts = if (builtin.is_test) struct {
    pub fn needsClient(request: *const wire_request.Request) bool {
        return switch (request.*) {
            .message, .configure, .read_result, .read_action_arguments, .read_action_call_id => true,
            else => false,
        };
    }

    pub fn prepare(replies: *Replies, reply: *Reply, prepared: Prepared) !void {
        if (!needsClient(prepared.request)) return replies.prepare(reply, prepared);
        var driver: ClientDriver = undefined;
        try driver.init(replies);
        defer driver.deinit();
        try driver.prepare(reply, prepared);
    }

    const Mutation = struct { protocol.Bounded(protocol.max_session_bytes), mutation_answer.Answer };

    pub fn mutation(replies: *Replies, request: *wire_request.Request, parts: ?InputCapture.Loan, target: mutation_answer.Target) !Mutation {
        const allocator = std.testing.allocator;
        var retained: ?named_scratch.Owner = null;
        defer std.debug.assert(retained == null);
        var reply: Reply = undefined;
        reply.init(std.testing.io, allocator, null);
        defer reply.deinit();
        {
            var offer: SessionEnvironments.Offer = if (request.* == .message) try .init(allocator, 0) else .{};
            defer offer.deinit(allocator);
            try prepare(replies, &reply, .{
                .socket = -1,
                .drop = .none,
                .instance = null,
                .needs_instance = false,
                .number = 1,
                .accepted_at_ns = 0,
                .request = request,
                .environment = if (request.* == .message) &offer else null,
                .parts = parts,
                .retained_scratch = &retained,
            });
        }
        const wire = try server_reply.sentWire(std.testing.io, allocator, &reply);
        defer allocator.free(wire);
        try std.testing.expect(wire.len >= 12);
        const status = try std.fmt.parseInt(u16, wire[9..12], 10);
        const session = switch (request.*) {
            inline .message, .configure => |*command| command.session.slice(),
            else => unreachable,
        };
        const decoded = @import("protocol_reply.zig").decodeMutationReply(.{ .status = status, .body = server_reply.bodyOf(wire) }, session, target);
        return .{ decoded.context.session, try decoded.answer };
    }

    pub const ClientDriver = struct {
        replies: *Replies,
        units: []store_module.LaneUnit,
        wake: @import("DispatchWake.zig") = .{},

        pub fn init(self: *ClientDriver, replies: *Replies) !void {
            const lanes = replies.store.lanes();
            self.* = .{ .replies = replies, .units = try std.testing.allocator.alloc(store_module.LaneUnit, lanes.len) };
            for (self.units, lanes) |*unit, *lane| {
                unit.init(lane);
                unit.attach(self.wake.sender());
            }
            replies.serveStore();
        }

        pub fn deinit(self: *ClientDriver) void {
            for (self.units) |*unit| {
                std.debug.assert(unit.idle() and unit.lane.nextLoan() == .none);
                unit.stop();
                unit.detach();
            }
            std.testing.allocator.free(self.units);
            self.replies.live = false;
        }

        pub fn newClient(self: *ClientDriver) Client {
            var client = Client.init(self.replies, store_module.LaneUnit.dispatchWake(self.wake.sender()));
            client.request.fixture = true;
            return client;
        }

        pub fn settle(self: *ClientDriver) !void {
            for (self.units) |*unit| {
                if (!unit.receive(false)) continue;
                unit.settleForTesting();
                return;
            }
            return error.TestUnexpectedResult;
        }

        fn settleBirth(self: *ClientDriver, client: *const Client) !void {
            const birth: *const store_module.Birth = @fieldParentPtr("loan", client.request.waiting.?);
            const store = self.replies.store;
            const loop = try std.testing.allocator.create(store_module.MailLoop);
            defer std.testing.allocator.destroy(loop);
            loop.init(store, store.bindTo(&birth.request.parent), .{}, skill_owner.mail_files);
            defer std.debug.assert(loop.drain());
            while (!client.ready()) {
                try std.testing.expect(try loop.advance());
                if (loop.waiting) try self.settle();
            }
            try std.testing.expect(!loop.waiting and loop.birth == null);
        }

        pub fn prepare(self: *ClientDriver, reply: *Reply, prepared: Prepared) !void {
            var client = self.newClient();
            defer client.deinit();
            while (true) {
                try client.prepare(self.replies, reply, prepared);
                if (!client.pending()) return;
                if (client.request.waiting.?.kind == .mail) try self.settleBirth(&client) else try self.settle();
                try std.testing.expect(reply.body == .none);
                try std.testing.expect(client.ready());
            }
        }
    };

    pub fn sharedOf(host: *Fixture) Shared {
        return .{
            .io = host.io,
            .allocator = host.allocator,
            .lease = host.lease,
            .store = host.store,
            .lifecycle = host.lifecycle,
            .probes = host.probes,
            .retention = host.retention,
            .model_lists = &host.model_lists,
            .usage = &host.usage,
            .usage_asks = &host.usage_asks,
            .scratch_used = &host.scratch_used,
            .environments = host.environments,
        };
    }

    pub fn factsOf(host: *const Fixture) Facts {
        return .{
            .instance = host.instance,
            .intake_capacity = host.intake_capacity,
            .descriptor_soft_limit = host.descriptor_soft_limit,
            .started_at = host.started_at,
            .settings_digest = host.settings_digest,
            .served = host.providers.served(),
            .presets = host.presets,
            .bash_home = host.bash_facts.home,
        };
    }

    pub fn repliesOf(host: *Fixture, execution_state: *execution_owner.Execution) Replies {
        return Replies.init(sharedOf(host), testing_parts.factsOf(host), execution_state);
    }

    pub fn startReplies(host: *Fixture, execution_state: *execution_owner.Execution) Replies {
        execution_state.init(&.{}, null, host.lifecycle, &host.scratch_used, null);
        return repliesOf(host, execution_state);
    }
} else struct {};

fn controlSubject(comptime kind: command_spec.CommandKind, command: *const @FieldType(wire_request.Request, @tagName(kind))) host_reply.MutationSubject(kind) {
    return switch (kind) {
        .session_stop, .session_archive, .session_pin, .session_retry => command.session.slice(),
        .model_interruption => .{ .session = command.session, .turn_id = command.turn_id, .operation_id = command.operation_id },
        .permission_decision => .{ .session = command.session, .action_id = command.action_id, .decision = command.decision },
        .action_background, .action_stop => .{ .session = command.session, .action_id = command.action_id },
        .configure, .message => @compileError("control subject requires a control kind"),
    };
}

fn renderModelList(out: protocol.JsonOut, snapshot: ModelLists.Snapshot, usage: *ConnectionUsage, facts: []const @import("model_catalog.zig").Entry) error{BufferTooLarge}!void {
    out.writer.writeAll(protocol.model_list_reply.head) catch return error.BufferTooLarge;
    _ = snapshot.write(out.writer, facts, usage) catch return error.BufferTooLarge;
    out.writer.writeAll(protocol.model_list_reply.suffix(snapshot.catalog_status)) catch return error.BufferTooLarge;
}

fn renderModelRefresh(out: protocol.JsonOut, snapshot: ModelLists.Snapshot, usage: *ConnectionUsage, instance_id: protocol.InstanceId, request: *const @FieldType(wire_request.Request, "model_list"), generation: u64, facts: []const @import("model_catalog.zig").Entry) error{BufferTooLarge}!void {
    const writer = out.writer;
    writer.writeAll(protocol.model_refresh_reply.head) catch return error.BufferTooLarge;
    var status: protocol.ModelRefreshStatus = .accepted;
    var cause: protocol.ModelRefreshCause = .none;
    if (request.mode == .observe) {
        if (!std.mem.eql(u8, &request.instance.?, &instance_id)) {
            status = .stale_instance;
            writer.writeAll("[]") catch return error.BufferTooLarge;
        } else {
            const result = snapshot.write(writer, facts, usage) catch return error.BufferTooLarge;
            status = result.status();
            cause = result.cause();
            if (!result.listed()) writer.writeAll("[]") catch return error.BufferTooLarge;
        }
    } else writer.writeAll("[]") catch return error.BufferTooLarge;
    const instance = std.fmt.bytesToHex(instance_id, .lower);
    writer.print(",\"instance\":\"{s}\",\"generation\":\"{d}\",\"status\":\"{s}\",\"cause\":\"{s}\"", .{ &instance, generation, @tagName(status), @tagName(cause) }) catch return error.BufferTooLarge;
    writer.writeAll(protocol.model_list_reply.suffix(snapshot.catalog_status)) catch return error.BufferTooLarge;
}

fn renderAppCallMismatch(out: protocol.JsonOut, name: []const u8) !void {
    try out.appendShape(protocol.app_call_mismatch_reply, .{name});
}

fn renderAppCallClaim(out: protocol.JsonOut, call: ?protocol.ClaimedAppCall) !void {
    try out.appendShape(protocol.app_call_claim_reply, .{protocol.ClaimedAppCallJson.optional(call)});
}

fn renderAppCallResult(out: protocol.JsonOut, settled: bool) !void {
    try out.appendShape(protocol.app_call_result_reply, .{settled});
}

fn renderHistoryImportBegun(out: protocol.JsonOut, begun: server_import.Begun) !void {
    try out.appendShape(protocol.history_import_begin_reply, .{ begun.import_id, begun.next_ordinal, begun.sealed });
}

fn renderHistoryImportLanded(out: protocol.JsonOut, landed: server_import.Landed) !void {
    try out.appendShape(protocol.history_import_item_reply, .{ true, landed.dropped_reasoning });
}

fn renderHistoryImportSealed(out: protocol.JsonOut, sealed: server_import.Sealed) !void {
    try out.appendShape(protocol.history_import_seal_reply, .{ sealed.sealed, sealed.landed });
}

fn renderActionValueReceipt(out: protocol.JsonOut, receipt: anytype) !void {
    try out.appendShape(protocol.action_publish_reply, .{ receipt.action_id, receipt.ordinal, receipt.admission_id, receipt.replayed });
}

fn replyJson(fd: *Reply, status: u16, max_bytes: usize, comptime render: anytype, args: anytype) !void {
    _ = try fd.start(try Answer.json(server_reply.allocatorOf(fd), status, max_bytes, .reserved, render, args), .{});
}

fn replyJsonGrowing(fd: *Reply, status: u16, max_bytes: usize, comptime render: anytype, args: anytype) !void {
    _ = try fd.start(try Answer.json(server_reply.allocatorOf(fd), status, max_bytes, .growing, render, args), .{});
}

fn deliverActivityContentForTesting(replies: *Replies, fd: std.posix.fd_t, request: @FieldType(wire_request.Request, "activity_content")) !void {
    var command = request;
    var reply: Reply = undefined;
    reply.init(replies.io, replies.allocator, null);
    defer reply.deinit();
    try Replies.replyActivityContent(replies, &reply, &command, 0);
    sendReply(replies.io, fd, &reply) catch |err| replies.fenceIfStoreFailed("public content", err);
}

test "damaged content refuses only the affected read or ends its started body" {
    const action_arguments = "{\"description\":\"Run\",\"cmd\":\"true\"}";
    const Route = enum { activity, part, result, arguments, call_id };
    const Damage = enum { digest, short, missing_content, missing_part, invalid_range, inflated_length, marked_parts, delete_after_prepare, exhausted };
    const Case = struct {
        fn prepareRequest(storage: *store_module.Store, tmp: *std.testing.TmpDir, route: Route, text: []const u8, request: *wire_request.Request) !void {
            const testing = store_module.testing;
            const session = try testing.configureTestSession(storage, "damaged");
            switch (route) {
                .activity => {
                    try testing.submitTestMessage(storage, tmp, "input", "input", session.slice(), text);
                    const position = try testing.queryU64(storage, "SELECT admission_position FROM admission WHERE command_key=?1", .{"input"});
                    request.* = .{ .activity_content = .{ .session = session, .position = position } };
                },
                .part => {
                    try testing.submitTestMessageParts(storage, tmp, "parts", session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = text } });
                    const id = try testing.queryU64(storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{"parts"});
                    request.* = .{ .public_part_content = .{ .session = session, .owner = .{ .message = id }, .part = 1, .stream = true } };
                },
                .result => {
                    try testing.answerTestTurn(storage, tmp, session.slice(), "answer", &.{.{ .encoded = text, .decoded = text }});
                    request.* = .{ .read_result = .{} };
                    try request.read_result.key.set("answer-key");
                },
                .arguments, .call_id => {
                    try testing.submitTestMessage(storage, tmp, "input", "input", session.slice(), "run");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const call_id = if (route == .call_id) text else "call";
                    const args = if (route == .arguments) text else action_arguments;
                    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, args, .{});
                    defer std.testing.allocator.free(encoded);
                    try store_module.settleCallsForTesting(storage, tmp, binding, "call", &.{.{
                        .item_id = "item",
                        .name = "bash",
                        .encoded_call_id = call_id,
                        .decoded_call_id = call_id,
                        .encoded_arguments = encoded[1 .. encoded.len - 1],
                        .decoded_arguments = args,
                    }});
                    const action = try testing.queryU64(storage, "SELECT action_id FROM action_operation WHERE session_ref=?1", .{session.slice()});
                    const read: protocol.ReadActionArguments = .{ .session = session, .action_id = action };
                    request.* = if (route == .arguments) .{ .read_action_arguments = read } else .{ .read_action_call_id = read };
                },
            }
        }

        fn expectRefusal(wire: []const u8, comptime status: u16, comptime kind: protocol.ErrorType, comptime code: []const u8) !void {
            try std.testing.expect(std.mem.startsWith(u8, wire, std.fmt.comptimePrint("HTTP/1.1 {d} ", .{status})));
            try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"" ++ @tagName(kind) ++ "\",\"code\":\"" ++ code ++ "\"}", server_reply.bodyOf(wire));
        }

        fn check(route: Route, damage: Damage, later: bool) !void {
            errdefer std.debug.print("{t} {t} later={}\n", .{ route, damage, later });
            const testing = store_module.testing;
            const sql = testing.sqlite_only;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_module.Store = undefined;
            try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const good = try testing.configureTestSession(&storage, "intact");
            const public = route == .activity or route == .part;
            const window: usize = if (public) protocol.content_window_bytes else store_module.ContentReader.content_window_bytes;
            const text = try std.testing.allocator.alloc(u8, action_arguments.len + if (later) window else 0);
            defer std.testing.allocator.free(text);
            @memset(text, if (route == .arguments) ' ' else 'x');
            text[text.len - 1] = 'Z';
            if (route == .arguments) @memcpy(text[text.len - action_arguments.len ..], action_arguments);
            var request: wire_request.Request = undefined;
            try prepareRequest(&storage, &tmp, route, text, &request);
            const digest = protocol.contentDigest(text);
            const id = try sql.queryU64(&storage, "SELECT content_id FROM content WHERE digest=?1", .{testing.Blob{ .bytes = &digest }});
            if (damage == .invalid_range or damage == .inflated_length) {
                request.public_part_content.stream = false;
                request.public_part_content.start = 1 << 31;
            }
            switch (damage) {
                .digest => try sql.exec(&storage, "UPDATE content SET payload=CAST(substr(payload,1,byte_length-1)||X'00' AS BLOB) WHERE content_id=?1", .{id}),
                .invalid_range, .delete_after_prepare, .exhausted => {},
                .short, .inflated_length => {
                    try sql.exec(&storage, "PRAGMA ignore_check_constraints=ON", .{});
                    defer sql.exec(&storage, "PRAGMA ignore_check_constraints=OFF", .{}) catch unreachable;
                    if (damage == .short)
                        try sql.exec(&storage, "UPDATE content SET payload=substr(payload,1,byte_length-1) WHERE content_id=?1", .{id})
                    else
                        try sql.exec(&storage, "UPDATE content SET byte_length=?2 WHERE content_id=?1", .{ id, request.public_part_content.start + 1 });
                },
                .marked_parts => try sql.exec(&storage, "UPDATE content SET form=1 WHERE content_id=?1", .{id}),
                .missing_part => try sql.exec(&storage, "DELETE FROM content_part WHERE part_content_id=?1", .{id}),
                .missing_content => try sql.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{id}),
            }
            var lease: platform.StoreLease = undefined;
            lease.paths = .{};
            var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
            try lease.paths.scratch.set(root);
            var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
            const limit = if (damage == .exhausted) @min(protocol.content_window_bytes, text.len - 1) else text.len;
            var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = limit }, &.{});
            host.retention = &retention;
            var host_parts: TestParts = undefined;
            host_parts.attach(&host, &lease);
            var execution_state: execution_owner.Execution = undefined;
            var replies = testing_parts.startReplies(&host, &execution_state);
            var retained: ?named_scratch.Owner = null;
            {
                var reply: Reply = undefined;
                reply.init(host.io, host.allocator, null);
                defer reply.deinit();
                try testing_parts.prepare(&replies, &reply, .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 1, .accepted_at_ns = 0, .request = &request, .environment = null, .parts = null, .retained_scratch = &retained });
                const held: u64 = if (!public and damage == .delete_after_prepare) text.len else 0;
                try std.testing.expectEqual(held, host.scratch_used.load(.acquire));
                if (damage == .delete_after_prepare) try sql.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{id});
                if (later and public) {
                    var sockets: [2]c_int = undefined;
                    try std.testing.expectEqual(0, std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
                    defer _ = std.c.close(sockets[0]);
                    defer _ = std.c.close(sockets[1]);
                    try std.testing.expectError(error.SessionDamaged, sendReply(host.io, sockets[0], &reply));
                    _ = socket_os.shutdown(sockets[0], std.c.SHUT.WR);
                    var wire: [protocol.content_window_bytes + 512]u8 = undefined;
                    const count = std.c.recv(sockets[1], &wire, wire.len, std.c.MSG.WAITALL);
                    try std.testing.expect(count > 0);
                    const received = wire[0..@intCast(count)];
                    try std.testing.expect(std.mem.startsWith(u8, received, "HTTP/1.1 200 "));
                    try std.testing.expect(std.mem.indexOf(u8, received, "\r\nContent-Type: application/octet-stream\r\n") != null);
                    try std.testing.expectEqualStrings(text[0..protocol.content_window_bytes], server_reply.bodyOf(received));
                } else {
                    const wire = try server_reply.sentWire(host.io, host.allocator, &reply);
                    defer host.allocator.free(wire);
                    switch (damage) {
                        .delete_after_prepare => {
                            try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 "));
                            try std.testing.expect(std.mem.indexOf(u8, wire, "\r\nContent-Type: text/plain; charset=utf-8\r\n") != null);
                            try std.testing.expectEqualStrings(text, server_reply.bodyOf(wire));
                        },
                        .missing_content => switch (route) {
                            .result => try expectRefusal(wire, 409, .result_unavailable, "result_deleted"),
                            .arguments, .call_id => try expectRefusal(wire, 409, .action_unavailable, "ContentNotFound"),
                            .activity => try expectRefusal(wire, 409, .activity_unavailable, "ContentNotFound"),
                            .part => try expectRefusal(wire, 409, .parts_unavailable, "ContentNotFound"),
                        },
                        .missing_part => try expectRefusal(wire, 409, .parts_unavailable, "ContentNotFound"),
                        .invalid_range => try expectRefusal(wire, 409, .parts_unavailable, "RangeOutOfBounds"),
                        .exhausted => try expectRefusal(wire, 507, .observation_error, "ReportScratchExhausted"),
                        .short, .digest, .inflated_length, .marked_parts => try expectRefusal(wire, 500, .observation_error, "SessionDamaged"),
                    }
                }
            }
            try std.testing.expectEqual(0, host.scratch_used.load(.acquire));
            try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
            try std.testing.expect((try storage.inspectSessionForTesting(good.slice())).found);
            try testing.submitTestMessage(&storage, &tmp, "next", "next", good.slice(), "still here");
        }
    };

    for ([_]Damage{ .missing_part, .invalid_range, .inflated_length }) |damage| try Case.check(.part, damage, false);
    for ([_]Route{ .result, .arguments, .call_id }) |route| {
        try Case.check(route, .marked_parts, false);
        try Case.check(route, .exhausted, false);
        try Case.check(route, .exhausted, true);
    }
    for (std.enums.values(Route)) |route| {
        try Case.check(route, .missing_content, false);
        try Case.check(route, .delete_after_prepare, true);
        for ([_]Damage{ .digest, .short }) |damage| {
            try Case.check(route, damage, false);
            try Case.check(route, damage, true);
        }
    }
}

test "INS-5 activity content stream native delivery reads each byte once and closes on failed handoff" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    const expected = @as([8189]u8, @splat('x')) ++ @as([257 * "é中🙂\n\\\"/".len]u8, @bitCast(@as([257]["é中🙂\n\\\"/".len]u8, @splat("é中🙂\n\\\"/".*)))) ++ "tail";
    const projected = try store_module.testingPublicProjection(&storage, &tmp, &.{
        .{ .encoded = &@as([8189]u8, @splat('x')), .decoded = &@as([8189]u8, @splat('x')) },
        .{ .encoded = @as([257 * "\\u00e9\\u4e2d\\ud83d\\ude42\\n\\\\\\\"\\/".len]u8, @bitCast(@as([257]["\\u00e9\\u4e2d\\ud83d\\ude42\\n\\\\\\\"\\/".len]u8, @splat("\\u00e9\\u4e2d\\ud83d\\ude42\\n\\\\\\\"\\/".*)))) ++ "tail", .decoded = @as([257 * "é中🙂\n\\\"/".len]u8, @bitCast(@as([257]["é中🙂\n\\\"/".len]u8, @splat("é中🙂\n\\\"/".*)))) ++ "tail" },
    });
    const command: @FieldType(wire_request.Request, "activity_content") = .{ .session = projected.session, .position = projected.position };
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var sockets: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sockets));
    defer _ = std.c.close(sockets[0]);
    defer _ = std.c.close(sockets[1]);
    const Peer = struct {
        fd: std.posix.fd_t,
        returned: std.posix.fd_t,
        received: [expected.len + 320]u8 = undefined,
        used: usize = 0,
        failed: bool = false,

        /// Darwin (#934): can mark a Unix socket's end without waking a reader blocked on
        /// it.
        fn drain(self: *@This()) void {
            while (true) {
                var ready = [_]std.c.pollfd{
                    .{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 },
                    .{ .fd = self.returned, .events = std.posix.POLL.IN, .revents = 0 },
                };
                const polled = std.c.poll(&ready, ready.len, -1);
                if (polled < 0) {
                    if (std.posix.errno(polled) == .INTR) continue;
                    self.failed = true;
                    return;
                }
                while (true) {
                    if (self.used == self.received.len) {
                        self.failed = true;
                        return;
                    }
                    const count = std.c.recv(self.fd, self.received[self.used..].ptr, self.received.len - self.used, std.c.MSG.DONTWAIT);
                    if (count < 0) switch (std.posix.errno(count)) {
                        .INTR => continue,
                        .AGAIN => break,
                        else => {
                            self.failed = true;
                            return;
                        },
                    };
                    if (count == 0) return;
                    self.used += @intCast(count);
                }
                if (ready[1].revents != 0) return;
            }
        }
    };
    var returned: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&returned));
    defer _ = std.c.close(returned[0]);
    defer _ = std.c.close(returned[1]);
    var peer = Peer{ .fd = sockets[1], .returned = returned[0] };
    storage.testing_content_work = .{};
    {
        const thread = try std.Thread.spawn(.{}, Peer.drain, .{&peer});
        defer {
            std.debug.assert(std.c.write(returned[1], "r", 1) == 1);
            thread.join();
        }
        var replies = testing_parts.repliesOf(&host, &execution_state);
        try deliverActivityContentForTesting(&replies, sockets[0], command);
    }
    try std.testing.expectEqual(@as(u64, expected.len), storage.testing_content_work.read.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), storage.testing_content_work.closes.load(.monotonic));
    try std.testing.expect(!storage.isFenced());
    try std.testing.expect(!peer.failed);
    const body_start = (std.mem.indexOf(u8, peer.received[0..peer.used], "\r\n\r\n") orelse return error.MissingHeaders) + 4;
    try std.testing.expectEqualStrings(expected, peer.received[body_start..peer.used]);
    storage.testing_content_work = .{};
    var replies = testing_parts.repliesOf(&host, &execution_state);
    try deliverActivityContentForTesting(&replies, -1, command);
    try std.testing.expectEqual(@as(u64, protocol.content_window_bytes), storage.testing_content_work.read.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), storage.testing_content_work.closes.load(.monotonic));
    try std.testing.expect(!storage.isFenced());
}

fn configureForTest(replies: *Replies, command: *const wire_request.ConfigureCommand) !testing_parts.Mutation {
    var request: wire_request.Request = .{ .configure = command.* };
    try request.configure.store.set(replies.lease.paths.store_identity.slice());
    return testing_parts.mutation(replies, &request, null, .configure);
}

test "presets seed configure before Store validation and idempotency" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const spec = (try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"model":"gpt-6.1-sol","effort":"low","compactAt":10000,"tools":[],"permissionMode":"ask","connection":"openai","instructions":"Preset instructions","outputSchema":{"type":"object"},"label":"Preset label"}
    , .{})).object;
    const presets = [_]core_tools.Preset{.{ .name = "review", .spec = spec }};
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage, .presets = &presets };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    const create = try arena.create(wire_request.ConfigureCommand);
    create.* = .{ .preset = .{} };
    try create.preset.?.set("review");
    try create.key.set("preset-create");
    create.configuration.workspace.state = .value;
    try create.configuration.workspace.value.set(root);
    const reload = try arena.create(wire_request.ConfigureCommand);
    reload.* = .{ .preset = create.preset, .reload_skills = true };
    try reload.key.set("skills-reload-preset-empty");
    var replies = testing_parts.startReplies(&host, &execution_state);
    for ([_]bool{ false, true }) |replayed| {
        _, const refusal = try configureForTest(&replies, reload);
        try std.testing.expectEqual(replayed, refusal.replayed);
        try std.testing.expectEqualStrings("unknown_session", refusal.result.rejected.slice());
    }
    reload.reload_skills = false;
    _, const conflict = try configureForTest(&replies, reload);
    try std.testing.expect(conflict.result == .conflict);
    const session, const first = try configureForTest(&replies, create);
    try std.testing.expect(first.result == .accepted and !first.replayed);
    var observed = try storage.inspectSessionForTesting(session.slice());
    try std.testing.expectEqualStrings("gpt-6.1-sol", observed.model.slice());
    try std.testing.expectEqual(@as(?u64, 10000), observed.compaction_trigger_override);
    try std.testing.expectEqual(protocol.ReasoningEffort.low, observed.reasoning_effort_override.?);
    try std.testing.expectEqualStrings("ask", observed.permission_mode.slice());
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest("Preset instructions"), &observed.instructions.digest);
    try std.testing.expect(observed.output_schema != null);
    const replay_session, const replay = try configureForTest(&replies, create);
    try std.testing.expect(replay.result == .accepted and replay.replayed);
    try std.testing.expectEqualStrings(session.slice(), replay_session.slice());
    try std.testing.expectEqual(first.result.accepted.configure.revision, replay.result.accepted.configure.revision);

    const override = try arena.create(wire_request.ConfigureCommand);
    override.* = .{ .preset = create.preset };
    try override.key.set("preset-overrides");
    override.configuration.model.state = .value;
    try override.configuration.model.value.set("preset-override-model");
    override.configuration.provider.state = .value;
    try override.configuration.provider.value.set("codex");
    override.configuration.workspace.state = .value;
    try override.configuration.workspace.value.set(root);
    override.configuration.reasoning_effort.state = .explicit_null;
    override.configuration.compaction_trigger.state = .value;
    try override.configuration.compaction_trigger.value.set("12000");
    override.configuration.tools = try .of(&.{"start_agent"});
    override.configuration.permission_mode.state = .value;
    try override.configuration.permission_mode.value.set("bypass");
    override.configuration.label.state = .explicit_null;
    override.configuration.output_schema.state = .explicit_null;
    override.configuration.instructions = .{
        .state = .value,
        .borrowed = "Overridden instructions".ptr,
        .length = "Overridden instructions".len,
        .digest = protocol.contentDigest("Overridden instructions"),
    };
    const other_session, const overridden = try configureForTest(&replies, override);
    try std.testing.expect(overridden.result == .accepted);
    try storage.inspectSession(other_session.slice(), &observed);
    try std.testing.expectEqualStrings("preset-override-model", observed.model.slice());
    try std.testing.expectEqualStrings("codex", observed.provider.?.slice());
    try std.testing.expectEqualStrings(root, observed.workspace.slice());
    try std.testing.expectEqual(@as(?u64, 12000), observed.compaction_trigger_override);
    try std.testing.expectEqual(@import("configuration_defaults.zig").startEffort(@import("model_capability.zig").default_facts, "preset-override-model"), observed.reasoning_effort_override);
    try std.testing.expectEqualStrings("bypass", observed.permission_mode.slice());
    try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member WHERE tool_set_id=?1", .{observed.tool_set_id}));
    try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=?1 AND tool.name='start_agent'", .{observed.tool_set_id}));
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest("Overridden instructions"), &observed.instructions.digest);
    try std.testing.expect(observed.output_schema == null);

    const edited_spec = (try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"model":"gpt-6-sol","effort":"low","compactAt":10000,"tools":[],"permissionMode":"ask","connection":"openai","instructions":"Preset instructions","outputSchema":{"type":"object"},"label":"Preset label"}
    , .{})).object;
    const edited_presets = [_]core_tools.Preset{.{ .name = "review", .spec = edited_spec }};
    replies.presets = &edited_presets;
    const same_session, const same = try configureForTest(&replies, override);
    try std.testing.expect(same.result == .accepted and same.replayed);
    try std.testing.expectEqualStrings(other_session.slice(), same_session.slice());
    _, const changed = try configureForTest(&replies, create);
    try std.testing.expect(changed.result == .conflict);
    try storage.inspectSession(session.slice(), &observed);
    try std.testing.expectEqualStrings("gpt-6.1-sol", observed.model.slice());

    const invalid = try arena.create(wire_request.ConfigureCommand);
    invalid.* = .{ .preset = create.preset };
    try invalid.key.set("preset-invalid-resolved");
    invalid.configuration.workspace.state = .value;
    try invalid.configuration.workspace.value.set(root);
    invalid.configuration.compaction_trigger.state = .value;
    try invalid.configuration.compaction_trigger.value.set("0");
    _, const refused = try configureForTest(&replies, invalid);
    try std.testing.expectEqualStrings("invalid_compaction_trigger", refused.result.rejected.slice());
    replies.presets = &.{};
    _, const removed = try configureForTest(&replies, create);
    try std.testing.expect(removed.result == .conflict);
    const missing = try arena.create(wire_request.ConfigureCommand);
    missing.* = .{ .preset = create.preset };
    try missing.key.set("preset-missing");
    _, const unknown = try configureForTest(&replies, missing);
    try std.testing.expectEqualStrings("unknown_preset", unknown.result.rejected.slice());
    replies.presets = &presets;
    _, const refused_again = try configureForTest(&replies, missing);
    try std.testing.expect(refused_again.replayed);
    try std.testing.expectEqualStrings("unknown_preset", refused_again.result.rejected.slice());
    invalid.session = session;
    try invalid.key.set("preset-on-update");
    for ([_]bool{ false, true }) |replayed| {
        _, const update = try configureForTest(&replies, invalid);
        try std.testing.expectEqual(replayed, update.replayed);
        try std.testing.expectEqualStrings("preset_on_update", update.result.rejected.slice());
    }
}

test "MCP list routes ask one named server or every server, refuse unknown or fenced asks, and report the Host instance" {
    const io = std.testing.io;
    const instance_hex = "7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e";
    var docs: server_mcp_settings.Server = .{ .background_after_ms = null };
    try docs.label.set("docs");
    var notes: server_mcp_settings.Server = .{ .background_after_ms = null };
    try notes.label.set("notes");
    var servers = [_]server_mcp_settings.Server{ docs, notes };
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined, .instance = @splat(0x7e) };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);

    var request: @FieldType(wire_request.Request, "tools_reload") = .{};
    request.server = .{};
    try request.server.?.set("missing");
    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        var replies = testing_parts.repliesOf(&host, &execution_state);
        try Replies.replyToolsReload(&replies, &reply, &request);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 400 "));
        try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(wire), "\"code\":\"unknown_mcp_server\"") != null);
    }
    try std.testing.expectEqual(@as(u64, 0), owner.rows[0].ask_generation.load(.acquire) + owner.rows[1].ask_generation.load(.acquire));
    try std.testing.expect(!host.lifecycle.dispatchWakeIsSet());

    _ = host.lifecycle.advance(.stopping);
    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        request.server = null;
        var replies = testing_parts.repliesOf(&host, &execution_state);
        try Replies.replyToolsReload(&replies, &reply, &request);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 503 "));
        try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(wire), "dispatch_fenced") != null);
    }
    try std.testing.expectEqual(@as(u64, 0), owner.rows[0].ask_generation.load(.acquire) + owner.rows[1].ask_generation.load(.acquire));
    host_parts.attach(&host, undefined);

    request.server = .{};
    try request.server.?.set("notes");
    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        var replies = testing_parts.repliesOf(&host, &execution_state);
        try Replies.replyToolsReload(&replies, &reply, &request);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"tools_reload_reply\",\"instance\":\"" ++ instance_hex ++ "\",\"asked\":[{\"server\":\"notes\",\"generation\":\"1\"}]}", server_reply.bodyOf(wire));
    }
    try std.testing.expectEqual(@as(u64, 0), owner.rows[0].ask_generation.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), owner.rows[1].ask_generation.load(.acquire));
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());

    host.lifecycle.resetDispatchWake();
    request.server = null;
    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        var replies = testing_parts.repliesOf(&host, &execution_state);
        try Replies.replyToolsReload(&replies, &reply, &request);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"tools_reload_reply\",\"instance\":\"" ++ instance_hex ++ "\",\"asked\":[{\"server\":\"docs\",\"generation\":\"1\"},{\"server\":\"notes\",\"generation\":\"2\"}]}", server_reply.bodyOf(wire));
    }
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());

    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        var replies = testing_parts.repliesOf(&host, &execution_state);
        try Replies.replyToolsStatus(&replies, &reply);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"tools_status\",\"instance\":\"" ++ instance_hex ++ "\",\"servers\":[{\"server\":\"docs\",\"state\":\"idle\",\"last\":\"never\",\"finished\":\"0\",\"tools\":\"0\",\"left_out\":\"0\",\"listen\":\"off\"},{\"server\":\"notes\",\"state\":\"idle\",\"last\":\"never\",\"finished\":\"0\",\"tools\":\"0\",\"left_out\":\"0\",\"listen\":\"off\"}]}", server_reply.bodyOf(wire));
    }

    var bare = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined, .instance = @splat(0x7e) };
    var bare_parts: TestParts = undefined;
    bare_parts.attach(&bare, undefined);
    var bare_execution: execution_owner.Execution = undefined;
    bare_execution.init(&.{}, null, &bare_parts.lifecycle, &bare.scratch_used, null);
    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        var bare_replies = testing_parts.repliesOf(&bare, &bare_execution);
        try Replies.replyToolsReload(&bare_replies, &reply, &.{});
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"tools_reload_reply\",\"instance\":\"" ++ instance_hex ++ "\",\"asked\":[]}", server_reply.bodyOf(wire));
    }
    {
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        var bare_replies = testing_parts.repliesOf(&bare, &bare_execution);
        try Replies.replyToolsStatus(&bare_replies, &reply);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"tools_status\",\"instance\":\"" ++ instance_hex ++ "\",\"servers\":[]}", server_reply.bodyOf(wire));
    }
    try std.testing.expect(!bare.lifecycle.dispatchWakeIsSet());
}

test "configure parent inherits the Host environment only after a fresh creation" {
    try inheritEnvironment(&.{ .engine = .sqlite });
}

test "store.mysql configure parent inherits the Host environment on a different lane only after a fresh creation" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    try onMysql(inheritEnvironment);
}

fn inheritEnvironment(case: *const store_module.testing.Case) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    try lease.paths.store_identity.set("s");
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreLanes(case, &storage, &tmp, io);
    defer storage.close() catch unreachable;
    var environments: SessionEnvironments = undefined;
    try environments.init(io, allocator);
    defer environments.deinit();
    var host: Fixture = .{ .io = io, .allocator = allocator, .lease = &lease, .store = &storage, .environments = &environments };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    var create = try store_module.testing.completeConfiguration("env-parent", "", root, "model-a");
    create.configuration.tools = try .of(&.{"bash"});
    const parent_reply = try storage.configure(&create, .{});
    const parent = parent_reply.accepted.session;
    var child: wire_request.ConfigureCommand = .{};
    child.configuration = (try store_module.testingCompleteConfiguration("unused", "", root, "model-a")).configuration;
    child.configuration.workspace.state = .omitted;
    child.configuration.tools = try .of(&.{"bash"});
    try child.configuration.permission_mode.value.set("ask");
    child.configuration.parent.state = .value;
    try child.configuration.parent.value.set(parent.slice());
    var replies = testing_parts.startReplies(&host, &execution_state);
    const text = "child";
    for ([_]std.meta.Tag(wire_request.Request){ .configure, .message }, 0..) |kind, index| {
        var offer = try SessionEnvironments.Offer.init(allocator, 4);
        defer offer.deinit(allocator);
        @memcpy(offer.room(), "A=1\x00");
        environments.offer(parent.slice(), .{ .origin = .person, .admission = index * 2 + 1 }, &offer);
        var request: wire_request.Request = if (kind == .configure)
            .{ .configure = child }
        else
            .{ .message = .{ .configuration = child.configuration, .text = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) } } };
        const target: mutation_answer.Target = if (kind == .configure) .configure else .{ .message = .{ .bytes = text.len, .digest = protocol.contentDigest(text), .creates_session = true } };
        const key = switch (request) {
            inline .message, .configure => |*command| key: {
                try command.store.set("s");
                break :key &command.key;
            },
            else => unreachable,
        };
        var buffer: [64]u8 = undefined;
        const lanes = storage.lanes().len;
        const session = for (0..store_module.testing.homeDraws(@intCast(lanes))) |draw| {
            try key.set(try std.fmt.bufPrint(&buffer, "env-child-{s}-{d}", .{ @tagName(kind), draw }));
            const id, const result = try testing_parts.mutation(&replies, &request, null, target);
            try std.testing.expect(result.result == .accepted and !result.replayed);
            if (lanes == 1 or storage.bindToRef(id.slice()) != storage.bindToRef(parent.slice())) break id;
        } else return error.TestUnexpectedResult;
        const copied = (try environments.copy(session.slice(), allocator)).?;
        defer allocator.free(copied);
        try std.testing.expectEqualStrings("A=1\x00", copied);
        const count = environments.len;
        var newer = try SessionEnvironments.Offer.init(allocator, 4);
        defer newer.deinit(allocator);
        @memcpy(newer.room(), "B=2\x00");
        environments.offer(parent.slice(), .{ .origin = .person, .admission = index * 2 + 2 }, &newer);
        const replay_session, const replay = try testing_parts.mutation(&replies, &request, null, target);
        try std.testing.expect(replay.result == .accepted and replay.replayed);
        try std.testing.expectEqualStrings(session.slice(), replay_session.slice());
        const retained = (try environments.copy(session.slice(), allocator)).?;
        defer allocator.free(retained);
        try std.testing.expectEqualStrings("A=1\x00", retained);
        try key.set(try std.fmt.bufPrint(&buffer, "env-refused-{s}", .{@tagName(kind)}));
        const configuration = if (kind == .configure) &request.configure.configuration else &request.message.configuration.?;
        configuration.tools = try .of(&.{"timer"});
        _, const refusal = try testing_parts.mutation(&replies, &request, null, target);
        try std.testing.expectEqualStrings("tools_not_in_parent", refusal.result.rejected.slice());
        configuration.parent = .{};
        configuration.tools = .{};
        for ([_]u3{ 0b010, 0b111 }) |mask| {
            if (mask == 0b111) {
                configuration.provider = .{};
                configuration.model = .{};
            }
            try key.set(try std.fmt.bufPrint(&buffer, "legacy-missing-{s}-{d}", .{ @tagName(kind), mask }));
            for ([_]bool{ false, true }) |replayed| {
                _, const missing = try testing_parts.mutation(&replies, &request, null, target);
                try std.testing.expectEqualStrings("missing_settings", missing.result.rejected.slice());
                try std.testing.expectEqual(mask, missing.missing.?.bits);
                try std.testing.expectEqual(replayed, missing.replayed);
            }
        }
        try std.testing.expectEqual(count, environments.len);
    }
}

test "every accepted control is traced exactly once before reply handling" {
    const native = @import("posix");
    const Probe = struct {
        observation: *TestObservation,
        accepted: bool,
        allocations: usize = 0,
        ordered: bool = true,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }

        fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.allocations += 1;
            self.ordered = self.ordered and
                self.observation.shared.state.load(.acquire) == @as(u64, if (self.accepted) 2 else 0);
            return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            return std.testing.allocator.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            return std.testing.allocator.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            std.testing.allocator.rawFree(memory, alignment, ret_addr);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var covered: std.EnumSet(command_spec.CommandKind) = .empty;
    inline for (comptime std.meta.tags(command_spec.CommandKind)) |kind| {
        if (comptime !command_spec.spec(kind).is_control) continue;
        covered.insert(kind);
        const Result = host_reply.MutationResult(kind);
        const rejected: Result = .{ .rejected = .{ .replayed = false, .code = .invalid_session_reference } };
        for ([_]Result{ MutationWitness.accepted(kind), rejected, .conflict, .session_damaged, .infrastructure_failure }) |initial| {
            for ([_]bool{ false, true }) |replayed| {
                for ([_]bool{ false, true }) |drop| {
                    var descriptors: [2]c_int = undefined;
                    try std.testing.expectEqual(@as(c_int, 0), native.pipe(&descriptors));
                    defer _ = native.close(descriptors[0]);
                    for (descriptors) |fd| try std.testing.expectEqual(@as(c_int, 0), native.fcntl(fd, native.F_SETFL, @as(c_int, native.O_NONBLOCK)));
                    const backing = native.tmpfile() orelse return error.TestUnexpectedResult;
                    defer _ = native.fclose(backing);
                    try std.testing.expectEqual(@as(c_int, 0), native.ftruncate(native.fileno(backing), TestObservation.state_bytes));
                    var observation = try TestObservation.init(descriptors[1], native.dup(native.fileno(backing)), .control, 37);
                    defer observation.close();
                    var host = Fixture{
                        .io = std.testing.io,
                        .allocator = std.testing.allocator,
                        .lease = undefined,
                        .store = &storage,
                    };
                    var host_parts: TestParts = undefined;
                    host_parts.attach(&host, undefined);
                    var execution_state: execution_owner.Execution = undefined;
                    host_parts.probes.hooks = .{ .phase_trace = true };
                    host_parts.probes.observation = observation;
                    var replies = testing_parts.startReplies(&host, &execution_state);
                    var result = initial;
                    switch (result) {
                        .accepted => |*value| value.replayed = replayed,
                        .rejected => |*value| value.replayed = replayed,
                        else => {},
                    }
                    const accepted = result == .accepted;
                    var probe: Probe = .{ .observation = &observation, .accepted = accepted };
                    var reply: Reply = undefined;
                    reply.init(std.testing.io, probe.allocator(), null);
                    defer reply.deinit();
                    const key = try protocol.Bounded(protocol.max_key_bytes).from("control-domain");
                    const timing = ControlTiming.init(host.probes, host.io, key, @tagName(kind), 1);
                    try Replies.answerControl(&replies, &reply, if (drop) .after_commit else .none, kind, MutationWitness.subject(kind), result, timing, key.slice());
                    try std.testing.expectEqual(@as(u64, if (accepted) 2 else 0), observation.shared.state.load(.acquire));
                    try std.testing.expect(probe.ordered);
                    const dropped = drop and result != .infrastructure_failure and result != .session_damaged;
                    try std.testing.expectEqual(dropped, reply.body == .none);
                    try std.testing.expectEqual(!dropped, reply.timing != null);
                    const sent = try server_reply.sentWire(std.testing.io, std.testing.allocator, &reply);
                    defer std.testing.allocator.free(sent);
                    try std.testing.expectEqual(dropped, sent.len == 0);
                    if (result == .session_damaged) try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(sent), "\"SessionDamaged\"") != null);
                    try std.testing.expectEqual(!dropped, probe.allocations != 0);
                    try std.testing.expectEqual(result != .infrastructure_failure, host.lifecycle.launchAllowed());
                    var bytes: [TestObservation.record_bytes]u8 = undefined;
                    const count = native.read(descriptors[0], &bytes, bytes.len);
                    if (accepted) {
                        try std.testing.expect(count > 0);
                        try std.testing.expect(std.mem.indexOf(u8, bytes[0..@intCast(count)], "control_accepted") != null);
                        try std.testing.expect(std.mem.indexOf(u8, bytes[0..@intCast(count)], key.slice()) != null);
                    } else try std.testing.expect(count < 0 and std.posix.errno(count) == .AGAIN);
                }
            }
        }
    }
    const expected: std.EnumSet(command_spec.CommandKind) = .initMany(&.{
        .session_stop, .session_archive,   .model_interruption, .permission_decision,
        .session_pin,  .action_background, .action_stop,        .session_retry,
    });
    try std.testing.expectEqual(expected, covered);
}

test "SH-61 Host submits a sealed ordered input through Message admission and saves its skill once" {
    try orderedMessage(&.{ .engine = .sqlite });
}

test "store.mysql SH-61 Host submits a sealed ordered input through Message admission and saves its skill once" {
    try onMysql(orderedMessage);
}

fn orderedMessage(case: *const store_module.testing.Case) !void {
    const Capture = @import("InputCapture.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try tmp.dir.createDirPath(std.testing.io, ".agents/skills/demo");
    const file = ".agents/skills/demo/SKILL.md";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "---\nname: demo\ndescription: First\n---\nbody\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = "initial" });
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host: Fixture = .{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    var replies = testing_parts.startReplies(&host, &execution_state);
    const bundled = @import("build_options").bundled_tools;
    const Probe = struct {
        threadlocal var accessed: bool = false;

        fn realPath(context: ?*anyopaque, dir: std.Io.Dir, path: []const u8, out: []u8) std.Io.Dir.RealPathFileError!usize {
            accessed = true;
            return std.testing.io.vtable.dirRealPathFile(context, dir, path, out);
        }

        fn openDir(context: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            accessed = true;
            return std.testing.io.vtable.dirOpenDir(context, dir, path, options);
        }

        fn stat(context: ?*anyopaque, opened: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            accessed = true;
            return std.testing.io.vtable.fileStat(context, opened);
        }
    };
    Probe.accessed = false;
    var vtable = std.testing.io.vtable.*;
    vtable.dirRealPathFile = Probe.realPath;
    vtable.dirOpenDir = Probe.openDir;
    vtable.fileStat = Probe.stat;
    replies.io.vtable = &vtable;
    var suggestions = try replies.readSkillSuggestions(std.testing.allocator, .{ .workspace = root }, "");
    defer suggestions.deinit(std.testing.allocator);
    const expected: u64 = @intFromBool(bundled);
    try std.testing.expectEqual(expected, suggestions.total);
    var configure = try store_module.testingCompleteConfiguration("parts-host-config", "", root, "model-a");
    configure.configuration.tools = try .of(&.{});
    const session, const configured = try configureForTest(&replies, &configure);
    try std.testing.expect(configured.result == .accepted);
    var used: std.atomic.Value(u64) = .init(0);
    const spool = try tmp.dir.createFile(std.testing.io, "parts-spool", .{ .read = true });
    const index = try tmp.dir.createFile(std.testing.io, "parts-index", .{ .read = true });
    var capture: Capture = undefined;
    capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 100000 });
    defer capture.close();
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    const before = "before /demo";
    for ([_][]const u8{ before, jpeg, "after" }, 0..) |bytes, ordinal| {
        try capture.begin(if (ordinal == 1) .{ .image = .{ .assertion = .jpeg } } else .text, bytes.len);
        var offset: usize = 0;
        while (offset < bytes.len) {
            var allowance = bytes.len - offset;
            offset += try capture.append(bytes[offset..], &allowance, false);
        }
        try capture.end();
    }
    const loan = try capture.seal();
    var request: wire_request.Request = .{ .message = .{ .session = session } };
    try request.message.key.set("parts-host-message");
    try request.message.store.set(root);
    const Manifest = @import("input_parts.zig").Manifest;
    var manifest: Manifest.Encoder = .{};
    var entry: [Manifest.max_entry_bytes]u8 = undefined;
    var cursor = loan.cursor();
    while (try cursor.next()) |part| {
        _ = try manifest.append(&.{ .length = part.range.length, .digest = part.range.digest, .kind = part.kind }, &entry);
    }
    const identity = (try manifest.finish()).parts;
    const target: mutation_answer.Target = .{ .message = .{ .form = .parts, .bytes = identity.length, .digest = identity.digest } };
    _, const accepted = try testing_parts.mutation(&replies, &request, loan, target);
    try std.testing.expect(accepted.result == .accepted);
    const content = accepted.input.?.accepted;
    try std.testing.expect(content == .parts);
    try std.testing.expectEqualSlices(u8, &loan.digest, &content.parts.identity.digest);
    try std.testing.expectEqualDeep(@import("content_value.zig").Owner{ .message = accepted.result.accepted.message.admission }, content.parts.owner);
    var observed: store_module.Observed = undefined;
    try storage.observeCommand(request.message.key.slice(), null, &observed);
    try std.testing.expectEqualDeep(@import("content_value.zig").Available{ .value = content }, observed.full.observation.kind.message.?.content);
    const text = "first /demo";
    const digest = protocol.contentDigest(text);
    var create: wire_request.Request = .{ .message = .{
        .configuration = configure.configuration,
        .text = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = digest },
    } };
    try create.message.key.set("parts-host-create");
    try create.message.store.set(root);
    const captures = "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='agents_md'";
    for ([_]bool{ false, true }) |replayed| {
        const created, const answer = try testing_parts.mutation(&replies, &create, null, .{ .message = .{ .bytes = text.len, .digest = digest, .creates_session = true } });
        try std.testing.expect(answer.result == .accepted);
        try std.testing.expectEqual(replayed, answer.replayed);
        try std.testing.expectEqual(0, try store_module.testing.queryU64(&storage, captures, .{created.slice()}));
    }
    try tmp.dir.deleteFile(std.testing.io, file);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = "edited" });
    _, const configure_replay = try configureForTest(&replies, &configure);
    try std.testing.expect(configure_replay.replayed);
    _, const replay = try testing_parts.mutation(&replies, &request, loan, target);
    try std.testing.expect(replay.replayed);
    try std.testing.expectEqual(accepted.result.accepted.message.admission, replay.result.accepted.message.admission);
    try std.testing.expectEqual(expected, try store_module.testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND name='demo'", .{session.slice()}));
    try std.testing.expectEqual(0, try store_module.testing.queryU64(&storage, captures, .{session.slice()}));
    var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
    try reload.key.set("parts-host-reload");
    for ([_]bool{ false, true }) |replayed| {
        _, const answer = try configureForTest(&replies, &reload);
        try std.testing.expectEqual(replayed, answer.replayed);
        if (!bundled) {
            try std.testing.expectEqualStrings("skills_unavailable", answer.result.rejected.slice());
            continue;
        }
        try std.testing.expectEqual(protocol.SkillsReloadStatus.reloaded, answer.result.accepted.configure.skills.?);
        try std.testing.expectEqual(0, try store_module.testing.queryU64(&storage, captures, .{session.slice()}));
    }
    if (bundled) {
        try store_module.testing.captureAgentsMd(&storage, session.slice(), root, "previously saved guidance");
        try reload.key.set("parts-host-reload-history");
        for ([_]bool{ false, true }) |replayed| {
            _, const answer = try configureForTest(&replies, &reload);
            try std.testing.expectEqual(replayed, answer.replayed);
            try std.testing.expectEqual(protocol.SkillsReloadStatus.unchanged, answer.result.accepted.configure.skills.?);
            try std.testing.expectEqual(2, try store_module.testing.queryU64(&storage, captures, .{session.slice()}));
        }
    }
    try std.testing.expectEqual(bundled, Probe.accessed);
}

pub const MutationWitness = struct {
    pub const reply = @import("protocol_reply.zig");
    pub const session = "k7m2qx";
    pub const content: store_module.ContentReference = .{ .length = 9, .digest = .{ 0xc8, 0x84, 0x92, 0x9e, 0xdd, 0xc9, 0x45, 0x02, 0xb8, 0x37, 0x7e, 0x33, 0x3d, 0xcd, 0x72, 0x80, 0x64, 0xdc, 0xb2, 0xc4, 0x57, 0xe1, 0x0c, 0x4a, 0x3c, 0xc9, 0x82, 0xde, 0xde, 0xfd, 0xcb, 0xcd } };
    pub const Hash = std.crypto.hash.sha2.Sha256;
    pub const frozen_wire_version = "20";

    pub fn named() protocol.Bounded(protocol.max_session_bytes) {
        var value: protocol.Bounded(protocol.max_session_bytes) = .{};
        value.set(session) catch unreachable;
        return value;
    }

    pub fn subject(comptime kind: command_spec.CommandKind) @typeInfo(@TypeOf(host_reply.renderMutationReply(kind))).@"fn".param_types[1].? {
        return switch (kind) {
            .model_interruption => .{ .session = named(), .turn_id = 3, .operation_id = 11 },
            .permission_decision => .{ .session = named(), .action_id = 7, .decision = .deny },
            .action_background, .action_stop => .{ .session = named(), .action_id = 7 },
            else => session,
        };
    }

    pub fn target(comptime kind: command_spec.CommandKind, wrong: bool) reply.MutationTarget {
        return switch (kind) {
            .configure => if (wrong) .session_stop else .configure,
            .message => .{ .message = .{ .bytes = content.length + @intFromBool(wrong), .digest = content.digest } },
            .session_stop => if (wrong) .configure else .session_stop,
            .session_archive => .{ .session_archive = .{ .archived = !wrong } },
            .session_pin => .{ .session_pin = .{ .pinned = wrong } },
            .session_retry => .{ .session_retry = .{ .retry_offer = if (wrong) 18 else 17 } },
            .model_interruption => .{ .model_interruption = .{ .turn = 3, .operation = if (wrong) 12 else 11 } },
            .permission_decision => .{ .permission_decision = .{ .action = 7, .decision = if (wrong) .allow_once else .deny } },
            .action_background => .{ .action_background = if (wrong) 8 else 7 },
            .action_stop => .{ .action_stop = if (wrong) 8 else 7 },
        };
    }

    pub fn accepted(comptime kind: command_spec.CommandKind) @typeInfo(@TypeOf(host_reply.renderMutationReply(kind))).@"fn".param_types[2].? {
        return .{ .accepted = switch (kind) {
            .configure => .{ .replayed = false, .revision = 13, .created = false, .session = named() },
            .message => .{ .replayed = false, .admission_id = 17, .content = .{ .text = content }, .session = named() },
            .session_stop => .{ .replayed = false, .selection = .{ .selected_turn_id = 19, .admission_cutoff = 23 }, .completion = .pending },
            .session_archive => .{ .replayed = false, .archived = true, .completion = .pending },
            .session_pin => .{ .replayed = false, .pinned = false },
            .session_retry => .{ .replayed = false, .retry_offer = 17 },
            .model_interruption, .permission_decision => .{ .replayed = false },
            .action_background => .{ .replayed = false, .action_id = 7, .selection = .{ .kind = .background, .position = 29 } },
            .action_stop => .{ .replayed = false, .action_id = 7, .resolution = 29 },
        } };
    }

    pub fn requireFields(comptime T: type, comptime expected: []const []const u8) void {
        const actual_fields = @typeInfo(T).@"struct".field_names;
        if (actual_fields.len != expected.len) @compileError("Mutation witness field inventory changed: " ++ @typeName(T));
        for (actual_fields, expected) |field, name| {
            if (!std.mem.eql(u8, field, name)) @compileError("Mutation witness field inventory changed: " ++ @typeName(T));
        }
    }

    pub fn hashResponse(hash: *Hash, body: []const u8) !void {
        const current = "{\"version\":\"" ++ protocol.wire_version ++ "\",";
        try std.testing.expect(std.mem.startsWith(u8, body, current));
        hash.update("{\"version\":\"" ++ frozen_wire_version ++ "\",");
        hash.update(body[current.len..]);
    }

    pub fn observe(hash: *Hash, body: []const u8, status: u16, supplied_session: []const u8, binding: reply.MutationTarget) !void {
        const decoded = reply.decodeMutationReply(.{ .status = status, .body = body }, supplied_session, binding);
        if (decoded.answer) |answer| {
            hash.update(@tagName(answer.result));
            hash.update(&.{@intFromBool(answer.replayed)});
            switch (answer.result) {
                .accepted => |value| {
                    const OldConfigure = union(enum) { configure: struct { revision: u64, created: bool, skills: ?@import("mutation_answer.zig").SkillsReloadStatus } };
                    const OldMessage = union(enum) { message: struct { admission: u64 } };
                    const bytes = switch (value) {
                        .configure => |item| blk: {
                            comptime requireFields(@TypeOf(item), &.{ "revision", "created", "skills", "configuration", "choice" });
                            try std.testing.expectEqual(null, item.choice);
                            break :blk try std.json.Stringify.valueAlloc(std.testing.allocator, OldConfigure{ .configure = .{ .revision = item.revision, .created = item.created, .skills = item.skills } }, .{});
                        },
                        .message => |item| blk: {
                            comptime requireFields(@TypeOf(item), &.{ "admission", "configuration" });
                            break :blk try std.json.Stringify.valueAlloc(std.testing.allocator, OldMessage{ .message = .{ .admission = item.admission } }, .{});
                        },
                        else => try std.json.Stringify.valueAlloc(std.testing.allocator, value, .{}),
                    };
                    defer std.testing.allocator.free(bytes);
                    hash.update(bytes);
                    const configuration = switch (value) {
                        .configure => |item| item.configuration,
                        .message => |item| item.configuration,
                        else => null,
                    };
                    if (configuration) |item| {
                        comptime requireFields(@TypeOf(item), &.{ "connection", "model", "reasoning_effort", "workspace", "tools", "loaded_tools", "permission_mode", "compaction_trigger" });
                        const receipt = try std.json.Stringify.valueAlloc(std.testing.allocator, .{
                            .connection = item.connection.slice(),
                            .model = item.model.slice(),
                            .reasoning_effort = item.reasoning_effort,
                            .workspace = item.workspace.slice(),
                            .tools = item.tools.slice(),
                            .loaded_tools = item.loaded_tools.slice(),
                            .permission_mode = item.permission_mode,
                            .compaction_trigger = item.compaction_trigger,
                        }, .{});
                        defer std.testing.allocator.free(receipt);
                        hash.update(receipt);
                    }
                },
                .rejected => |code| hash.update(code.slice()),
                .conflict => {},
            }
            const receipt: ?@import("mutation_answer.zig").ContentReference = if (answer.input) |value| switch (value) {
                .accepted => |accepted_input| blk: {
                    try std.testing.expect(accepted_input == .text);
                    break :blk .{ .bytes = accepted_input.text.length, .digest = accepted_input.text.digest };
                },
                .rejected => |rejected_input| blk: {
                    try std.testing.expectEqual(.text, rejected_input.form);
                    break :blk rejected_input.content;
                },
            } else null;
            const input = try std.json.Stringify.valueAlloc(std.testing.allocator, receipt, .{});
            defer std.testing.allocator.free(input);
            hash.update(input);
        } else |err| hash.update(@errorName(err));
        hash.update("\x00");
        hash.update(decoded.context.session.slice());
        hash.update("\x00");
        if (decoded.diagnostic) |diagnostic| {
            hash.update(diagnostic.type.slice());
            hash.update(diagnostic.code.slice());
        }
        hash.update("\x00");
    }

    pub const Field = struct { path: []const []const u8, value: []const u8 };
    pub const fields = [_]Field{
        .{ .path = &.{"version"}, .value = "\"" ++ protocol.wire_version ++ "\"" },
        .{ .path = &.{"type"}, .value = "\"session_pin_reply\"" },
        .{ .path = &.{"code"}, .value = "\"canonical_store_failure\"" },
        .{ .path = &.{"answer"}, .value = "{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\"}" },
        .{ .path = &.{"input"}, .value = "{\"type\":\"text\",\"bytes\":\"9\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}" },
        .{ .path = &.{"queue"}, .value = "{\"status\":\"queued\",\"admission\":\"17\"}" },
        .{ .path = &.{"execution"}, .value = "{\"status\":\"queued\"}" },
        .{ .path = &.{"completion"}, .value = "{\"status\":\"pending\"}" },
        .{ .path = &.{ "answer", "status" }, .value = "\"accepted\"" },
        .{ .path = &.{ "answer", "replayed" }, .value = "true" },
        .{ .path = &.{ "answer", "session" }, .value = "\"k7m2qx\"" },
        .{ .path = &.{ "answer", "code" }, .value = "\"unknown_session\"" },
        .{ .path = &.{ "answer", "message" }, .value = "\"detail\"" },
        .{ .path = &.{ "answer", "revision" }, .value = "\"13\"" },
        .{ .path = &.{ "answer", "created" }, .value = "false" },
        .{ .path = &.{ "answer", "skills" }, .value = "\"unchanged\"" },
        .{ .path = &.{ "answer", "admission" }, .value = "\"17\"" },
        .{ .path = &.{ "answer", "archived" }, .value = "true" },
        .{ .path = &.{ "answer", "pinned" }, .value = "false" },
        .{ .path = &.{ "answer", "action" }, .value = "\"7\"" },
        .{ .path = &.{ "answer", "decision" }, .value = "\"deny\"" },
        .{ .path = &.{ "answer", "selection" }, .value = "{\"turn\":\"19\",\"admission_cutoff\":\"23\"}" },
        .{ .path = &.{ "answer", "action_selection" }, .value = "{\"kind\":\"background\",\"position\":\"29\"}" },
        .{ .path = &.{ "answer", "target" }, .value = "{\"session\":\"k7m2qx\",\"turn\":\"3\",\"operation\":\"11\"}" },
        .{ .path = &.{ "input", "type" }, .value = "\"text\"" },
        .{ .path = &.{ "input", "bytes" }, .value = "\"9\"" },
        .{ .path = &.{ "input", "sha256" }, .value = "\"0000000000000000000000000000000000000000000000000000000000000000\"" },
        .{ .path = &.{ "queue", "status" }, .value = "\"queued\"" },
        .{ .path = &.{ "queue", "admission" }, .value = "\"17\"" },
        .{ .path = &.{ "execution", "status" }, .value = "\"unavailable\"" },
        .{ .path = &.{ "execution", "reason" }, .value = "\"direct_reply_does_not_wait_for_model_processing\"" },
        .{ .path = &.{ "completion", "status" }, .value = "\"completed\"" },
        .{ .path = &.{ "answer", "selection", "turn" }, .value = "null" },
        .{ .path = &.{ "answer", "selection", "admission_cutoff" }, .value = "\"23\"" },
        .{ .path = &.{ "answer", "target", "session" }, .value = "\"k7m2qx\"" },
        .{ .path = &.{ "answer", "target", "turn" }, .value = "\"3\"" },
        .{ .path = &.{ "answer", "target", "operation" }, .value = "\"11\"" },
        .{ .path = &.{ "answer", "action_selection", "kind" }, .value = "\"final\"" },
        .{ .path = &.{ "answer", "action_selection", "position" }, .value = "\"29\"" },
    };
};

test "a request naming another Host instance is refused host_instance_changed before its route runs" {
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = undefined, .instance = @splat(0x7e) };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    var replies = testing_parts.startReplies(&host, &execution_state);
    var request: wire_request.Request = .{ .host_info = .{} };
    var retained: ?named_scratch.Owner = null;
    var reply: Reply = undefined;
    reply.init(host.io, std.testing.allocator, null);
    defer reply.deinit();
    try replies.prepare(&reply, .{ .socket = -1, .drop = .none, .instance = @splat(0x01), .needs_instance = false, .number = 1, .accepted_at_ns = 0, .request = &request, .environment = null, .parts = null, .retained_scratch = &retained });
    const wire = try server_reply.sentWire(host.io, std.testing.allocator, &reply);
    defer std.testing.allocator.free(wire);
    try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 409 "));
    try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(wire), "host_instance_changed") != null);
}

test "SH-123 report scratch is sealed whole or discarded whole within the shared budget and a cleanup failure answers once with a fence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    lease.store_dir = tmp.dir;
    const command = try store_module.testingCompleteConfiguration("export-config", "", root, "model-a");
    const configured = try storage.configure(&command, .{});
    const session = configured.accepted.session.slice();
    try store_module.testingSubmitMessage(&storage, &tmp, "export-input", "export-message", session, "hello");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var dir = try failed_responses.open(host.io, tmp.dir);
    defer dir.close(host.io);
    const raw = "response\x00body";
    const source = try tmp.dir.createFile(host.io, "capture", .{ .read = true });
    defer source.close(host.io);
    try source.writeStreamingAll(host.io, raw);
    _ = try failed_responses.retain(host.io, dir, .{}, .{ .file = source, .length = raw.len, .transfer = .complete }, .{ .binding = binding, .code = "provider_http_400" });
    var inspect: protocol.InspectSession = .{};
    try inspect.session.set("k7m2qx");
    const Row = struct {
        budget: u64,
        part: ?protocol.FailedResponsePart = null,
        missing: bool = false,
        fence_store: bool = false,
        refusal: ?[]const u8 = null,
        armed_unlink: bool = false,
        heap_fails: bool = false,
        status: u16,
        carries: ?[]const u8 = null,
        fenced: bool = false,
    };
    const exhausted = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"observation_error\",\"code\":\"ReportScratchExhausted\"}";
    const rows = [_]Row{
        .{ .budget = 9000, .status = 200, .carries = "session_not_found" },
        .{ .budget = 1, .status = 507, .refusal = exhausted },
        .{ .budget = 1, .part = .body, .status = 507, .refusal = exhausted },
        .{ .budget = 1, .part = .metadata, .status = 507, .refusal = exhausted },
        .{ .budget = 1, .part = .body, .missing = true, .status = 409, .refusal = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"failed_response_unavailable\",\"code\":\"ContentNotFound\"}" },
        .{ .budget = 9000, .part = .body, .status = 200, .carries = raw },
        .{ .budget = 9000, .part = .metadata, .status = 200, .carries = "provider_http_400" },
        .{ .budget = 9000, .heap_fails = true, .status = 500 },
        .{ .budget = 9000, .armed_unlink = true, .status = 500, .fenced = true },
        .{ .budget = 9000, .part = .metadata, .armed_unlink = true, .status = 500, .fenced = true, .refusal = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"observation_error\",\"code\":\"report_scratch_cleanup_failed\"}" },
        .{ .budget = 1, .part = .body, .fence_store = true, .status = 500, .fenced = true, .refusal = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"canonical_store_failure\"}" },
    };
    for (rows, 1..) |row, number| {
        if (row.fence_store) {
            const failed = try store_module.testingCompleteConfiguration("export-fence", "", root, "model-a");
            try std.testing.expect(try storage.configure(&failed, .{ .before_commit = true }) == .infrastructure_failure);
            try std.testing.expect(storage.isFenced());
        }
        var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = row.budget }, &.{});
        host.retention = &retention;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        host.allocator = if (row.heap_fails) failing.allocator() else std.testing.allocator;
        defer host.allocator = std.testing.allocator;
        host_parts.attach(&host, &lease);
        var replies = testing_parts.repliesOf(&host, &execution_state);
        var request: wire_request.Request = .{ .inspect_session = inspect };
        if (row.part) |part| {
            try request.inspect_session.session.set(session);
            request.inspect_session.failed_response = .{ .part = part, .operation = binding.operation_id, .attempt = if (row.missing) binding.attempt_ordinal + 1 else binding.attempt_ordinal };
        }
        var retained: ?named_scratch.Owner = null;
        {
            var reply: Reply = undefined;
            reply.init(host.io, std.testing.allocator, null);
            defer reply.deinit();
            if (row.armed_unlink) host.probes.arm(.report_unlink);
            try replies.prepare(&reply, .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = number, .accepted_at_ns = 0, .request = &request, .environment = null, .parts = null, .retained_scratch = &retained });
            try std.testing.expectEqual(row.carries != null, host.scratch_used.load(.acquire) != 0);
            const wire = try server_reply.sentWire(host.io, std.testing.allocator, &reply);
            defer std.testing.allocator.free(wire);
            var status_line: [32]u8 = undefined;
            try std.testing.expect(std.mem.startsWith(u8, wire, try std.fmt.bufPrint(&status_line, "HTTP/1.1 {d} ", .{row.status})));
            if (row.refusal) |expected| try std.testing.expectEqualStrings(expected, server_reply.bodyOf(wire));
            if (row.carries) |text| try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(wire), text) != null);
        }
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(row.fenced, !host.lifecycle.launchAllowed());
    }
}

test "an app claims a call only on its open line, a retried claim answers the same call, and only the holding handle settles it" {
    try exerciseAppReplies(&.{ .engine = .sqlite });
}

test "an app claim on MySQL checks the Line on both sides of commit and lets only the holding handle settle the call" {
    try onMysql(exerciseAppReplies);
}

fn exerciseAppReplies(case: *const store_module.testing.Case) !void {
    try exerciseAppReply(.success, case);
    try exerciseAppReply(.failure, case);
    try exerciseAppReply(.expired, case);
    try exerciseAppReply(.reoffered_failure, case);
}

fn exerciseAppReply(scenario: enum { success, failure, reoffered_failure, expired }, case: *const store_module.testing.Case) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreLanes(case, &storage, &tmp, io);
    defer storage.close() catch unreachable;
    var command = try store_module.testingCompleteConfiguration("app-claim-config", "", root, "model-a");
    command.configuration.tools = .{};
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const tools = if (scenario == .reoffered_failure) "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":1}]" else "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";
    command.configuration.app_tools = .{ .state = .value, .borrowed = tools.ptr, .length = tools.len, .digest = protocol.contentDigest(tools) };
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session.slice();
    try store_module.testingSubmitMessage(&storage, &tmp, "app-claim-input", "app-claim-message", session, "ask the app");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "app-claim-calls", &.{
        .{ .item_id = "app-item", .name = "ask", .encoded_call_id = "app-call", .decoded_call_id = "app-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });

    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    var replies = testing_parts.startReplies(&host, &execution_state);
    var open_lines: line_intake.OpenLines = try .init(std.testing.allocator, 1);
    defer open_lines.deinit(std.testing.allocator);
    replies.open_lines = &open_lines;

    const Exchange = struct {
        const Close = struct { lines: *line_intake.OpenLines, when: enum { queued, committed } };

        fn check(r: *Replies, request: *wire_request.Request, close: ?Close, comptime status: u16, body: []const u8) !void {
            var driver: testing_parts.ClientDriver = undefined;
            try driver.init(r);
            defer driver.deinit();
            var retained: ?named_scratch.Owner = null;
            var reply: Reply = undefined;
            reply.init(std.testing.io, std.testing.allocator, null);
            defer reply.deinit();
            const prepared: Prepared = .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 1, .accepted_at_ns = 0, .request = request, .environment = null, .parts = null, .retained_scratch = &retained };
            if (close) |cut| {
                const generation = r.store.commitGeneration();
                var client = driver.newClient();
                defer client.deinit();
                try client.prepare(r, &reply, prepared);
                try std.testing.expect(client.pending() and !client.ready());
                if (cut.when == .queued) cut.lines.closed(0);
                while (client.pending()) {
                    try driver.settle();
                    try std.testing.expect(client.ready() and reply.body == .none);
                    if (cut.when == .committed and r.store.commitGeneration() != generation and cut.lines.contains(request.app_call_claim.line)) cut.lines.closed(0);
                    try client.prepare(r, &reply, prepared);
                }
            } else try driver.prepare(&reply, prepared);
            const wire = try server_reply.sentWire(std.testing.io, std.testing.allocator, &reply);
            defer std.testing.allocator.free(wire);
            try std.testing.expect(std.mem.startsWith(u8, wire, std.fmt.comptimePrint("HTTP/1.1 {d} ", .{status})));
            try std.testing.expectEqualStrings(body, server_reply.bodyOf(wire));
        }
    };

    const answered_id = try store_module.testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
    const line_closed = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"line_closed\"}";
    const no_call = "{\"call\":null}";
    var request: wire_request.Request = .{ .app_call_claim = .{ .claim = 1, .served_len = 1 } };
    const claim = &request.app_call_claim;
    try claim.store.set(root);
    try claim.lane.set(session);
    claim.served[0] = .of(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" });
    if (scenario == .reoffered_failure) {
        claim.served[0] = .of(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}", .app = .{ .replay = .safe, .restart_limit = 1 } });
        const offered = "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL AND attempt_ordinal=0 AND sender_handle IS NULL AND app_restarts_left=?2";
        claim.line = 3;
        open_lines.opened(0, 3);
        try Exchange.check(&replies, &request, .{ .lines = &open_lines, .when = .queued }, 200, no_call);
        try std.testing.expectEqual(1, try store_module.testing.queryU64(&storage, offered, .{ answered_id, @as(u64, 1) }));
        claim.line = 4;
        open_lines.opened(0, 4);
        try Exchange.check(&replies, &request, .{ .lines = &open_lines, .when = .committed }, 409, line_closed);
        try std.testing.expectEqual(1, try store_module.testing.queryU64(&storage, offered, .{ answered_id, @as(u64, 0) }));
    }
    open_lines.opened(0, 5);
    claim.line = 6;
    try Exchange.check(&replies, &request, null, 409, line_closed);
    claim.line = 5;
    const handle = storage.appClaimant(5).handle(1);
    var buffer: [256]u8 = undefined;
    const claimed = try std.fmt.bufPrint(&buffer, "{{\"call\":{{\"handle\":\"{s}\",\"session\":\"{s}\",\"action\":\"{d}\",\"name\":\"ask\"}}}}", .{ &handle, session, answered_id });
    for (0..2) |_| try Exchange.check(&replies, &request, null, 200, claimed);
    claim.claim = 2;
    try Exchange.check(&replies, &request, null, 200, no_call);
    try std.testing.expectEqual(answered_id, (try storage.heldAppCall(&handle)).?.binding.action_id);

    if (scenario == .expired) try store_module.testing.exec(&storage, "UPDATE action_operation SET app_wait_until=5 WHERE action_id=?1", .{answered_id});
    const answer = "the app's answer";
    const file = try tmp.dir.createFile(io, "app-claim-result", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, answer);
    request = .{ .app_call_result = .{ .outcome = if (scenario == .success) .succeeded else .failed } };
    const result = &request.app_call_result;
    try result.store.set(root);
    result.text = .{ .state = .value, .file = file, .length = answer.len };
    for ([_][]const u8{ &storage.appClaimant(5).handle(2), &handle, &handle }, [_][]const u8{ "false", if (scenario == .expired) "false" else "true", "false" }) |by, settled| {
        try result.handle.set(by);
        try Exchange.check(&replies, &request, null, 200, try std.fmt.bufPrint(&buffer, "{{\"settled\":{s}}}", .{settled}));
    }
    try std.testing.expect((try storage.heldAppCall(&handle)) == null);
    const api = @import("diagnostic_read.zig");
    var diagnostics: api.Request = .{};
    try diagnostics.session.set(session);
    var page: api.Page = undefined;
    try storage.readDiagnostics(&diagnostics, &page);
    const expected: u8 = switch (scenario) {
        .success => 0,
        .failure, .expired => 1,
        .reoffered_failure => 2,
    };
    try std.testing.expectEqual(expected, page.count);
    for (page.rows[0..page.count], 1..) |row, occurrence| {
        try std.testing.expectEqual(answered_id, row.subject.action.id);
        try std.testing.expectEqual(.attempted, row.subject.action.edge);
        try std.testing.expectEqual(occurrence, row.subject.action.occurrence);
        if (occurrence == expected and scenario != .expired) {
            try std.testing.expectEqual(.answered, row.evidence.?.primary.effect);
        } else {
            try std.testing.expectEqual(.possible, row.evidence.?.primary.effect);
        }
    }
}

test "IMP-4 an import item whose parts pass the capture's limits refuses the request, as a live Message's parts do" {
    const io = std.testing.io;
    const png = @import("input_media.zig").png_fixture;
    var data: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&data, png);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var generous = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 8 << 20 }, &.{});
    var starved = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 16 << 10 }, &.{});
    var exhausted = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 1 }, &.{});

    const Door = struct {
        const Item = struct { file: std.Io.File, length: u64 };
        const Opened = struct { session: protocol.Bounded(protocol.max_session_bytes), import_id: u64 };

        fn landed(owner: *Fixture, state: *execution_owner.Execution, retention: *output_retention.Queue, session: []const u8, import_id: u64, ordinal: u64, item: Item) ![]u8 {
            owner.retention = retention;
            var replies = testing_parts.repliesOf(owner, state);
            var request: wire_request.Request = .{ .history_import_item = .{ .import_id = import_id, .ordinal = ordinal, .item = .{ .state = .value, .file = item.file, .length = item.length } } };
            try request.history_import_item.store.set(owner.lease.paths.store_identity.slice());
            try request.history_import_item.session.set(session);
            var retained: ?named_scratch.Owner = null;
            var reply: Reply = undefined;
            reply.init(owner.io, std.testing.allocator, null);
            defer reply.deinit();
            try replies.prepare(&reply, .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 991, .accepted_at_ns = 0, .request = &request, .environment = null, .parts = null, .retained_scratch = &retained });
            return server_reply.sentWire(owner.io, std.testing.allocator, &reply);
        }

        fn opened(owner: *Fixture, state: *execution_owner.Execution, retention: *output_retention.Queue, key: []const u8, id: []const u8, first: Item) !Opened {
            const session = try store_module.testing.configureTestSession(owner.store, key);
            const begun = try owner.store.beginHistoryImport(session.slice(), .{ .system = "pi-durable", .version = "1.6.0", .id = id }, 1, .{});
            const answer: Opened = .{ .session = session, .import_id = begun.begun.import_id };
            const wire = try landed(owner, state, retention, session.slice(), answer.import_id, 0, first);
            defer std.testing.allocator.free(wire);
            try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 "));
            return answer;
        }

        fn written(dir: *std.testing.TmpDir, name: []const u8, line: []const u8) !Item {
            const file = try dir.dir.createFile(std.testing.io, name, .{ .read = true });
            try file.writeStreamingAll(std.testing.io, line);
            return .{ .file = file, .length = line.len };
        }

        fn assistant(allocator: std.mem.Allocator, result_parts: []const u8) ![]const u8 {
            return std.fmt.allocPrint(allocator, "{{\"kind\":\"assistant\",\"dialect\":\"openai_responses\",\"model\":\"model-a\",\"replies\":[{{\"kind\":\"text\",\"text\":\"here\"}},{{\"kind\":\"call\",\"call_id\":\"call-1\",\"name\":\"read_file\",\"arguments\":\"{{}}\",\"result\":{{\"outcome\":\"succeeded\",\"parts\":[{s}]}}}}]}}", .{result_parts});
        }
    };

    const image = try std.fmt.allocPrint(arena, "{{\"kind\":\"image\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}", .{&data});
    const user = try Door.written(&tmp, "import-user", "{\"kind\":\"user\",\"parts\":[{\"kind\":\"text\",\"text\":\"show me\"}]}");
    const pictured = try Door.written(&tmp, "import-pictured", try Door.assistant(arena, try std.fmt.allocPrint(arena, "{{\"kind\":\"text\",\"text\":\"look\"}},{s}", .{image})));
    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.writeAll(image);
    for (0..@import("input_parts.zig").max_parts) |_| try many.writer.writeAll(",{\"kind\":\"text\",\"text\":\"x\"}");
    const past = try Door.written(&tmp, "import-past", try Door.assistant(arena, many.written()));
    const bulk: []const u8 = &@as([64 << 10]u8, @splat('x'));
    const bulky = try Door.written(&tmp, "import-bulky", try Door.assistant(arena, try std.fmt.allocPrint(arena, "{{\"kind\":\"text\",\"text\":\"{s}\"}},{s}", .{ bulk, image })));

    const within = try Door.opened(&host, &execution_state, &generous, "import-capture", "maps/conversation-1", user);
    {
        const wire = try Door.landed(&host, &execution_state, &generous, within.session.slice(), within.import_id, 1, pictured);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 "));
    }

    const counted = try Door.opened(&host, &execution_state, &generous, "import-count", "maps/conversation-2", user);
    try std.testing.expectError(error.TooManyInputParts, Door.landed(&host, &execution_state, &generous, counted.session.slice(), counted.import_id, 1, past));

    const spooled = try Door.opened(&host, &execution_state, &starved, "import-budget", "maps/conversation-3", user);
    try std.testing.expectError(error.ScratchCapacityExhausted, Door.landed(&host, &execution_state, &starved, spooled.session.slice(), spooled.import_id, 1, bulky));

    const framing = try Door.opened(&host, &execution_state, &generous, "import-framing", "maps/conversation-4", user);
    try std.testing.expectError(error.ScratchCapacityExhausted, Door.landed(&host, &execution_state, &exhausted, framing.session.slice(), framing.import_id, 1, pictured));

    try std.testing.expect(!storage.isFenced());
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
}

test "MCP management refuses a Host without a manager" {
    const io = std.testing.io;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined, .instance = @splat(0x7e) };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    var replies = testing_parts.repliesOf(&host, &execution_state);
    var reply: Reply = undefined;
    reply.init(io, std.testing.allocator, null);
    defer reply.deinit();
    try replies.replyMcpManage(&reply, "{\"operation\":\"list\"}");
    const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
    defer std.testing.allocator.free(wire);
    try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 503 "));
    try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(wire), "\"code\":\"mcp_unavailable\"") != null);
}

test "a serving Host answers a Session list since the current token as not modified" {
    try UnchangedList.run(&.{ .engine = .sqlite });
}

test "a serving Host on MySQL answers a Session list since the current token as not modified" {
    try onMysql(UnchangedList.run);
}

const UnchangedList = struct {
    fn run(case: *const store_module.testing.Case) !void {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStore(case, &storage, &tmp, io);
        defer storage.close() catch unreachable;
        var lease: platform.StoreLease = undefined;
        lease.paths = .{};
        try lease.paths.store_identity.set(root);
        try lease.paths.scratch.set(root);
        var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage, .instance = @splat(0x7e) };
        var host_parts: TestParts = undefined;
        var retention = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 1 << 20 }, &.{});
        host.retention = &retention;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        var replies = testing_parts.repliesOf(&host, &execution_state);
        replies.serveStore();
        var request: wire_request.Request = .{ .list_sessions = .{ .since = .{ .instance = storage.instance, .generation = storage.commitGeneration() } } };
        var reply: Reply = undefined;
        reply.init(io, std.testing.allocator, null);
        defer reply.deinit();
        try replies.replyListSessions(&reply, &request.list_sessions, 1);
        const wire = try server_reply.sentWire(io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.indexOf(u8, server_reply.bodyOf(wire), "\"delta\":\"not_modified\"") != null);
    }
};

test "a serving Host answers a command observation after a sibling's commit without reading it" {
    try SiblingCommit.run(&.{ .engine = .sqlite });
}

test "a serving Host on MySQL answers a command observation after a sibling's commit without reading it" {
    try onMysql(SiblingCommit.run);
}

const SiblingCommit = struct {
    fn run(case: *const store_module.testing.Case) !void {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStore(case, &storage, &tmp, io);
        defer storage.close() catch unreachable;
        var configure = try store_module.testingCompleteConfiguration("tier-create", "", root, "model-a");
        try std.testing.expect(try storage.configure(&configure, .{}) == .accepted);
        var observed: store_module.Observed = undefined;
        try storage.observeCommand("tier-create", null, &observed);
        const first = observed.full.token.?;
        try configure.key.set("tier-sibling");
        try std.testing.expect(try storage.configure(&configure, .{}) == .accepted);
        try storage.settle();
        var wake = try @import("DispatchWake.zig").init();
        defer wake.deinit();
        var unit: store_module.LaneUnit = .{ .lane = storage.testingLane() };
        unit.attach(wake.sender());
        defer {
            unit.stop();
            unit.detach();
        }
        var done: std.atomic.Value(bool) = .init(false);
        var failed: ?anyerror = null;
        const reader = try std.Thread.spawn(.{}, observe, .{ &storage, first, &observed, &failed, &done });
        var reads: usize = 0;
        while (!done.load(.acquire)) {
            if (!unit.receive(false)) {
                try std.Thread.yield();
                continue;
            }
            reads += 1;
            while (!unit.idle() and !unit.advance()) unit.awaitForTesting();
        }
        reader.join();
        if (failed) |err| return err;
        try std.testing.expectEqual(@as(usize, 0), reads);
        try std.testing.expect(observed.not_modified.generation > first.generation);
    }

    fn observe(storage: *store_module.Store, since: @import("change_ring.zig").SessionToken, out: *store_module.Observed, failed: *?anyerror, done: *std.atomic.Value(bool)) void {
        storage.observeCommand("tier-create", since, out) catch |err| {
            failed.* = err;
        };
        done.store(true, .release);
    }
};

test "a serving Host saves the refusal of a command whose Session reference names nothing" {
    try MissingSession.run(&.{ .engine = .sqlite });
}

test "a serving Host on MySQL saves the refusal of a command whose Session reference names nothing" {
    try onMysql(MissingSession.run);
}

const MissingSession = struct {
    fn run(case: *const store_module.testing.Case) !void {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStore(case, &storage, &tmp, io);
        defer storage.close() catch unreachable;
        var lease: platform.StoreLease = undefined;
        lease.paths = .{};
        try lease.paths.store_identity.set(root);
        try lease.paths.scratch.set(root);
        var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        var retention = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 8 << 20 }, &.{});
        host.retention = &retention;
        var replies = testing_parts.startReplies(&host, &execution_state);
        var driver: testing_parts.ClientDriver = undefined;
        try driver.init(&replies);
        defer driver.deinit();
        const text = try tmp.dir.createFile(io, "text", .{ .read = true });
        defer text.close(io);
        try text.writeStreamingAll(io, "hello");

        const targets = [_]struct { session: []const u8, code: []const u8 }{
            .{ .session = "bad", .code = "invalid_session_reference" },
            .{ .session = "abcdefg", .code = "invalid_session_reference" },
            .{ .session = "ABCDEF", .code = "invalid_session_reference" },
            .{ .session = "absent", .code = "unknown_session" },
        };
        const kinds = [_]std.meta.Tag(wire_request.Request){ .configure, .message, .session_stop, .session_archive, .session_pin, .session_retry, .model_interruption, .permission_decision };
        var number: usize = 0;
        for (targets) |target| inline for (kinds) |kind| {
            number += 1;
            var request: wire_request.Request = @unionInit(wire_request.Request, @tagName(kind), .{});
            const command = &@field(request, @tagName(kind));
            try command.store.set(root);
            try command.session.set(target.session);
            var key: [32]u8 = undefined;
            try command.key.set(try std.fmt.bufPrint(&key, "names-nothing-{d}", .{number}));
            if (kind == .configure) command.reload_skills = true;
            if (kind == .message) command.text = .{ .state = .value, .file = text, .length = 5, .digest = protocol.contentDigest("hello") };
            for ([_][]const u8{ "\"replayed\":false", "\"replayed\":true" }) |replayed| {
                const body = try send(&driver, &request);
                defer std.testing.allocator.free(body);
                errdefer std.debug.print("{s} {s}: {s}\n", .{ @tagName(kind), target.session, body });
                try std.testing.expect(std.mem.indexOf(u8, body, "\"status\":\"rejected\"") != null);
                if (kind != .model_interruption and kind != .permission_decision) try std.testing.expect(std.mem.indexOf(u8, body, target.code) != null);
                try std.testing.expect(std.mem.indexOf(u8, body, replayed) != null);
            }
        };
        var inspect: wire_request.Request = .{ .inspect_session = .{} };
        try inspect.inspect_session.store.set(root);
        try inspect.inspect_session.session.set("bad");
        const body = try send(&driver, &inspect);
        defer std.testing.allocator.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "multi_lane") == null);
        try std.testing.expect(!storage.isFenced());
    }

    fn send(driver: *testing_parts.ClientDriver, request: *wire_request.Request) ![]u8 {
        var retained: ?named_scratch.Owner = null;
        var reply: Reply = undefined;
        reply.init(std.testing.io, std.testing.allocator, null);
        defer reply.deinit();
        const prepared: Prepared = .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 992, .accepted_at_ns = 0, .request = request, .environment = null, .parts = null, .retained_scratch = &retained };
        try driver.prepare(&reply, prepared);
        const wire = try server_reply.sentWire(std.testing.io, std.testing.allocator, &reply);
        defer std.testing.allocator.free(wire);
        return std.testing.allocator.dupe(u8, server_reply.bodyOf(wire));
    }
};

test "history import inbox resumes user, instructions, recorded calls and head before sealing" {
    const Check = struct {
        fn send(driver: *testing_parts.ClientDriver, request: *wire_request.Request, expected: []const u8) !void {
            var retained: ?named_scratch.Owner = null;
            var reply: Reply = undefined;
            reply.init(std.testing.io, std.testing.allocator, null);
            defer reply.deinit();
            const prepared: Prepared = .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 991, .accepted_at_ns = 0, .request = request, .environment = null, .parts = null, .retained_scratch = &retained };
            try driver.prepare(&reply, prepared);
            try std.testing.expectEqualStrings(expected, reply.body.json);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var storage: store_module.Store = undefined;
    const width = @min(2, store_module.compiled_lanes);
    store_module.testing.openMysql(&storage, &tmp, io, .{ .lanes = width }) catch |err| switch (err) {
        error.MysqlRequired => return error.SkipZigTest,
        else => return err,
    };
    defer storage.close() catch unreachable;
    const session = try store_module.testing.configureTestSessionHomedOn(&storage, width - 1, width, "imported");
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    var retention = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 8 << 20 }, &.{});
    host.retention = &retention;
    var replies = testing_parts.startReplies(&host, &execution_state);
    var driver: testing_parts.ClientDriver = undefined;
    try driver.init(&replies);
    defer driver.deinit();
    var request: wire_request.Request = .{ .history_import_begin = .{ .session = session, .transcript_version = 1 } };
    const begin = &request.history_import_begin;
    try begin.store.set(root);
    try begin.source.system.set("test");
    try begin.source.version.set("1");
    try begin.source.id.set("source");
    try Check.send(&driver, &request, "{\"import_id\":\"1\",\"next_ordinal\":\"0\",\"sealed\":false}");
    const lines = [_][]const u8{
        \\{"kind":"instructions","text":"be brief"}
        ,
        \\{"kind":"user","parts":[{"kind":"text","text":"question"}]}
        ,
        \\{"kind":"assistant","dialect":"openai_responses","model":"model-a","replies":[{"kind":"call","call_id":"c1","name":"read_file","arguments":"{}","result":{"outcome":"succeeded","parts":[{"kind":"text","text":"answer"}]}},{"kind":"call","call_id":"c2","name":"read_file","arguments":"{}","result":{"outcome":"lost","parts":[]}}]}
        ,
        \\{"kind":"assistant","dialect":"openai_responses","model":"model-a","replies":[{"kind":"text","text":"done"}]}
        ,
        \\{"kind":"head","first_kept":4,"summary":"first exchange"}
        ,
    };
    for (lines, 0..) |line, ordinal| {
        const file = try tmp.dir.createFile(io, "item", .{ .read = true });
        defer file.close(io);
        try file.writeStreamingAll(io, line);
        request = .{ .history_import_item = .{ .session = session, .import_id = 1, .ordinal = ordinal, .item = .{ .state = .value, .file = file, .length = line.len } } };
        try request.history_import_item.store.set(root);
        try Check.send(&driver, &request, "{\"landed\":true,\"dropped_reasoning\":\"0\"}");
        try std.testing.expectEqual(0, host.scratch_used.load(.acquire));
    }
    request = .{ .history_import_seal = .{ .import_id = 1, .item_count = 0 } };
    try request.history_import_seal.store.set(root);
    try Check.send(&driver, &request, "{\"sealed\":false,\"landed\":\"5\"}");
    request.history_import_seal.item_count = lines.len;
    try Check.send(&driver, &request, "{\"sealed\":true,\"landed\":\"5\"}");
}

fn onMysql(comptime run: anytype) !void {
    run(&.{ .engine = .mysql }) catch |err| return if (err == error.MysqlRequired) error.SkipZigTest else err;
}

test "an inspection reads what it asks for once and answers from it, and refuses an unusable name first" {
    const failed: protocol.FailedResponseExport = .{ .operation = 1, .attempt = 2, .part = .body };
    for ([_]struct { bool, ?protocol.FailedResponseExport, bool, std.meta.Tag(Client.InspectStep) }{
        .{ true, null, true, .read },
        .{ true, null, false, .answer },
        .{ true, failed, true, .read_failed },
        .{ true, failed, false, .answer_failed },
        .{ false, null, true, .unknown },
        .{ false, failed, true, .unknown },
    }) |case| {
        const valid, const selection, const starting, const expected = case;
        var inspect: protocol.InspectSession = .{ .failed_response = selection };
        try inspect.session.set(if (valid) "000001" else "x");
        try std.testing.expectEqual(expected, std.meta.activeTag(Client.inspectStep(&inspect, starting)));
    }
}
