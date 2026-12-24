const std = @import("std");
const change_ring = @import("change_ring.zig");
const activity_reply = @import("activity_reply.zig");
const os = @import("os");
const socket_os = os.socket;
const pages = @import("os/pages.zig");
const HostDiagnostics = @import("HostDiagnostics.zig");
const HostStartupWait = @import("HostStartupWait.zig");
const TerminalText = @import("TerminalText.zig");
const TestObservation = @import("TestObservation.zig");
const bash = @import("bash.zig");
const environment = @import("environment.zig");
const SessionEnvironments = @import("SessionEnvironments.zig");
const descriptor_capacity = @import("descriptor_capacity.zig");
const product_defaults = @import("product_defaults.zig");
const descriptor_limit = @import("os/descriptor_limit.zig");
const execution = @import("execution.zig");
const execution_turn = @import("execution_turn.zig");
const execution_lanes = @import("execution_lanes.zig");
const model_adapter = @import("model_adapter.zig");
const failed_responses = @import("failed_responses.zig");
const named_scratch = @import("named_scratch.zig");
const output_retention = @import("output_retention.zig");
const platform = @import("platform.zig");
const host_endpoint = @import("host_endpoint.zig");
const provider = @import("provider.zig");
const providers = @import("providers.zig");
const protocol = @import("protocol.zig");
const command_spec = @import("command_spec.zig");
const host_reply = @import("host_reply.zig");
const host_drain = @import("host_drain.zig");
const ScratchBudget = @import("ScratchBudget.zig");
const wire_request = @import("wire_request.zig");
const store_module = @import("store.zig");
const session_list_reply = @import("session_list_reply.zig");
const session_report_reply = @import("session_report_reply.zig");
const host_settings = @import("host_settings.zig");
const server_mcp_settings = @import("server_mcp_settings.zig");
const MysqlUrl = @import("mysql_url.zig");
const start_report = @import("start_report.zig");
const core_tools = @import("core_tools.zig");
const tools = @import("tools.zig");
const server_mcp_relist = @import("server_mcp_relist.zig");
const relist = @import("mcp/relist.zig");
const stderr = @import("stderr.zig");
const server_execution = @import("server_execution.zig");
const execution_owner = @import("execution_owner.zig");
const server_host = @import("server_host.zig");
const ModelLists = @import("ModelLists.zig");
const ConnectionUsage = @import("ConnectionUsage.zig");
const child_exit_wake = @import("child_exit_wake.zig");
const line_intake = @import("line_intake.zig");
const line_wire = @import("line_wire.zig");
const signal_stack = @import("signal_stack.zig");
const intake_transitions = @import("intake_transitions.zig");
const intake_worker = @import("intake_worker.zig");
const intake_wait = @import("intake_wait.zig");
const test_poll = @import("test_poll");
const ExecutionSlot = server_execution.ExecutionSlot;
const executionMain = server_execution.executionMain;

pub const default_bash_timeout_ms = server_host.default_bash_timeout_ms;
pub const default_bash_path = server_host.default_bash_path;
pub const scratch_limit_bytes = server_host.scratch_limit_bytes;
pub const default_retention_entry_capacity = server_host.default_retention_entry_capacity;
pub const Limits = server_host.Limits;
pub const Hooks = server_host.Hooks;
pub const Tuning = server_host.Tuning;
const nowNs = server_host.nowNs;
const waitAtTestGate = server_host.waitAtTestGate;
const server_reply = @import("server_reply.zig");
const Reply = server_reply.Reply;
const ControlTiming = server_reply.ControlTiming;
const refuse = server_reply.refuse;
const server_replies = @import("server_replies.zig");
const Replies = server_replies.Replies;
const heap_unfilled = @import("heap_unfilled.zig");
const createUnfilled = heap_unfilled.createUnfilled;
const sendReply = server_reply.sendReply;
const sentReplyWire = server_reply.sentWire;
const writeAll = server_reply.sendBytes;

const intake_worker_stack_bytes = 1024 * 1024;

const lifetimes = @import("startup_lifetime.zig");
const StopSignals = lifetimes.StopSignals;
pub const StartupLifetime = lifetimes.StartupLifetime;

fn applyStop(lifecycle: *Lifecycle) void {
    if (StopSignals.asked.swap(false, .seq_cst)) _ = lifecycle.stopAsked();
}

const Intake = struct {
    facts: Facts,
    replies: *Replies,
    store: *Store,
    lifecycle: *Lifecycle,
    probes: *Probes,
    requests: std.atomic.Value(u64) = .init(0),
    wake: [2]std.posix.fd_t = undefined,
    exchanges: std.ArrayList(*Exchange) = .empty,
    polls: std.ArrayList(std.c.pollfd) = .empty,
    workers: [2]Worker = undefined,
    threads: [2]std.Thread = undefined,
    started: usize = 0,
    lifetime: ?*StartupLifetime = null,
    lines: line_intake.Pool = .{},

    const Facts = struct {
        io: std.Io,
        allocator: std.mem.Allocator,
        instance: protocol.InstanceId,
        lease: *const platform.StoreLease,
        intake_capacity: usize,
        send_buffer_bytes: ?u32,
        retention: *output_retention.Queue,
        scratch_used: *const std.atomic.Value(u64),
    };

    fn parts(shared: server_replies.Shared, facts: server_replies.Facts, send_buffer_bytes: ?u32, replies: *Replies) Intake {
        return .{
            .facts = .{
                .io = shared.io,
                .allocator = shared.allocator,
                .instance = facts.instance,
                .lease = shared.lease,
                .intake_capacity = facts.intake_capacity,
                .send_buffer_bytes = send_buffer_bytes,
                .retention = shared.retention,
                .scratch_used = shared.scratch_used,
            },
            .replies = replies,
            .store = shared.store,
            .lifecycle = shared.lifecycle,
            .probes = shared.probes,
        };
    }

    fn upgradeLine(self: *Intake, exchange: *Exchange, leftover: []const u8) !void {
        try intake_transitions.Line.admit(.{
            .asked = exchange.header.instance,
            .host = self.facts.instance,
            .fenced = self.store.isFenced(),
            .stopping = self.lifecycle.stopping(),
        });
        {
            _ = self.store.lockChanges();
            defer self.store.unlockChanges();
            try self.lines.open(self.facts.allocator, self.facts.instance, exchange.fd, leftover, exchange.header.line_use, nowNs(self.facts.io) / std.time.ns_per_ms, self.store.settledGeneration());
        }
        if (self.store.settledGeneration() != self.store.commitGeneration()) self.lifecycle.wakeDispatch();
        exchange.fd = -1;
        exchange.apply(.upgraded);
    }

    const Worker = struct {
        const State = intake_transitions.Worker.State;
        const Event = intake_transitions.Worker.Event;

        fn apply(self: *Worker, event: Event) void {
            self.state = intake_transitions.Worker.next(self.state, event) orelse unreachable;
        }

        owner: *Intake,
        mutex: std.Io.Mutex = .init,
        condition: std.Io.Condition = .init,
        state: State = .idle,
        exchange: ?*Exchange = null,
        stopping: bool = false,
        failure: ?anyerror = null,
        outcome: Exchange.Event = .retire,

        fn run(self: *Worker) void {
            const io = self.owner.facts.io;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            while (true) {
                while (self.state != .requested and !self.stopping)
                    self.condition.waitUncancelable(io, &self.mutex);
                if (self.stopping) return;
                const exchange = self.exchange.?;
                self.apply(.start);
                self.mutex.unlock(io);
                self.outcome = exchange.work() catch |err| blk: {
                    self.failure = err;
                    break :blk .retire;
                };
                self.mutex.lockUncancelable(io);
                self.apply(.finish);
                self.owner.notify();
            }
        }
    };

    const Exchange = struct {
        const State = intake_transitions.Exchange.State;
        const Event = intake_transitions.Exchange.Event;

        fn apply(self: *Exchange, event: Event) void {
            self.state = intake_transitions.Exchange.next(self.state, event) orelse unreachable;
        }

        fn handOver(self: *Exchange, job: enum { receive, fill }) void {
            switch (job) {
                .receive => {
                    self.job = .receive;
                    self.apply(.body_complete);
                },
                .fill => {
                    self.job = .fill;
                    self.apply(.fill_requested);
                },
            }
        }

        owner: *Intake,
        fd: std.posix.fd_t,
        accepted_at_ns: u64,
        deadline: i128,
        state: State = .header,
        job: intake_worker.Job = .prepare,
        header_bytes: std.ArrayList(u8) = .empty,
        input: std.ArrayList(u8) = .empty,
        route: ?Route = null,
        header: Header = undefined,
        profile_id: u64 = 0,
        queued_ns: u64 = 0,
        handler_start_ns: u64 = 0,
        number: ?u64 = null,
        ingress: ?*wire_request.Ingress = null,
        request: ?*wire_request.Request = null,
        reply: ?*Reply = null,
        retained_scratch: ?named_scratch.Owner = null,
        cleanup_retry_at: i128 = 0,
        environment: ?SessionEnvironments.Offer = null,
        environment_received: usize = 0,
        client: ?server_replies.Client = null,

        fn returnLoan(self: *Exchange) void {
            if (self.state == .parked and self.client.?.ready()) self.apply(.returned);
        }

        fn releaseClient(self: *Exchange) void {
            if (self.client) |*client| client.deinit();
            self.client = null;
        }

        fn notifyIntake(context: *anyopaque) void {
            const intake: *Intake = @ptrCast(@alignCast(context));
            intake.notify();
        }

        fn retireUnhanded(self: *Exchange) void {
            if (self.job == .fill or self.job == .cleanup) return;
            self.apply(.{ .stop_unhanded = .{ .host_stop_route = self.route == .host_stop } });
        }

        fn releaseRequest(self: *Exchange) void {
            if (self.request) |request| {
                request.removeTemporaryContent(self.owner.facts.io) catch unreachable;
                self.request = null;
                self.releaseIngress();
            }
        }

        fn releaseIngress(self: *Exchange) void {
            if (self.ingress) |ingress| {
                ingress.deinit();
                self.owner.facts.allocator.destroy(ingress);
                self.ingress = null;
            }
        }

        fn closeSocket(self: *Exchange) void {
            if (self.fd < 0) return;
            _ = std.c.close(self.fd);
            self.fd = -1;
        }

        fn canCleanupOnIntake(self: *const Exchange) bool {
            if (self.retained_scratch != null) return false;
            if (self.reply) |reply| {
                if (reply.holdsStoreRead()) return false;
            }
            if (self.ingress == null and self.request == null) return true;
            const route = self.route orelse return false;
            return route.isControl() or route == .host_info;
        }

        fn finishRetirement(self: *Exchange) void {
            self.closeSocket();
            if (self.canCleanupOnIntake()) {
                std.debug.assert(self.cleanup());
                self.apply(.cleaned);
            }
        }

        fn cleanup(self: *Exchange) bool {
            const facts = self.owner.facts;
            if (self.reply) |reply| {
                reply.deinit();
                facts.allocator.destroy(reply);
                self.reply = null;
            }
            self.releaseClient();
            self.releaseRequest();
            self.releaseIngress();
            self.input.deinit(facts.allocator);
            self.input = .empty;
            self.releaseEnvironment();
            if (self.retained_scratch) |*retained| {
                const now: i128 = nowNs(facts.io);
                if (now < self.cleanup_retry_at) return false;
                _ = retained.reclaim(facts.lease.paths.scratch.slice()) catch {
                    self.cleanup_retry_at = now + execution_turn.retained_cleanup_retry_ms * std.time.ns_per_ms;
                    return false;
                };
                self.retained_scratch = null;
            }
            return true;
        }

        fn destroy(self: *Exchange) bool {
            const facts = self.owner.facts;
            std.debug.assert(self.state != .working);
            self.closeSocket();
            if (!self.cleanup()) return false;
            self.header_bytes.deinit(facts.allocator);
            if (self.number) |number|
                self.owner.probes.traceRequest("connection_resources_released", number, facts.scratch_used.load(.acquire))
            else
                self.owner.probes.traceSubject("connection_place_released", "place", "classification");
            facts.allocator.destroy(self);
            return true;
        }

        fn ensureReply(self: *Exchange) !*Reply {
            if (self.reply) |reply| return reply;
            const reply = try createUnfilled(self.owner.facts.allocator, Reply);
            const deadline: ?i128 = if (self.state == .header or self.route == .host_info) @as(i128, self.accepted_at_ns) + 10 * std.time.ns_per_s else null;
            reply.init(self.owner.facts.io, self.owner.facts.allocator, deadline);
            self.reply = reply;
            return reply;
        }

        fn fail(self: *Exchange, err: anyerror) void {
            const reply = self.ensureReply() catch {
                self.apply(.refusal_done);
                return;
            };
            reply.deinit();
            const refusal: intake_transitions.Exchange.Refusal = .of(err, switch (self.route orelse .message) {
                .host_info => .discovery,
                .action_publish => .publish,
                .session_search => .search,
                else => .other,
            });
            refuse(reply, refusal.status, refusal.kind, refusal.code);
            self.apply(if (reply.advance(self.fd) catch true) .refusal_done else .refusal_pending);
        }

        fn read(self: *Exchange) !void {
            if (self.state == .body and self.environmentRemaining() != 0) return self.readEnvironment();
            var buffer: [protocol.content_window_bytes]u8 = undefined;
            const wanted = if (self.ingress) |ingress|
                @min(buffer.len, self.environmentRemaining() + ingress.options.content_length - ingress.received)
            else
                buffer.len;
            if (@as(i128, nowNs(self.owner.facts.io)) >= self.deadline) return error.TransferInactive;
            const result = std.c.read(self.fd, &buffer, @intCast(wanted));
            const bytes = buffer[0 .. try readCount(result, std.posix.errno(result)) orelse return];
            var consumed: usize = 0;
            if (self.state == .header) consumed = try self.readHeader(bytes) orelse return;
            if (self.state == .body) try self.readBody(bytes[consumed..]);
        }

        fn readHeader(self: *Exchange, bytes: []const u8) !?usize {
            var consumed: usize = 0;
            while (true) {
                const take = intake_transitions.Header.take(self.header_bytes.items, self.route != null, bytes[consumed..]);
                try self.header_bytes.appendSlice(self.owner.facts.allocator, bytes[consumed..][0..take.bytes]);
                consumed += take.bytes;
                switch (take.stop) {
                    .more => return consumed,
                    .too_large => return error.HeaderTooLarge,
                    .request_line => try self.classify(self.header_bytes.items[0 .. self.header_bytes.items.len - 2]),
                    .end => return if (try self.headerComplete(bytes[consumed..])) consumed else null,
                }
            }
        }

        fn classify(self: *Exchange, request_line: []const u8) !void {
            self.route = try HeaderReader.parseRoute(request_line);
            if (self.owner.facts.intake_capacity < product_defaults.intake_capacity) try self.admit();
            if (!self.route.?.isControl() and self.route != .host_info)
                self.owner.probes.traceSubject("ordinary_classification_released", "route", @tagName(self.route.?));
        }

        fn admit(self: *Exchange) !void {
            var load: intake_transitions.Admission = .{};
            for (self.owner.exchanges.items) |peer| {
                const route = peer.route orelse continue;
                if (peer.state == .closed or (peer.state == .retired and peer.canCleanupOnIntake())) continue;
                load.count(route.admission());
            }
            const refusal = load.refusal(self.route.?.admission(), self.owner.facts.intake_capacity) orelse return;
            return switch (refusal) {
                .control => error.ControlCapacity,
                .discovery => error.DiscoveryCapacity,
                .client => error.ClientCapacity,
            };
        }

        fn headerComplete(self: *Exchange, rest: []const u8) !bool {
            self.header = try HeaderReader.parseFields(self.header_bytes.items, self.route.?);
            if (self.route == .unsupported_control) return error.UnsupportedControl;
            if (self.route == .line) {
                try self.owner.upgradeLine(self, rest);
                return false;
            }
            self.profile_id = @import("host_identity.zig").profileAttempt(self.fd, self.header.profile_request.id);
            self.number = try nextRequestNumber(&self.owner.requests);
            switch (self.route.?) {
                inline else => |route| self.owner.probes.traceRequest("connection_request_" ++ @tagName(route), self.number.?, null),
            }
            if (self.header.content_length > requestLimit(self.route.?)) return error.RequestTooLarge;
            const request_length = try self.reserveEnvironment();
            const ingress = try createUnfilled(self.owner.facts.allocator, wire_request.Ingress);
            ingress.init(self.owner.facts.allocator, .{
                .io = self.owner.facts.io,
                .content_length = request_length,
                .scratch_path = self.owner.facts.lease.paths.scratch.slice(),
                .request_number = self.number.?,
                .content_faults = self.owner.probes.contentFaults(),
                .retained_scratch = &self.retained_scratch,
                .scratch_budget = self.owner.facts.retention.sharedBudget(),
                .expected_kind = self.route.?.kind(),
            });
            self.ingress = ingress;
            self.apply(.header_parsed);
            self.header_bytes.deinit(self.owner.facts.allocator);
            self.header_bytes = .empty;
            return true;
        }

        fn readBody(self: *Exchange, bytes: []const u8) !void {
            if (self.route != .host_info)
                self.deadline = @as(i128, nowNs(self.owner.facts.io)) + intake_transitions.Exchange.body_inactivity_ns;
            var consumed: usize = 0;
            if (self.route == .message) {
                consumed = try self.receiveEnvironment(bytes);
                if (consumed == bytes.len) return;
            }
            if (self.route == .configure or self.route == .message or self.route == .mcp_manage or protocol.carriesValue(self.route.?.kind())) {
                try self.input.appendSlice(self.owner.facts.allocator, bytes[consumed..]);
                self.handOver(.receive);
            } else self.apply(try self.receive(bytes[consumed..]));
        }

        fn reserveEnvironment(self: *Exchange) !u64 {
            const length = self.header.environment_bytes orelse {
                if (self.route == .message) return error.EnvironmentRequired;
                return self.header.content_length;
            };
            if (self.route != .message) return error.InvalidEnvironment;
            if (length > protocol.max_environment_bytes) return error.EnvironmentTooLarge;
            if (length >= self.header.content_length) return error.InvalidEnvironment;
            self.environment = try .init(self.owner.facts.allocator, @intCast(length));
            if (length == 0) try self.checkEnvironment();
            return self.header.content_length - length;
        }

        fn readEnvironment(self: *Exchange) !void {
            if (@as(i128, nowNs(self.owner.facts.io)) >= self.deadline) return error.TransferInactive;
            const room = self.environment.?.room()[self.environment_received..];
            const result = std.c.read(self.fd, room.ptr, room.len);
            const count = try readCount(result, std.posix.errno(result)) orelse return;
            self.deadline = @as(i128, nowNs(self.owner.facts.io)) + intake_transitions.Exchange.body_inactivity_ns;
            self.environment_received += count;
            if (self.environmentRemaining() == 0) try self.checkEnvironment();
        }

        fn environmentRemaining(self: *const Exchange) usize {
            const offer = if (self.environment) |*held| held else return 0;
            if (offer.candidate == null) return 0;
            return offer.room().len - self.environment_received;
        }

        fn receiveEnvironment(self: *Exchange, bytes: []const u8) !usize {
            const wanted = @min(bytes.len, self.environmentRemaining());
            if (wanted == 0) return 0;
            @memcpy(self.environment.?.room()[self.environment_received..][0..wanted], bytes[0..wanted]);
            self.environment_received += wanted;
            if (self.environmentRemaining() == 0) try self.checkEnvironment();
            return wanted;
        }

        fn checkEnvironment(self: *Exchange) !void {
            const offer = &self.environment.?;
            offer.settle((try environment.received(self.owner.facts.allocator, offer.room())).len);
        }

        fn releaseEnvironment(self: *Exchange) void {
            if (self.environment) |*offer| offer.deinit(self.owner.facts.allocator);
            self.environment = null;
        }

        fn receive(self: *Exchange, bytes: []const u8) !Event {
            const ingress = self.ingress.?;
            try ingress.feed(bytes);
            if (ingress.received == ingress.options.content_length) {
                self.request = try ingress.finish();
                self.input.deinit(self.owner.facts.allocator);
                self.input = .empty;
                if (self.profile_id != 0) self.queued_ns = nowNs(self.owner.facts.io);
                return .body_complete;
            }
            return .body_partial;
        }

        fn prepare(self: *Exchange) !void {
            const reply = try self.ensureReply();
            if (!self.owner.replies.supportsGeneralRequests() and self.client == null) {
                self.client = .init(self.owner.replies, .{ .context = self.owner, .notify = notifyIntake });
            }
            defer if (self.client == null or !self.client.?.pending()) {
                self.releaseClient();
                self.releaseEnvironment();
                self.releaseRequest();
            };
            var store_time: store_module.QueueMeasurement = .{};
            if (self.profile_id != 0 and self.handler_start_ns == 0) self.handler_start_ns = nowNs(self.owner.facts.io);
            if (self.profile_id != 0) store_time.start();
            defer if (self.profile_id != 0) store_time.stop();
            const prepared: server_replies.Prepared = .{
                .socket = self.fd,
                .drop = self.header.drop,
                .instance = self.header.instance,
                .needs_instance = self.header.route == .host_stop,
                .number = self.number.?,
                .accepted_at_ns = self.accepted_at_ns,
                .request = self.request.?,
                .environment = if (self.environment) |*offer| offer else null,
                .parts = if (self.ingress) |ingress| ingress.parts_loan else null,
                .retained_scratch = &self.retained_scratch,
            };
            if (self.client) |*client| try client.prepare(self.owner.replies, reply, prepared) else try self.owner.replies.prepare(reply, prepared);
            if (self.client != null and self.client.?.pending()) return;
            if (self.profile_id != 0) reply.addTiming(self.profile_id, .{
                .queue_ns = self.handler_start_ns -| self.queued_ns,
                .handler_ns = nowNs(self.owner.facts.io) -| self.handler_start_ns,
                .store_ns = store_time.ns,
            });
        }

        fn work(self: *Exchange) !Event {
            return switch (self.job) {
                .receive => {
                    const event = try self.receive(self.input.items);
                    self.input.clearRetainingCapacity();
                    return event;
                },
                .prepare => blk: {
                    try self.prepare();
                    if (self.client != null) break :blk .park;
                    if (self.profile_id != 0 and self.header.profile_request.memory) {
                        if (self.owner.lifecycle.sampleMemory()) |sample| self.reply.?.addMemory(self.profile_id, sample);
                    }
                    break :blk .worked;
                },
                .fill => blk: {
                    try self.reply.?.fill();
                    break :blk .worked;
                },
                .cleanup => if (self.cleanup()) .cleaned else .retire,
            };
        }
    };

    fn init(self: *Intake, shared: server_replies.Shared, facts: server_replies.Facts, send_buffer_bytes: ?u32, replies: *Replies, wake: [2]std.posix.fd_t) !void {
        self.* = parts(shared, facts, send_buffer_bytes, replies);
        self.wake = wake;
        errdefer self.stopWorkers();
        for (&self.workers, &self.threads) |*worker, *thread| {
            worker.* = .{ .owner = self };
            thread.* = try signal_stack.spawn(.{ .stack_size = intake_worker_stack_bytes }, Worker.run, .{worker});
            self.started += 1;
        }
    }

    fn openIntakeWake() ![2]std.posix.fd_t {
        var wake: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &wake) != 0) return error.IntakeWakeFailed;
        errdefer for (wake) |fd| {
            _ = std.c.close(fd);
        };
        for (wake) |fd| {
            try setNonblocking(fd);
            if (!socket_os.suppressSigpipe(fd)) return error.SocketFlagsFailed;
        }
        return wake;
    }

    fn stopWorkers(self: *Intake) void {
        for (self.workers[0..self.started]) |*worker| {
            worker.mutex.lockUncancelable(self.facts.io);
            worker.stopping = true;
            worker.condition.signal(self.facts.io);
            worker.mutex.unlock(self.facts.io);
        }
        for (self.threads[0..self.started]) |thread| thread.join();
        self.started = 0;
    }

    fn deinit(self: *Intake, wake_owner: enum { intake, host }) void {
        self.stopWorkers();
        self.lines.deinit();
        while (true) {
            self.retireExchanges(.workers_joined);
            if (self.exchanges.items.len == 0) break;
            self.facts.io.sleep(.fromMilliseconds(execution_turn.retained_cleanup_retry_ms), .awake) catch {};
        }
        self.exchanges.deinit(self.facts.allocator);
        self.polls.deinit(self.facts.allocator);
        if (wake_owner == .intake) for (self.wake) |fd| {
            _ = std.c.close(fd);
        };
    }

    fn notify(self: *Intake) void {
        _ = std.c.write(self.wake[1], "x", 1);
    }

    fn serviceWorkers(self: *Intake) void {
        for (self.exchanges.items) |exchange| {
            if (exchange.state == .retired) exchange.finishRetirement();
        }
        for (&self.workers, 0..) |*worker, worker_index| {
            worker.mutex.lockUncancelable(self.facts.io);
            defer worker.mutex.unlock(self.facts.io);
            if (worker.state == .done) {
                const exchange = worker.exchange.?;
                const finished: intake_worker.Finished = .{
                    .state = exchange.state,
                    .job = exchange.job,
                    .failure = worker.failure,
                    .outcome = worker.outcome,
                    .now_ns = nowNs(self.facts.io),
                    .deadline = exchange.deadline,
                };
                switch (finished.collect()) {
                    .refuse => |err| exchange.fail(err),
                    .fill_failed => |err| {
                        if (self.store.isFenced()) self.lifecycle.fenceDispatch("reply content", err);
                        exchange.apply(.retire);
                    },
                    .settle => |settled| {
                        exchange.state = settled.state orelse unreachable;
                        exchange.job = settled.job;
                        exchange.deadline = settled.deadline;
                    },
                }
                if (exchange.state == .retired) exchange.finishRetirement();
                worker.failure = null;
                worker.exchange = null;
                worker.apply(.collect);
            }
            if (worker.state != .idle) continue;
            const now = nowNs(self.facts.io);
            const next = for (self.exchanges.items) |exchange| {
                exchange.returnLoan();
                const claim: intake_worker.Claim = .{
                    .control = if (exchange.route) |route| route.isControl() else false,
                    .state = exchange.state,
                    .cleanup_retry_at = exchange.cleanup_retry_at,
                    .atomic_only = Route.atomicOnly(exchange.route),
                };
                if (claim.claimable(worker_index == 1, now)) break exchange;
            } else null;
            if (next) |exchange| {
                const handoff = .{ .io = self.facts.io, .exchange = exchange, .worker = worker };
                if (!self.lifecycle.handOff(handoff, handOffWorker)) continue;
            }
        }
    }

    fn serveLineWake(self: *Intake) void {
        var bytes: [256]u8 = undefined;
        var woke = false;
        while (std.c.read(self.wake[0], &bytes, bytes.len) > 0) woke = true;
        self.lines.rearm();
        if (self.lines.count == 0) return;
        if (woke) {
            const changes = self.store.lockChanges();
            const settled = self.store.settledGeneration();
            self.lines.capture(changes);
            self.store.unlockChanges();
            self.lines.onWake(settled);
        }
        const line_ms: u64 = nowNs(self.facts.io) / std.time.ns_per_ms;
        if (self.store.isFenced()) self.lines.failAll(.store_failed, line_ms) else if (self.lifecycle.stopping()) self.lines.failAll(.host_stopping, line_ms);
    }

    fn run(self: *Intake, listener: *std.Io.net.Server, listener_open: *bool, endpoint: *host_endpoint.Endpoint) !server_host.Stop {
        try setNonblocking(listener.socket.handle);
        var failure: ?anyerror = null;
        var accept_retry_at: i128 = 0;
        while (true) {
            self.serveLineWake();
            applyStop(self.lifecycle);
            self.honorStop(listener, listener_open, endpoint);
            const now: i128 = nowNs(self.facts.io);
            const plan = try self.fillPolls(listener, listener_open.*, accept_retry_at, now);
            const wait_ms: c_int = intake_wait.Wait.millis(plan.wake_at, now);
            const count = std.c.poll(self.polls.items.ptr, @intCast(self.polls.items.len), wait_ms);
            if (count < 0 and std.posix.errno(count) != .INTR) return error.IntakePollFailed;
            self.lines.service(self.polls.items[plan.lines_base..plan.lines_end], nowNs(self.facts.io) / std.time.ns_per_ms);
            self.serviceReady();
            self.retireExchanges(.serving);
            self.lines.reap(nowNs(self.facts.io) / std.time.ns_per_ms);
            if (self.lines.takeCloses()) self.lifecycle.wakeDispatch();
            switch (intake_wait.Wait.after(.{
                .listener_open = listener_open.*,
                .listener_ready = self.polls.items[0].revents != 0,
                .exchanges = self.exchanges.items.len,
                .lines = self.lines.count,
            })) {
                .finish => return self.lifecycle.ending(failure),
                .accept => try self.acceptBurst(listener, &accept_retry_at, &failure),
                .again => {},
            }
        }
    }

    fn honorStop(self: *Intake, listener: *std.Io.net.Server, listener_open: *bool, endpoint: *host_endpoint.Endpoint) void {
        if (self.lifecycle.stopping()) {
            if (self.lifetime) |lifetime| lifetime.armShutdownDeadline();
            for (self.exchanges.items) |exchange| exchange.retireUnhanded();
        }
        self.serviceWorkers();
        if (self.lifecycle.stopping() and listener_open.*) {
            listener.deinit(self.facts.io);
            listener_open.* = false;
            unbind(endpoint);
        }
    }

    const PollPlan = struct { wake_at: i128, lines_base: usize, lines_end: usize };

    fn fillPolls(self: *Intake, listener: *std.Io.net.Server, listener_open: bool, accept_retry_at: i128, now: i128) !PollPlan {
        self.polls.clearRetainingCapacity();
        const start = intake_wait.Wait.start(now, listener_open, accept_retry_at);
        try self.polls.append(self.facts.allocator, .{ .fd = if (start.listen) listener.socket.handle else -1, .events = std.posix.POLL.IN, .revents = 0 });
        try self.polls.append(self.facts.allocator, .{ .fd = self.wake[0], .events = std.posix.POLL.IN, .revents = 0 });
        var wake_at: i128 = start.wake_at;
        for (self.exchanges.items) |exchange| try self.polls.append(self.facts.allocator, pollFor(exchange, now, &wake_at));
        const lines_base = self.polls.items.len;
        try self.lines.appendPolls(self.facts.allocator, &self.polls, nowNs(self.facts.io) / std.time.ns_per_ms);
        const lines_end = self.polls.items.len;
        self.serviceWorkers();
        self.cleanupWake(now, &wake_at);
        return .{ .wake_at = wake_at, .lines_base = lines_base, .lines_end = lines_end };
    }

    fn pollFor(exchange: *Exchange, now: i128, wake_at: *i128) std.posix.pollfd {
        const wait: intake_wait.Wait = .of(.{
            .state = exchange.state,
            .at = now,
            .deadline = exchange.deadline,
            .atomic_only = Route.atomicOnly(exchange.route),
            .reply = if (exchange.state != .reply) null else if (exchange.reply) |reply| reply.next(now) else null,
        });
        wake_at.* = @min(wake_at.*, wait.wake_at);
        switch (wait.act) {
            .idle => {},
            .read => return .{ .fd = exchange.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .write => return .{ .fd = exchange.fd, .events = std.posix.POLL.OUT, .revents = 0 },
            .expire => exchange.fail(error.TransferInactive),
            .prepare => {
                exchange.apply(.prepare);
                exchange.prepare() catch |err| exchange.fail(err);
            },
            .reply_done => exchange.apply(.reply_done),
            .fill => exchange.handOver(.fill),
        }
        return .{ .fd = -1, .events = std.posix.POLL.IN, .revents = 0 };
    }

    fn cleanupWake(self: *Intake, now: i128, wake_at: *i128) void {
        for (self.exchanges.items) |exchange| wake_at.* = @min(wake_at.*, intake_wait.Wait.cleanup(exchange.state, exchange.cleanup_retry_at, now));
        if (self.lines.deadline()) |at| wake_at.* = @min(wake_at.*, @as(i128, @intCast(at)) * std.time.ns_per_ms);
    }

    fn serviceReady(self: *Intake) void {
        for (self.exchanges.items, self.polls.items[2..][0..self.exchanges.items.len]) |exchange, poll| {
            if (poll.revents == 0) continue;
            switch (exchange.state) {
                .header, .body => exchange.read() catch |err| exchange.fail(err),
                .reply => {
                    const reply = exchange.reply.?;
                    const complete = reply.advance(exchange.fd) catch |err| {
                        if (self.store.isFenced()) self.lifecycle.fenceDispatch("reply content", err);
                        exchange.apply(.reply_done);
                        continue;
                    };
                    if (complete) exchange.apply(.reply_done);
                },
                else => {},
            }
        }
    }

    fn acceptBurst(self: *Intake, listener: *std.Io.net.Server, accept_retry_at: *i128, failure: *?anyerror) !void {
        for (0..16) |_| {
            if (self.overCapacity()) {
                self.shedUnroutedPeer();
                accept_retry_at.* = @as(i128, nowNs(self.facts.io)) + 100 * std.time.ns_per_ms;
                break;
            }
            const fd = self.acceptSocket(listener.socket.handle) catch |err| switch (err) {
                error.NoClient => break,
                error.AcceptCapacity => {
                    accept_retry_at.* = @as(i128, nowNs(self.facts.io)) + 100 * std.time.ns_per_ms;
                    break;
                },
                error.SocketFlagsFailed => {
                    stderr.print("rui: intake unavailable: SocketFlagsFailed; recover original request\n", .{});
                    continue;
                },
                else => return err,
            };
            self.accept(fd) catch |err| {
                _ = std.c.close(fd);
                stderr.print("rui: intake unavailable: {s}; recover original request\n", .{@errorName(err)});
            };
            if (self.probes.fails(.shutdown_after_accept)) {
                failure.* = error.InjectedListenerFailure;
                _ = self.lifecycle.advance(.stopping);
                break;
            }
            if (self.overCapacity()) break;
        }
    }

    fn overCapacity(self: *const Intake) bool {
        return self.facts.intake_capacity < product_defaults.intake_capacity and
            self.exchanges.items.len >= self.facts.intake_capacity + 3;
    }

    fn shedUnroutedPeer(self: *Intake) void {
        for (self.exchanges.items, 0..) |peer, peer_index| {
            if (peer.state == .header and peer.route == null) {
                const destroyed = peer.destroy();
                std.debug.assert(destroyed);
                _ = self.exchanges.orderedRemove(peer_index);
                return;
            }
        }
    }

    fn retireExchanges(self: *Intake, phase: enum { serving, workers_joined }) void {
        var retained: usize = 0;
        for (self.exchanges.items) |exchange| {
            switch (phase) {
                .serving => {
                    if (exchange.state == .retired) exchange.finishRetirement();
                    if (exchange.state == .closed and exchange.destroy()) continue;
                },
                .workers_joined => {
                    exchange.apply(.retire);
                    if (exchange.destroy()) continue;
                },
            }
            self.exchanges.items[retained] = exchange;
            retained += 1;
        }
        self.exchanges.shrinkRetainingCapacity(retained);
    }

    fn acceptSocket(self: *Intake, listener: std.posix.fd_t) !std.posix.fd_t {
        return self.lifecycle.openUninherited(listener, acceptLocked);
    }

    fn accept(self: *Intake, fd: std.posix.fd_t) !void {
        if (self.facts.send_buffer_bytes) |bytes| {
            var value: c_int = @intCast(bytes);
            try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&value));
        }
        const exchange = try self.facts.allocator.create(Exchange);
        errdefer self.facts.allocator.destroy(exchange);
        const accepted_at_ns = nowNs(self.facts.io);
        exchange.* = .{ .owner = self, .fd = fd, .accepted_at_ns = accepted_at_ns, .deadline = @as(i128, accepted_at_ns) + 10 * std.time.ns_per_s };
        try self.exchanges.append(self.facts.allocator, exchange);
    }
};

fn handOffWorker(handoff: anytype, stopping: bool) bool {
    const exchange = handoff.exchange;
    if (exchange.state == .retired) {
        exchange.job = .cleanup;
    } else {
        if (stopping) exchange.retireUnhanded();
        if (exchange.state == .retired) return false;
    }
    exchange.apply(.hand_off);
    handoff.worker.exchange = exchange;
    handoff.worker.apply(.hand_off);
    handoff.worker.condition.signal(handoff.io);
    return true;
}

fn acceptLocked(listener: std.posix.fd_t) !std.posix.fd_t {
    const fd = std.c.accept(listener, null, null);
    if (fd < 0) return acceptFailure(std.posix.errno(fd));
    errdefer _ = std.c.close(fd);
    try setNonblocking(fd);
    return fd;
}

fn acceptFailure(err: std.posix.E) error{ NoClient, AcceptCapacity, IntakeAcceptFailed } {
    return switch (err) {
        .AGAIN, .INTR, .CONNABORTED => error.NoClient,
        .MFILE, .NFILE, .NOBUFS, .NOMEM => error.AcceptCapacity,
        else => error.IntakeAcceptFailed,
    };
}

test "an accept with no client is none, one out of descriptors or memory waits for capacity, and any other fails intake" {
    inline for (.{ .AGAIN, .INTR, .CONNABORTED }) |err| try std.testing.expectEqual(error.NoClient, acceptFailure(err));
    inline for (.{ .MFILE, .NFILE, .NOBUFS, .NOMEM }) |err| try std.testing.expectEqual(error.AcceptCapacity, acceptFailure(err));
    inline for (.{ .BADF, .INVAL, .NOTSOCK }) |err| try std.testing.expectEqual(error.IntakeAcceptFailed, acceptFailure(err));
}

fn readCount(result: isize, err: std.posix.E) error{ ReadFailed, UnexpectedEndOfBody }!?usize {
    if (result > 0) return @intCast(result);
    if (result == 0) return error.UnexpectedEndOfBody;
    return switch (err) {
        .AGAIN, .INTR => null,
        else => error.ReadFailed,
    };
}

test "an intake read takes the bytes it got, waits on a retryable errno, ends at a closed peer, and fails on any other errno" {
    const Row = struct { result: isize, err: std.posix.E = .SUCCESS, want: error{ ReadFailed, UnexpectedEndOfBody }!?usize };
    for ([_]Row{
        .{ .result = 1, .want = 1 },
        .{ .result = 4096, .want = 4096 },
        .{ .result = 0, .want = error.UnexpectedEndOfBody },
        .{ .result = -1, .err = .AGAIN, .want = null },
        .{ .result = -1, .err = .INTR, .want = null },
        .{ .result = -1, .err = .CONNRESET, .want = error.ReadFailed },
        .{ .result = -1, .err = .BADF, .want = error.ReadFailed },
        .{ .result = -1, .err = .SUCCESS, .want = error.ReadFailed },
    }) |row| try std.testing.expectEqual(row.want, readCount(row.result, row.err));
}

fn setNonblocking(fd: std.posix.fd_t) !void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblocking: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblocking) < 0 or
        std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.SocketFlagsFailed;
}

fn descriptorTransport(served: *const providers.Providers) descriptor_capacity.Transport {
    return .{ .listings = served.liveLists() };
}

extern "c" fn rui_write_readiness(fd: c_int, bytes: [*]const u8, length: usize) c_int;

fn hostNeeds(observation: descriptor_limit.Observation, line_capacity: usize, served: *const providers.Providers) descriptor_capacity.Needs {
    return .{
        .inherited = observation.open_descriptors,
        .line_capacity = line_capacity,
        .ordinary_exchanges = product_defaults.intake_capacity,
        .control_exchanges = 3,
        .transport = descriptorTransport(served),
        .authentication_configured = served.anySignIn(),
        .os_tag = os.tag,
    };
}

const SavedCatalog = struct {
    const Capture = @import("mcp/AnswerCapture.zig");
    const Size = struct { description: usize, schema: usize };

    arena: std.mem.Allocator,
    spool: Capture,
    stop: ?*const std.atomic.Value(bool),
    records: std.ArrayList(tools.Record) = .empty,
    sizes: std.ArrayList(Size) = .empty,
    digests: std.ArrayList([32]u8) = .empty,
    keep: bool = false,

    fn emit(self: *SavedCatalog, event: store_module.Store.SavedToolEvent) !void {
        if (self.stop) |flag| if (flag.load(.acquire)) return error.EffectAwareShutdown;
        switch (event) {
            .header => |header| try self.beginRecord(header),
            .text => |part| if (self.keep) try self.spool.sink().writeAll(part.bytes),
            .digest => |digest| if (self.keep) try self.digests.append(self.arena, digest),
        }
    }

    fn beginRecord(self: *SavedCatalog, header: store_module.Store.SavedToolHeader) !void {
        self.keep = header.owner == .mcp;
        if (!self.keep) return;
        try self.records.append(self.arena, .{
            .owner = header.owner,
            .name = try self.arena.dupe(u8, header.name),
            .remote_name = try self.arena.dupe(u8, header.remote_name),
            .server = try self.arena.dupe(u8, header.server),
        });
        try self.sizes.append(self.arena, .{ .description = @intCast(header.description_len), .schema = @intCast(header.input_schema_len) });
    }

    fn restore(self: *SavedCatalog) !tools.HostToolSet {
        var bytes = try self.spool.finish();
        for (self.records.items, self.sizes.items) |*record, size| {
            record.description = bytes[0..size.description];
            bytes = bytes[size.description..];
            record.input_schema = bytes[0..size.schema];
            bytes = bytes[size.schema..];
        }
        std.debug.assert(bytes.len == 0);
        return .{ .records = self.records.items, .digests = self.digests.items };
    }
};

noinline fn offerMcpTools(io: std.Io, scratch: std.mem.Allocator, storage: *store_module.Store, relist_owner: *server_mcp_relist.Relist, stop: ?*const std.atomic.Value(bool)) !void {
    var arena: std.heap.ArenaAllocator = .init(scratch);
    defer arena.deinit();
    var window: [8192]u8 = undefined;
    var sink: SavedCatalog = .{ .arena = arena.allocator(), .spool = .init(relist_owner.catalog_storage, &window, 0), .stop = stop };
    defer sink.spool.reset();
    try storage.visitSavedHostTools(scratch, &sink, SavedCatalog.emit);
    const saved = try sink.restore();
    relist_owner.startup(io, storage, &saved, stop) catch |err| switch (err) {
        error.Stopped => return error.EffectAwareShutdown,
        else => |other| return other,
    };
}

pub noinline fn serve(
    io: std.Io,
    allocator: std.mem.Allocator,
    host_directory: []const u8,
    prepared: host_settings.Prepared,
    connected: *const providers.Connected,
    tuning: Tuning,
    failure: *?start_report.Failure,
    startup_lifetime: *StartupLifetime,
) !void {
    failure.* = null;
    const settings = prepared.get();
    const line_capacity = settings.interface.line_capacity.value;
    const limits = tuning.limits;
    const served_value = providers.fromSettings(settings, connected);
    const served = &served_value;
    descriptor_limit.raise(std.math.maxInt(usize));
    const descriptor_observation = try descriptor_limit.observe(io);
    const hosts = server_mcp_settings.Population.fromSettings(settings);
    var needs = hostNeeds(descriptor_observation, line_capacity, served);
    var mcp_capacity = try @import("McpCapacity.zig").forHost(io, &needs, descriptor_observation.soft_limit, limits.test_call_ceiling, tuning.mcp_sign_ins != null, hosts);
    const capacity = switch (try descriptor_capacity.plan(needs, descriptor_observation.soft_limit, limits.test_call_ceiling)) {
        .serving => |serving| serving,
        .short => |one_call| {
            stderr.print(
                "rui: Host cannot start: descriptor soft limit {d} is below {d}, what the Store, {d} clients and one running call need. Rui already tried raising it. Inspect limits with ulimit -Sn and ulimit -Hn; raise the hard limit in your system/session settings (ask your administrator if needed), then retry rui host start.\n",
                .{ descriptor_observation.soft_limit, one_call.total, product_defaults.intake_capacity },
            );
            stderr.print(
                "rui: descriptor capacity insufficient: required={d} soft_limit={d} inherited={d} fixed_host={d} clients={d} execution={d} authentication={d} self_wake={d} lines={d} (required is for one running call; RLIMIT_NOFILE).\n",
                .{
                    one_call.total,          descriptor_observation.soft_limit, one_call.inherited,
                    one_call.fixed_host,     one_call.clients,                  one_call.execution,
                    one_call.authentication, one_call.self_wake,                one_call.lines,
                },
            );
            return error.DescriptorCapacityInsufficient;
        },
    };
    var scratch_charge: std.atomic.Value(u64) = .init(0);
    var connections = try server_mcp_settings.Connections.initWithCapacity(allocator, io, settings, host_directory, tuning.mcp_sign_ins, hosts, try mcp_capacity.maximumCalls());
    defer connections.deinit(allocator);
    const mcp_servers = connections.servers;
    const active_capacity = capacity.calls;
    const descriptor_requirement = capacity.requirement;
    const intake_capacity = product_defaults.intake_capacity;
    var descriptor_limit_buffer: [32]u8 = undefined;
    const descriptor_limit_text = try std.fmt.bufPrint(&descriptor_limit_buffer, "{d}", .{descriptor_observation.soft_limit});
    const mysql_url = if (settings.store == .mysql) try mysqlLogin(allocator, &settings.store.mysql.url.bytes) else null;
    defer if (mysql_url) |url| url.destroy();
    var socket_buffer: [host_settings.max_launch_socket_path_bytes]u8 = undefined;
    const socket_path = if (!settings.interface.dir.anchored) try std.fmt.bufPrint(&socket_buffer, "{s}/" ++ host_settings.socket_name, .{settings.interface.dir.slice()}) else "";
    const serving = try createUnfilled(allocator, struct { lease: platform.StoreLease, endpoint: host_endpoint.Endpoint, storage: store_module.Store });
    defer allocator.destroy(serving);
    const lease = &serving.lease;
    const endpoint = &serving.endpoint;
    try acquireLease(io, lease, endpoint, settings, mysql_url != null, socket_path);
    defer lease.release();
    defer endpoint.releaseClaim();
    if (tuning.admitted_directory) |directory|
        try lease.paths.host_directory.set(directory)
    else
        platform.retainReachableDirectory(&lease.paths, io, host_directory);
    if (!stderr.tryExclude()) return error.HostReadinessOutputUnavailable;
    var readiness_owned = true;
    defer if (readiness_owned) stderr.release();
    var diagnostic_open_error: ?anyerror = null;
    var diagnostics: ?HostDiagnostics = HostDiagnostics.open(io, lease.store_dir, HostDiagnostics.default_cap_bytes) catch |err| blk: {
        diagnostic_open_error = err;
        break :blk null;
    };
    defer if (diagnostics) |*writer| writer.close();
    if (diagnostics) |*writer| writer.record("begin", "lease_acquired");
    if (diagnostics) |*writer| try recordCapacity(writer, active_capacity, descriptor_requirement.total, descriptor_limit_text);
    var startup_failure: []const u8 = "startup_error";
    errdefer if (diagnostics) |*writer| writer.record("failed", startup_failure);
    const mcp_relist = try allocator.create(server_mcp_relist.Relist);
    defer allocator.destroy(mcp_relist);
    var instance: protocol.InstanceId = undefined;
    try std.Io.randomSecure(io, &instance);
    mcp_relist.* = try server_mcp_relist.Relist.init(allocator, mcp_servers, std.mem.readInt(u64, instance[0..8], .little));
    mcp_relist.enableLive(io, &connections);
    mcp_relist.capacity = &mcp_capacity;
    mcp_relist.catalog_storage = .{ .io = io, .directory = lease.paths.scratch.slice(), .action = 1, .catalog = true, .budget = .{ .used = &scratch_charge, .limit = scratch_limit_bytes } };
    defer mcp_relist.deinit();
    const storage = &serving.storage;
    openStoreForHost(io, storage, lease, served, &limits, mcp_servers.len != 0, mysql_url, instance, if (diagnostics) |*writer| writer else null) catch |err| {
        if (err == error.StoreIdentityMismatch) startup_failure = "store_identity_mismatch";
        return err;
    };
    defer storage.close() catch |err| stderr.print("rui: Store close failed: {s}\n", .{@errorName(err)});
    defer endpoint.retire() catch |err| stderr.print("rui: retained stale socket after cleanup failure: {s}\n", .{@errorName(err)});
    return finishServing(storage, failure, server_execution.finishCorpus(storage, serveOpened(
        io,
        allocator,
        storage,
        lease,
        endpoint,
        active_capacity,
        limits,
        tuning.hooks,
        served,
        settings.tools.bash.path.slice(),
        settings.tools.bash.timeout_ms.value,
        tuning.home,
        tuning.github_environment,
        tuning.mcp_process,
        host_directory,
        tuning.mcp_sign_ins,
        settings,
        mcp_relist,
        connections,
        instance,
        intake_capacity,
        descriptor_requirement.total,
        descriptor_observation.soft_limit,
        descriptor_limit_text,
        tuning.settings_digest,
        &diagnostics,
        diagnostic_open_error,
        &readiness_owned,
        startup_lifetime,
    )));
}

noinline fn acquireLease(
    io: std.Io,
    lease: *platform.StoreLease,
    endpoint: *host_endpoint.Endpoint,
    settings: *const host_settings.Settings,
    mysql: bool,
    socket_path: []const u8,
) !void {
    if (mysql) {
        endpoint.* = try claimEndpoint(io, settings.interface.dir.slice());
        errdefer endpoint.releaseClaim();
        return lease.acquireMysql(io, settings.interface.dir.slice(), socket_path);
    }
    lease.* = try platform.StoreLease.acquire(io, settings.store.sqlite.dir.slice());
    errdefer lease.release();
    if (!settings.interface.dir.anchored) try lease.paths.socket.set(socket_path);
    endpoint.* = try claimEndpoint(io, std.fs.path.dirname(lease.paths.socket.slice()).?);
}

fn claimEndpoint(io: std.Io, directory: []const u8) !host_endpoint.Endpoint {
    return host_endpoint.claim(io, try .init(directory));
}

fn unbind(endpoint: *host_endpoint.Endpoint) void {
    endpoint.unbind() catch |err| stderr.print("rui: retained stale socket after cleanup failure: {s}\n", .{@errorName(err)});
}

fn serveOpened(
    io: std.Io,
    allocator: std.mem.Allocator,
    storage: *store_module.Store,
    lease: *platform.StoreLease,
    endpoint: *host_endpoint.Endpoint,
    active_capacity: usize,
    limits: Limits,
    hooks: Hooks,
    served: *const providers.Providers,
    bash_path: []const u8,
    bash_timeout_ms: u64,
    home: ?[]const u8,
    github_environment: ?*const std.process.Environ.Map,
    mcp_process: ?std.process.Init,
    host_directory: []const u8,
    mcp_sign_ins: ?[]const u8,
    settings: *const host_settings.Settings,
    mcp_relist: *server_mcp_relist.Relist,
    mcp_servers: server_mcp_settings.Connections,
    instance: protocol.InstanceId,
    intake_capacity: usize,
    descriptor_requirement: usize,
    descriptor_soft_limit: ?usize,
    descriptor_limit_text: []const u8,
    settings_digest: ?@import("host_settings_handoff.zig").Digest,
    diagnostics: *?HostDiagnostics,
    diagnostic_open_error: ?anyerror,
    readiness_owned: *bool,
    startup_lifetime: *StartupLifetime,
) !server_host.Stop {
    try execution_lanes.validateStartup(storage.lanes().len, served.anySignIn());
    try lease.prepareScratch(hooks.fails(.startup_cleanup));
    const scratch_used = mcp_relist.catalog_storage.budget.used;
    try offerMcpTools(io, allocator, storage, mcp_relist, startup_lifetime.cancellation());
    try storage.validateRetryWaits(limits.retry_waits_ms);
    try lease.clearStopRecord();
    host_endpoint.sweepNeighbors(allocator, endpoint);

    var listener = try endpoint.listen(.{ .kernel_backlog = 128 });
    var listener_open = true;
    errdefer if (listener_open) listener.deinit(io);

    const bash_facts = try bash.readHostFacts(io, allocator, home);
    defer bash.freeHostFacts(allocator, bash_facts);
    const environments = try allocator.create(SessionEnvironments);
    defer allocator.destroy(environments);
    try environments.init(io, allocator);
    defer environments.deinit();
    const retention_capacity = @min(
        default_retention_entry_capacity,
        limits.retention_entry_capacity orelse default_retention_entry_capacity,
    );
    const retention_entries = try pages.mapZeroed(output_retention.Entry, retention_capacity);
    defer pages.unmapZeroed(retention_entries);
    const intake_wake = try Intake.openIntakeWake();
    defer for (intake_wake) |fd| {
        _ = std.c.close(fd);
    };
    var lifecycle: server_host.Lifecycle = .initServing(io, lease, settings.execution.paused.value, intake_wake, storage.launchGate());
    var probes: server_host.Probes = .init(io, hooks);
    var execution_state: execution_owner.Execution = undefined;
    var allowance_diagnostic: server_host.AllowanceDiagnostic = .{};
    const test_pause = @import("testing/pause.zig");
    var pause_owner = test_pause.PauseController.init(io, std.heap.c_allocator);
    defer pause_owner.deinit();
    const pause_adapter = if (comptime test_pause.enabled) adapter: {
        if (hooks.pause_fd) |fd| {
            probes.attachPauseOwner(&pause_owner);
            break :adapter try @import("testing/pause_socket.zig").Adapter.start(std.heap.c_allocator, io, &pause_owner, fd);
        }
        break :adapter null;
    } else {};
    defer if (comptime test_pause.enabled) {
        if (pause_adapter) |adapter| adapter.stop();
    };
    try execution_state.initGrowing(mcp_relist, &lifecycle, scratch_used, storage);
    defer execution_state.deinit(storage);
    try probes.openObservation();
    defer probes.closeObservation();
    var retention = output_retention.Queue.initializeWithRemoval(
        io,
        lease.paths.scratch.slice(),
        .{ .used = scratch_used, .limit = scratch_limit_bytes },
        retention_entries,
        if (hooks.retention_removal) .injected_failure else .native,
    );
    defer retention.cleanupAll();
    if (served.any()) {
        for (served.table.values[0..served.table.len]) |*value| try value.validate(served.ca_file);
        try provider.checkLibraries();
    }
    const started_at = std.Io.Clock.real.now(io).toSeconds();
    if (started_at <= 0) return error.ClockReadFailed;
    var model_lists: ModelLists = .init(io, allocator, served);
    defer model_lists.deinit();
    var usage: ConnectionUsage = .init(io);
    var usage_asks: @import("UsageAsks.zig") = .{};
    var open_lines: line_intake.OpenLines = try .init(allocator, settings.interface.line_capacity.value);
    defer open_lines.deinit(allocator);
    const Manager = @import("mcp_management.zig").Manager;
    const management = try Manager.start(mcp_process, host_directory, settings_digest != null, settings, mcp_relist, &lifecycle, storage, mcp_sign_ins);
    defer Manager.stop(management);
    const replies_shared: server_replies.Shared = .{
        .mcp_management = management,
        .io = io,
        .allocator = allocator,
        .lease = lease,
        .store = storage,
        .lifecycle = &lifecycle,
        .probes = &probes,
        .retention = &retention,
        .model_lists = &model_lists,
        .usage = &usage,
        .usage_asks = &usage_asks,
        .scratch_used = scratch_used,
        .environments = environments,
        .open_lines = &open_lines,
    };
    const replies_facts: server_replies.Facts = .{
        .instance = instance,
        .intake_capacity = intake_capacity,
        .descriptor_soft_limit = descriptor_soft_limit,
        .started_at = @intCast(started_at),
        .settings_digest = settings_digest,
        .served = served.served(),
        .presets = settings.presets.specs,
        .bash_home = bash_facts.home,
    };
    var replies = Replies.init(replies_shared, replies_facts, &execution_state);
    var intake: Intake = undefined;
    try intake.init(replies_shared, replies_facts, limits.client_send_buffer_bytes, &replies, intake_wake);
    defer intake.deinit(.host);
    intake.lines.attach(intake.wake[1], settings.interface.line_capacity.value, &open_lines);
    intake.lines.subscribe(storage.commitSubscriber());
    defer line_intake.Pool.unsubscribe(storage.commitSubscriber());
    intake.lifetime = startup_lifetime;
    StopSignals.attach(intake.wake[1]);
    defer StopSignals.detach();
    if (comptime test_pause.enabled) if (pause_adapter) |adapter| try adapter.waitStart();
    const execution_shared: server_execution.Shared = .{
        .io = io,
        .allocator = allocator,
        .lease = lease,
        .store = storage,
        .lifecycle = &lifecycle,
        .probes = &probes,
        .retention = &retention,
        .model_lists = &model_lists,
        .usage = &usage,
        .usage_asks = &usage_asks,
        .environments = environments,
        .allowance_diagnostic = &allowance_diagnostic,
        .github_environment = github_environment,
        .open_lines = &open_lines,
    };
    const execution_settings: server_execution.Settings = .{
        .bash_path = bash_path,
        .bash_timeout_ms = bash_timeout_ms,
        .background_after_ms = settings.execution.background_after_ms.value,
        .catalog_url = if (settings.models.catalog_url) |*url| .{ .url = url.slice() } else .default,
        .failed_response_store = lease.store_dir,
        .limits = limits,
        .providers = served,
        .presets = settings.presets.specs,
        .bash_facts = bash_facts,
        .mcp_servers = mcp_servers,
        .mcp_management = management,
    };
    const execution_thread = try signal_stack.spawn(.{}, executionMain, .{ execution_shared, execution_settings, &execution_state });
    defer {
        if (listener_open) {
            listener.deinit(io);
            listener_open = false;
            unbind(endpoint);
        }
        _ = lifecycle.advance(.ending);
        lifecycle.wakeDispatch();
        execution_thread.join();
        if (comptime test_pause.enabled) pause_owner.close();
    }
    try lifecycle.awaitHomes(storage);
    try writeReadiness(&lease.paths, instance, active_capacity, intake_capacity, descriptor_requirement, descriptor_limit_text, retention_entries.len, served.any());
    stderr.release();
    readiness_owned.* = false;
    if (diagnostic_open_error) |err|
        stderr.print("rui: startup diagnostics unavailable ({s}); continuing under Store lease\n", .{@errorName(err)});
    if (diagnostics.*) |*writer| {
        if (writer.failure != null) writer.reportFailure();
        writer.record("ready", "serving");
        lifecycle.attachDiagnostics(writer);
    }

    return intake.run(&listener, &listener_open, endpoint);
}

fn finishServing(storage: *const store_module.Store, failure: *?start_report.Failure, result: anyerror!void) !void {
    if (storage.kind() == .mysql and storage.isFenced()) {
        failure.* = .init(.store_fenced, "the MySQL Store lost ownership or its connection; restart the Host");
        return error.StoreFenced;
    }
    return result;
}

test "a Host stopping inside the indexing gap leaves no saved message pending" {
    const testing = store_module.testing;
    const corpus = @import("corpus_pace.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try testing.configureTestSession(&storage, "index-stop");
    var pace: corpus.Pace = .{};
    try std.testing.expectEqual(corpus.Step.index, pace.step(0, storage.commitGeneration()));
    try std.testing.expectEqual(corpus.Step.current, pace.finished(try storage.catchUpCorpus()));
    try testing.submitTestMessage(&storage, &tmp, "saved", "saved", session.slice(), "last message");
    try std.testing.expect(pace.step(1, storage.commitGeneration()) == .wait_ns);
    const pending = "SELECT count(*) FROM corpus_publication WHERE key > (SELECT corpus_indexed FROM store)";
    try std.testing.expectEqual(1, try testing.sqliteQueryU64(storage.sqliteDatabase(), pending, .{}));
    try server_execution.finishCorpus(&storage, .forced);
    try std.testing.expectError(error.EffectAwareShutdown, server_execution.finishCorpus(&storage, error.EffectAwareShutdown));
    try std.testing.expectEqual(1, try testing.sqliteQueryU64(storage.sqliteDatabase(), pending, .{}));
    try server_execution.finishCorpus(&storage, .normal);
    try std.testing.expectEqual(0, try testing.sqliteQueryU64(storage.sqliteDatabase(), pending, .{}));
}

test "indexing at shutdown stops between batches when its time is up and resumes from there" {
    const testing = store_module.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try testing.configureTestSession(&storage, "index-budget");
    while (try storage.catchUpCorpus()) {}
    const message = try std.testing.allocator.alloc(u8, 300 * 1024);
    defer std.testing.allocator.free(message);
    @memset(message, 'x');
    try testing.submitTestMessage(&storage, &tmp, "long", "long", session.slice(), message);
    const pending = "SELECT count(*) FROM corpus_publication WHERE key > (SELECT corpus_indexed FROM store)";
    try server_execution.drainCorpus(&storage, 0);
    try std.testing.expectEqual(1, try testing.sqliteQueryU64(storage.sqliteDatabase(), pending, .{}));
    try std.testing.expect(try testing.sqliteQueryU64(storage.sqliteDatabase(), "SELECT corpus_byte_offset FROM store", .{}) > 0);
    try server_execution.drainCorpus(&storage, std.math.maxInt(u64));
    try std.testing.expectEqual(0, try testing.sqliteQueryU64(storage.sqliteDatabase(), pending, .{}));
}

test "a search indexing failure during shutdown leaves a normal stop successful" {
    const testing = store_module.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try testing.sqliteExec(storage.sqliteDatabase(), "DROP TABLE corpus_publication", .{});
    try server_execution.finishCorpus(&storage, .normal);
    try std.testing.expect(storage.isFenced());
}

noinline fn recordCapacity(writer: *HostDiagnostics, active_capacity: usize, descriptor_requirement: usize, descriptor_limit_text: []const u8) !void {
    var detail: [256]u8 = undefined;
    writer.record("capacity", try std.fmt.bufPrint(&detail, "active_capacity={d} ordinary_intake={d} descriptor_requirement={d} descriptor_limit={s}", .{
        active_capacity,        product_defaults.intake_capacity,
        descriptor_requirement, descriptor_limit_text,
    }));
}

test "mysql encrypted-only survives Host settings resolution and resets on replacement" {
    const gpa = std.testing.allocator;
    var bytes: host_settings.MysqlBytes = .{};
    defer bytes.wipe();
    try bytes.set(gpa, "mysql://user:pw@db.example/db?ssl-mode=encrypted-only");
    const encrypted = try mysqlLogin(gpa, &bytes);
    defer encrypted.destroy();
    try bytes.set(gpa, "mysql://user:pw@db.example/db");
    const verified = try mysqlLogin(gpa, &bytes);
    defer verified.destroy();
    try std.testing.expect(encrypted.options().address.tcp_tls.trust == .encrypted_only);
    try std.testing.expect(verified.options().address.tcp_tls.trust == .system);
}

noinline fn mysqlLogin(gpa: std.mem.Allocator, bytes: *const host_settings.MysqlBytes) !*MysqlUrl {
    const source = bytes.parsed.?;
    const login = try gpa.create(MysqlUrl);
    login.* = .{
        .allocator = gpa,
        .user = source.user,
        .password = source.password,
        .host = source.host,
        .socket = source.socket,
        .database = source.database,
        .encrypted_only = source.encrypted_only,
        .ca_file = source.ca_file,
        .port = source.port,
    };
    return login;
}

noinline fn openStoreForHost(
    io: std.Io,
    storage: *store_module.Store,
    lease: *platform.StoreLease,
    served: *const providers.Providers,
    limits: *const Limits,
    has_mcp: bool,
    mysql_url: ?*MysqlUrl,
    instance: protocol.InstanceId,
    diagnostics: ?*HostDiagnostics,
) !void {
    var found_schema_version: u32 = store_module.schema_version;
    var identity_mismatch: store_module.IdentityMismatch = .{};
    var migration: StartupMigration = .{ .diagnostics = diagnostics };
    const store_options: store_module.OpenOptions = .{
        .served = served.served(),
        .lanes = store_module.hostLanes(mysql_url != null),
        .instance = instance,
        .cache_spill = limits.sqlite_cache_spill,
        .cache_kib = limits.sqlite_cache_kib,
        .found_schema_version = &found_schema_version,
        .identity_mismatch = &identity_mismatch,
        .migration_notice = .{ .context = &migration, .notify = StartupMigration.notify },
        .host_tool_set = if (!has_mcp) &tools.built_in_tool_set else null,
    };
    defer if (mysql_url) |url| url.wipe();
    const target: store_module.Target = if (mysql_url) |url|
        .{ .mysql = url.options() }
    else
        .{ .sqlite = lease.paths.database.slice() };
    const selector = if (mysql_url) |url| url.options().database else lease.paths.store_identity.slice();
    store_module.opening.openTarget(storage, io, target, selector, store_options) catch |err| {
        if (mysql_url == null) {
            if (err == error.WrongStoreVersion) {
                try reportWrongStoreVersion(lease.paths.store_identity.slice(), found_schema_version);
                if (diagnostics) |writer| writer.record("failed", "unsupported_store_version");
            } else if (err == error.StoreIdentityMismatch) {
                try reportStoreIdentityMismatch(identity_mismatch.saved_selector.slice(), lease.paths.store_identity.slice());
            }
        }
        return err;
    };
    lease.paths.store_identity.set(storage.storeId()) catch unreachable;
}

const StartupMigration = struct {
    diagnostics: ?*HostDiagnostics,

    fn notify(context: *anyopaque, event: store_module.MigrationNotice.Event) void {
        const self: *StartupMigration = @ptrCast(@alignCast(context));
        var message: [256]u8 = undefined;
        var detail: [32]u8 = undefined;
        const text, const phase, const format = switch (event) {
            .begin => |from| .{
                std.fmt.bufPrint(&message, "rui: backing up this Store and migrating it from format {d} to {d}; a large Store takes longer " ++ HostStartupWait.migrating_tag, .{ from, store_module.schema_version }) catch unreachable,
                "migrating",
                from,
            },
            .end => .{
                std.fmt.bufPrint(&message, "rui: Store migrated to format {d} " ++ HostStartupWait.migrated_tag, .{store_module.schema_version}) catch unreachable,
                "migrated",
                store_module.schema_version,
            },
        };
        _ = stderr.writeHeld(text);
        if (self.diagnostics) |writer| writer.record(phase, std.fmt.bufPrint(&detail, "format_{d}", .{format}) catch unreachable);
    }
};

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;

fn attemptStartup(root: []const u8, interface: ?[]const u8, kind: platform.Kind, tuning: Tuning) !void {
    const settings = try std.testing.allocator.create(host_settings.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    if (interface) |directory| {
        settings.interface.dir.anchored = false;
        try settings.interface.dir.text.set(directory);
    }
    if (kind == .mysql) {
        settings.store = .{ .mysql = .{} };
        var buffer: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buffer, "mysql://u:p@{s}/fixture.sock/db", .{root});
        try settings.store.mysql.url.bytes.set(std.testing.allocator, url);
    }
    settings.providers.entries = .{ .codex = null, .chatgpt = null, .openai = null };
    try host_settings.anchor(settings, root);
    var reason: start_report.Failure = undefined;
    const prepared = try host_settings.seal(settings, &reason);
    var failure: ?start_report.Failure = null;
    var lifetime: StartupLifetime = .{};
    const connected: providers.Connected = .{ .allocator = std.testing.allocator };
    try serve(std.testing.io, std.testing.allocator, root, prepared, &connected, tuning, &failure, &lifetime);
}

test "startup endpoint contention leaves SQLite unopened and its Store lease free" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |derived| {
        var tmp = try @import("socket_fixture.zig").Directory.init();
        defer tmp.cleanup();
        const root = tmp.root[0..tmp.root_len];
        var buffer: [platform.max_interface_directory_bytes]u8 = undefined;
        const interface = if (derived) try platform.interfaceFor(root, &buffer) else root;
        var holder = try claimEndpoint(io, interface);
        defer holder.retire() catch unreachable;
        var listener = try holder.listen(.{ .kernel_backlog = 1 });
        defer listener.deinit(io);
        try std.testing.expectError(error.RuntimeDirectoryInUse, attemptStartup(root, if (derived) null else interface, .sqlite, .{}));
        var lease = try platform.StoreLease.acquire(io, root);
        defer lease.release();
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "rui.sqlite3", .{}));
    }
}

test "startup endpoint is reclaimable after MySQL refusal before Store open" {
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    const too_long: [protocol.max_store_bytes + 1]u8 = @splat('x');
    try std.testing.expectError(error.SettingsInvalid, attemptStartup(root, root, .mysql, .{ .admitted_directory = &too_long }));
    try std.testing.expectEqual(host_endpoint.Occupancy.free, host_endpoint.occupancy(io, root));
    var next = try claimEndpoint(io, root);
    defer next.retire() catch unreachable;
    var listener = try next.listen(.{ .kernel_backlog = 1 });
    defer listener.deinit(io);
    try std.testing.expectError(error.RuntimeDirectoryInUse, attemptStartup(root, root, .mysql, .{}));
    try std.testing.expectEqual(host_endpoint.Occupancy.held, host_endpoint.occupancy(io, root));
    try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, (try tmp.dir.statFile(io, host_settings.socket_name, .{})).kind);
}

test "startup endpoint refusal on invalid SQLite database preserves the stale socket" {
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    try tmp.dir.createDir(io, "rui.sqlite3", .fromMode(0o700));
    var buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
    const address = try tmp.address(host_settings.socket_name, &buffer);
    var listener = try address.listen(io, .{});
    listener.deinit(io);
    try std.testing.expectError(error.InvalidStoreDatabase, attemptStartup(root, root, .sqlite, .{}));
    try std.testing.expectEqual(host_endpoint.Occupancy.free, host_endpoint.occupancy(io, root));
    try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, (try tmp.dir.statFile(io, host_settings.socket_name, .{})).kind);
}

test "migration notices reach the launcher while serve holds stderr custody" {
    var pipe: [2]c_int = undefined;
    if (std.c.pipe(&pipe) != 0) return error.SystemResources;
    defer for (pipe) |fd| {
        _ = std.c.close(fd);
    };
    const saved = std.c.dup(2);
    if (saved < 0 or std.c.dup2(pipe[1], 2) < 0) return error.TestUnexpectedResult;
    try std.testing.expect(stderr.tryExclude());
    var migration: StartupMigration = .{ .diagnostics = null };
    StartupMigration.notify(&migration, .{ .begin = store_module.schema_version - 1 });
    StartupMigration.notify(&migration, .end);
    stderr.release();
    _ = std.c.dup2(saved, 2);
    _ = std.c.close(saved);
    var buffer: [1024]u8 = undefined;
    const count = std.c.read(pipe[0], &buffer, buffer.len);
    try std.testing.expect(count > 0);
    const output = buffer[0..@intCast(count)];
    var wait = HostStartupWait.init(0);
    const begin_end = std.mem.indexOf(u8, output, HostStartupWait.migrating_tag).? + HostStartupWait.migrating_tag.len;
    wait.observe(output[0..begin_end], 1);
    try std.testing.expect(!wait.expired(HostStartupWait.readiness_ns * 10));
    wait.observe(output, HostStartupWait.readiness_ns * 10);
    try std.testing.expect(!wait.expired(HostStartupWait.readiness_ns * 10 + 1));
    try std.testing.expect(wait.expired(HostStartupWait.readiness_ns * 11));
}

noinline fn reportStoreIdentityMismatch(saved_selector: []const u8, actual_selector: []const u8) !void {
    var message: [2 * TerminalText.max_bytes_per_byte * protocol.max_store_bytes + 512]u8 = undefined;
    var output = std.Io.Writer.fixed(&message);
    try writeStoreIdentityMismatch(&output, saved_selector, actual_selector);
    const text = output.buffered();
    _ = rui_write_readiness(2, text.ptr, text.len);
}

fn writeStoreIdentityMismatch(output: *std.Io.Writer, saved_selector: []const u8, actual_selector: []const u8) !void {
    try output.writeAll("rui: SQLite Store identity mismatch.\nSaved original canonical folder: ");
    var saved_text: TerminalText = .{ .mode = .line };
    try saved_text.feed(output, saved_selector);
    try saved_text.finish(output);
    try output.writeAll("\nActual canonical folder: ");
    var actual_text: TerminalText = .{ .mode = .line };
    try actual_text.feed(output, actual_selector);
    try actual_text.finish(output);
    try output.writeAll("\nStop Hosts and preserve the complete Store. Restore the directory to its saved original canonical folder, or back up this Store and choose a fresh --store. A symlink at the old path does not restore canonical identity. No Store identity was changed.\n");
}

test "Store identity diagnostic fits startup forwarding at maximum escaped paths" {
    const path = @as([protocol.max_store_bytes]u8, @splat(1));
    var bytes: [2 * TerminalText.max_bytes_per_byte * protocol.max_store_bytes + 512]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    try writeStoreIdentityMismatch(&output, &path, &path);
    const text = output.buffered();
    try std.testing.expect(text.len < 8192);
    try std.testing.expectEqual(@as(usize, 2 * protocol.max_store_bytes), std.mem.count(u8, text, "\\x01"));
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 1) == null);
    try std.testing.expect(std.mem.endsWith(u8, text, "No Store identity was changed.\n"));
}

noinline fn reportWrongStoreVersion(store_path: []const u8, found_schema_version: u32) !void {
    var message: [4 * protocol.max_store_bytes + 512]u8 = undefined;
    var output = std.Io.Writer.fixed(&message);
    const reason = if (found_schema_version == store_module.schema_version)
        "unsupported or missing Store format metadata"
    else
        "unsupported Store format";
    try output.print("rui: {s} at ", .{reason});
    var path_text: TerminalText = .{ .mode = .line };
    try path_text.feed(&output, store_path);
    try path_text.finish(&output);
    try output.print(": found schema {d}, this build supports schema {d} (wire {s}). Use a compatible Rui build at the Store's original path, or back up this Store and choose a fresh Store with --store. No migration was performed; do not delete your saved work. See https://github.com/DivyanshGolyan/rui#start-fresh-after-a-store-format-change\n", .{
        found_schema_version, store_module.schema_version, protocol.wire_version,
    });
    const text = output.buffered();
    _ = rui_write_readiness(2, text.ptr, text.len);
}

noinline fn writeReadiness(
    paths: *const platform.Paths,
    instance: protocol.InstanceId,
    active_capacity: usize,
    intake_capacity: usize,
    descriptor_requirement: usize,
    descriptor_limit_text: []const u8,
    retention_capacity: usize,
    provider_enabled: bool,
) !void {
    var ready: protocol.DiagnosticBuffer = .{};
    const instance_hex = std.fmt.bytesToHex(instance, .lower);
    try ready.appendFmt("ready instance={s} store={s} socket={s} active_capacity={d} intake_capacity={d} descriptor_requirement={d} descriptor_limit={s} custody_record_bytes={d} execution_slot_bytes={d} model_preparation_bytes={d} scratch_limit_bytes={d} retention_entry_bytes={d} retention_capacity={d} bash_execution=enabled execution={s}", .{
        &instance_hex,
        paths.store_identity.slice(),
        paths.socket.slice(),
        active_capacity,
        intake_capacity,
        descriptor_requirement,
        descriptor_limit_text,
        @sizeOf(execution.CustodyRecord),
        @sizeOf(ExecutionSlot),
        @sizeOf(model_adapter.Preparation),
        scratch_limit_bytes,
        @sizeOf(output_retention.Entry),
        retention_capacity,
        if (provider_enabled) "enabled" else "unavailable",
    });
    if (provider_enabled) {
        try ready.appendFmt(" nghttp2={s} openssl={s}", .{ provider.nghttp2_version, provider.openssl_version });
    }
    try ready.append("\n");
    if (rui_write_readiness(1, ready.slice().ptr, ready.slice().len) != 0)
        return error.HostReadinessOutputUnavailable;
}

const Route = enum {
    host_info,
    host_stop,
    host_pause,
    configure,
    message,
    session_stop,
    session_archive,
    session_pin,
    session_retry,
    model_interruption,
    permission_decision,
    action_background,
    action_stop,
    action_publish,
    app_call_claim,
    app_call_result,
    history_import_begin,
    history_import_item,
    history_import_seal,
    observe,
    read_result,
    read_action,
    read_action_call_id,
    read_action_arguments,
    inspect,
    list_sessions,
    session_search,
    diagnostics,
    activity_page,
    activity_search,
    activity_content,
    public_parts,
    public_part_content,
    skill_suggestions,
    model_list,
    mcp_manage,
    tools_reload,
    tools_status,
    line,
    unsupported_control,

    fn commandKind(comptime self: Route) ?protocol.CommandKind {
        const name = @tagName(self);
        return if (@hasField(protocol.CommandKind, name)) @field(protocol.CommandKind, name) else null;
    }

    fn isControl(self: Route) bool {
        return switch (self) {
            .host_stop, .host_pause, .mcp_manage, .tools_reload, .unsupported_control => true,
            inline else => |route| if (comptime route.commandKind()) |command_kind|
                command_spec.spec(command_kind).is_control
            else
                false,
        };
    }

    fn admission(self: Route) intake_transitions.Admission.Class {
        if (self == .line) return .line;
        if (self.isControl()) return .control;
        return if (self == .host_info) .discovery else .ordinary;
    }

    fn atomicOnly(route: ?Route) bool {
        const known = route orelse return false;
        return known == .host_info or known == .host_stop or known == .host_pause or known == .tools_reload;
    }

    fn kind(self: Route) protocol.Kind {
        return switch (self) {
            .observe => .observe_command,
            .inspect => .inspect_session,
            .unsupported_control, .line => unreachable,
            inline else => |route| @field(protocol.Kind, @tagName(route)),
        };
    }
};
fn requestLimit(target: Route) u64 {
    return switch (target) {
        .host_info => protocol.max_host_info_request_bytes,
        .host_stop => protocol.max_host_stop_request_bytes,
        .host_pause => protocol.max_host_pause_request_bytes,
        .mcp_manage => protocol.shapeBytes(protocol.mcp_manage.request),
        .tools_reload => protocol.max_tools_reload_request_bytes,
        .session_search => protocol.max_session_search_request_bytes,
        .diagnostics => protocol.diagnostics_request.max_bytes,
        .action_publish => protocol.shapeBytes(protocol.action_publish_request),
        .app_call_claim => protocol.app_call_claim_request_bytes,
        .app_call_result => protocol.shapeBytes(protocol.app_call_result_request),
        .history_import_begin => protocol.shapeBytes(protocol.history_import_begin_request),
        .history_import_item => protocol.shapeBytes(protocol.history_import_item_request),
        .history_import_seal => protocol.shapeBytes(protocol.history_import_seal_request),
        inline else => |route| if (comptime route.commandKind()) |kind|
            if (command_spec.spec(kind).is_control) command_spec.spec(kind).Request.maxBytes(protocol).? else std.math.maxInt(u64)
        else
            std.math.maxInt(u64),
    };
}

test "command route projection preserves control classification" {
    inline for (comptime std.enums.values(Route)) |route| {
        const expected: ?protocol.CommandKind = switch (route) {
            .configure => .configure,
            .message => .message,
            .session_stop => .session_stop,
            .session_archive => .session_archive,
            .session_pin => .session_pin,
            .session_retry => .session_retry,
            .model_interruption => .model_interruption,
            .permission_decision => .permission_decision,
            .action_background => .action_background,
            .action_stop => .action_stop,
            else => null,
        };
        try std.testing.expectEqual(expected, comptime route.commandKind());
        const expected_control = switch (route) {
            .host_stop, .host_pause, .mcp_manage, .tools_reload, .unsupported_control, .session_stop, .session_archive, .session_pin, .session_retry, .model_interruption, .permission_decision, .action_background, .action_stop => true,
            else => false,
        };
        try std.testing.expectEqual(expected_control, route.isControl());
    }
}

const DropMode = server_replies.DropMode;
const Store = store_module.Store;
const Lifecycle = server_host.Lifecycle;
const Probes = server_host.Probes;

const profile_header = @import("profile_header.zig");

const Header = struct {
    profile_request: profile_header.Request = .{},
    route: Route,
    content_length: u64,
    environment_bytes: ?u64 = null,
    drop: DropMode = .none,
    instance: ?protocol.InstanceId = null,
    line_use: line_wire.Use = .interactive,
};

fn nextRequestNumber(requests: *std.atomic.Value(u64)) !u64 {
    var current = requests.load(.acquire);
    while (true) {
        if (current == std.math.maxInt(u64)) return error.RequestIdentityExhausted;
        current = requests.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) orelse
            return current;
    }
}

const HeaderReader = struct {
    fn parseRoute(request_line: []const u8) !Route {
        if (std.mem.eql(u8, request_line, "GET /v1/line HTTP/1.1")) return .line;
        var request_parts = std.mem.splitScalar(u8, request_line, ' ');
        if (!std.mem.eql(u8, request_parts.next() orelse return error.InvalidRequestLine, "POST")) {
            return error.InvalidMethod;
        }
        const path = request_parts.next() orelse return error.InvalidRequestLine;
        if (!std.mem.eql(u8, request_parts.next() orelse return error.InvalidRequestLine, "HTTP/1.1") or
            request_parts.next() != null)
        {
            return error.InvalidRequestLine;
        }
        inline for (comptime std.enums.values(protocol.CommandKind)) |kind| {
            if (std.mem.eql(u8, path, kind.route())) return @field(Route, @tagName(kind));
        }
        return if (std.mem.eql(u8, path, "/v1/host-info"))
            .host_info
        else if (std.mem.eql(u8, path, "/v1/control/host-stop"))
            .host_stop
        else if (std.mem.eql(u8, path, "/v1/control/host-pause"))
            .host_pause
        else if (std.mem.eql(u8, path, "/v1/action-publish"))
            .action_publish
        else if (std.mem.eql(u8, path, "/v1/app-call-claim"))
            .app_call_claim
        else if (std.mem.eql(u8, path, "/v1/app-call-result"))
            .app_call_result
        else if (std.mem.eql(u8, path, "/v1/history-import-begin"))
            .history_import_begin
        else if (std.mem.eql(u8, path, "/v1/history-import-item"))
            .history_import_item
        else if (std.mem.eql(u8, path, "/v1/history-import-seal"))
            .history_import_seal
        else if (std.mem.eql(u8, path, "/v1/observe-command"))
            .observe
        else if (std.mem.eql(u8, path, "/v1/read-result"))
            .read_result
        else if (std.mem.eql(u8, path, "/v1/read-action"))
            .read_action
        else if (std.mem.eql(u8, path, "/v1/read-action-call-id"))
            .read_action_call_id
        else if (std.mem.eql(u8, path, "/v1/read-action-arguments"))
            .read_action_arguments
        else if (std.mem.eql(u8, path, "/v1/inspect-session"))
            .inspect
        else if (std.mem.eql(u8, path, "/v1/list-sessions"))
            .list_sessions
        else if (std.mem.eql(u8, path, "/v1/diagnostics"))
            .diagnostics
        else if (std.mem.eql(u8, path, "/v1/session-search"))
            .session_search
        else if (std.mem.eql(u8, path, "/v1/activity-search"))
            .activity_search
        else if (std.mem.eql(u8, path, "/v1/activity-page"))
            .activity_page
        else if (std.mem.eql(u8, path, "/v1/activity-content"))
            .activity_content
        else if (std.mem.eql(u8, path, "/v1/public-parts"))
            .public_parts
        else if (std.mem.eql(u8, path, "/v1/public-part-content"))
            .public_part_content
        else if (std.mem.eql(u8, path, "/v1/skill-suggestions"))
            .skill_suggestions
        else if (std.mem.eql(u8, path, "/v1/model-list"))
            .model_list
        else if (std.mem.eql(u8, path, protocol.mcp_manage.path))
            .mcp_manage
        else if (std.mem.eql(u8, path, "/v1/control/tools-reload"))
            .tools_reload
        else if (std.mem.eql(u8, path, "/v1/tools-status"))
            .tools_status
        else if (std.mem.startsWith(u8, path, "/v1/control/"))
            .unsupported_control
        else
            error.UnknownRoute;
    }

    fn parseLineFields(bytes: []const u8) !Header {
        var fields = std.mem.splitSequence(u8, bytes, "\r\n");
        _ = fields.next() orelse return error.InvalidRequestLine;
        var upgrade_ok = false;
        var connection_ok = false;
        var wire_ok = false;
        var instance: ?protocol.InstanceId = null;
        var line_use: ?line_wire.Use = null;
        while (fields.next()) |field| {
            if (field.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, field, ':') orelse return error.InvalidHeader;
            const name = std.mem.trim(u8, field[0..colon], " \t");
            const value = std.mem.trim(u8, field[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Upgrade")) {
                if (upgrade_ok or !std.mem.eql(u8, value, "rui-line/1")) return error.InvalidUpgrade;
                upgrade_ok = true;
            } else if (std.ascii.eqlIgnoreCase(name, "Connection")) {
                var tokens = std.mem.splitScalar(u8, value, ',');
                while (tokens.next()) |token| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, token, " \t"), "Upgrade")) connection_ok = true;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "X-Rui-Wire-Version")) {
                wire_ok = std.mem.eql(u8, value, protocol.wire_version);
            } else if (std.ascii.eqlIgnoreCase(name, "X-Rui-Host-Instance")) {
                if (instance != null) return error.DuplicateHostInstance;
                instance = try protocol.parseInstanceId(value);
            } else if (std.ascii.eqlIgnoreCase(name, line_wire.use_header)) {
                if (line_use != null) return error.InvalidUpgrade;
                line_use = line_wire.parseUse(value) orelse return error.InvalidUpgrade;
            } else if (std.ascii.eqlIgnoreCase(name, "Content-Length") or std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                return error.InvalidUpgrade;
            }
        }
        if (!upgrade_ok or !connection_ok) return error.InvalidUpgrade;
        if (!wire_ok) return error.WrongWireVersion;
        return .{ .route = .line, .content_length = 0, .instance = instance, .line_use = line_use orelse .interactive };
    }

    fn parseFields(bytes: []const u8, route: Route) !Header {
        if (route == .line) return parseLineFields(bytes);
        var lines = std.mem.splitSequence(u8, bytes, "\r\n");
        _ = lines.next() orelse return error.InvalidRequestLine;
        var content_length: ?u64 = null;
        var wire_ok = false;
        var content_type_ok = false;
        var drop: DropMode = .none;
        var instance: ?protocol.InstanceId = null;
        var environment_bytes: ?u64 = null;
        var profile_request: profile_header.Request = .{};
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                if (content_length != null) return error.DuplicateContentLength;
                content_length = try std.fmt.parseInt(u64, value, 10);
            } else if (std.ascii.eqlIgnoreCase(name, "Content-Type")) {
                content_type_ok = protocol.isJsonContentType(value);
            } else if (std.ascii.eqlIgnoreCase(name, "X-Rui-Wire-Version")) {
                wire_ok = std.mem.eql(u8, value, protocol.wire_version);
            } else if (std.ascii.eqlIgnoreCase(name, "X-Rui-Environment-Bytes")) {
                if (environment_bytes != null) return error.InvalidEnvironment;
                environment_bytes = std.fmt.parseInt(u64, value, 10) catch return error.InvalidEnvironment;
            } else if (std.ascii.eqlIgnoreCase(name, "X-Rui-Host-Instance")) {
                if (instance != null) return error.DuplicateHostInstance;
                instance = try protocol.parseInstanceId(value);
            } else if (std.ascii.eqlIgnoreCase(name, profile_header.name)) {
                profile_request.receive(value);
            } else if (std.ascii.eqlIgnoreCase(name, @import("profile_memory.zig").header)) {
                profile_request.memory = std.mem.eql(u8, value, "1");
            } else if (std.ascii.eqlIgnoreCase(name, "X-Rui-Test-Drop-Reply")) {
                drop = if (std.mem.eql(u8, value, "before-admission"))
                    .before_admission
                else if (std.mem.eql(u8, value, "during-admission"))
                    .during_admission
                else if (std.mem.eql(u8, value, "after-commit"))
                    .after_commit
                else
                    return error.InvalidTestDropMode;
            } else if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                return error.TransferEncodingUnsupported;
            }
        }
        if (!wire_ok) return error.WrongWireVersion;
        if (!content_type_ok) return error.InvalidContentType;
        return .{
            .route = route,
            .content_length = content_length orelse return error.MissingContentLength,
            .environment_bytes = environment_bytes,
            .profile_request = profile_request,
            .drop = drop,
            .instance = instance,
        };
    }
};

test "a line upgrade takes its one route and refuses malformed upgrade headers" {
    try std.testing.expectEqual(Route.line, try HeaderReader.parseRoute("GET /v1/line HTTP/1.1"));
    try std.testing.expectError(error.InvalidMethod, HeaderReader.parseRoute("GET /v1/host-info HTTP/1.1"));
    const wire = "X-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n";
    const request = "GET /v1/line HTTP/1.1\r\n";
    const good = request ++ "Upgrade: rui-line/1\r\nConnection: keep-alive, Upgrade\r\n" ++ wire ++ "X-Rui-Host-Instance: " ++ "abababababababababababababababab" ++ "\r\n\r\n";
    const header = try HeaderReader.parseFields(good, .line);
    try std.testing.expectEqual(Route.line, header.route);
    try std.testing.expectEqual(@as(?protocol.InstanceId, @splat(0xab)), header.instance);
    try std.testing.expectEqual(line_wire.Use.interactive, header.line_use);
    const background = try HeaderReader.parseFields(request ++ "Upgrade: rui-line/1\r\nConnection: Upgrade\r\n" ++ wire ++ "X-Rui-Line-Use: background\r\n\r\n", .line);
    try std.testing.expectEqual(line_wire.Use.background, background.line_use);
    const refused = [_]struct { text: []const u8, err: anyerror }{
        .{ .text = request ++ "Connection: Upgrade\r\n" ++ wire ++ "\r\n", .err = error.InvalidUpgrade },
        .{ .text = request ++ "Upgrade: rui-line/2\r\nConnection: Upgrade\r\n" ++ wire ++ "\r\n", .err = error.InvalidUpgrade },
        .{ .text = request ++ "Upgrade: rui-line/1\r\nConnection: close\r\n" ++ wire ++ "\r\n", .err = error.InvalidUpgrade },
        .{ .text = request ++ "Upgrade: rui-line/1\r\nConnection: Upgrade\r\nContent-Length: 0\r\n" ++ wire ++ "\r\n", .err = error.InvalidUpgrade },
        .{ .text = request ++ "Upgrade: rui-line/1\r\nConnection: Upgrade\r\n\r\n", .err = error.WrongWireVersion },
        .{ .text = request ++ "Upgrade: rui-line/1\r\nConnection: Upgrade\r\n" ++ wire ++ "X-Rui-Line-Use: Background\r\n\r\n", .err = error.InvalidUpgrade },
        .{ .text = request ++ "Upgrade: rui-line/1\r\nConnection: Upgrade\r\n" ++ wire ++ "X-Rui-Line-Use: background\r\nX-Rui-Line-Use: interactive\r\n\r\n", .err = error.InvalidUpgrade },
        .{ .text = request ++ "Upgrade: rui-line/1\r\nConnection: Upgrade\r\n" ++ wire ++ "X-Rui-Host-Instance: ABC\r\n\r\n", .err = error.InvalidInstanceId },
    };
    for (refused) |case| try std.testing.expectError(case.err, HeaderReader.parseFields(case.text, .line));
}

const line_test_instance = "abababababababababababababababab";

fn linePair() ![2]c_int {
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
    for (sockets) |fd| try setNonblocking(fd);
    return sockets;
}

fn lineRequest(buffer: []u8, instance: []const u8, frame: []const u8) ![]const u8 {
    var length = (try std.fmt.bufPrint(buffer, "GET /v1/line HTTP/1.1\r\nUpgrade: rui-line/1\r\nConnection: Upgrade\r\nX-Rui-Wire-Version: {s}\r\nX-Rui-Host-Instance: {s}\r\n\r\n", .{ protocol.wire_version, instance })).len;
    if (frame.len != 0) {
        std.mem.writeInt(u32, buffer[length..][0..4], @intCast(frame.len), .big);
        @memcpy(buffer[length + 4 ..][0..frame.len], frame);
        length += 4 + frame.len;
    }
    return buffer[0..length];
}

fn drainPeer(fd: c_int, out: []u8) []u8 {
    var used: usize = 0;
    while (used < out.len) {
        const count = std.c.read(fd, out[used..].ptr, out.len - used);
        if (count <= 0) break;
        used += @intCast(count);
    }
    return out[0..used];
}

fn finishReply(exchange: *Intake.Exchange) !void {
    const reply = exchange.reply.?;
    var rounds: usize = 0;
    while (!(try reply.advance(exchange.fd))) : (rounds += 1) std.debug.assert(rounds < 8);
}

fn passLines(intake: *Intake, now_ms: u64) !void {
    intake.serveLineWake();
    intake.polls.clearRetainingCapacity();
    try intake.lines.appendPolls(intake.facts.allocator, &intake.polls, now_ms);
    _ = std.c.poll(intake.polls.items.ptr, @intCast(intake.polls.items.len), 0);
    intake.lines.service(intake.polls.items, now_ms);
    intake.lines.reap(now_ms);
}

fn sendRequest(fd: c_int, buffer: []u8, instance: []const u8, frame: []const u8) !void {
    const bytes = try lineRequest(buffer, instance, frame);
    try std.testing.expectEqual(bytes.len, @as(usize, @intCast(std.c.write(fd, bytes.ptr, bytes.len))));
}

const LineDispatchWait = struct {
    intake: *Intake,
    service_result: anyerror!void = {},

    fn run(host: *Fixture, state: *execution_owner.Execution, intake: *Intake) !void {
        var wait: LineDispatchWait = .{ .intake = intake };
        host.lifecycle.testing_wait = .{ .context = &wait, .run = service };
        defer host.lifecycle.testing_wait = null;
        var settings = server_execution.testing_parts.settingsOf(host);
        settings.catalog_url = .off;
        executionMain(server_execution.testing_parts.sharedOf(host), settings, state);
        return wait.service_result;
    }

    fn service(context: *anyopaque) void {
        const self: *LineDispatchWait = @ptrCast(@alignCast(context));
        self.intake.store.settle() catch return;
        self.service_result = passLines(self.intake, 0);
        _ = self.intake.lifecycle.advance(.ending);
    }
};

test "a line upgrades on the Host, takes its leftover watch, hears settled changes, and fails with the Host or the Store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    storage.instance = @splat(0xab);

    var lease: platform.StoreLease = .{ .io = std.testing.io, .paths = .{}, .store_dir = tmp.dir, .lock_file = null };
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage, .instance = @splat(0xab), .intake_capacity = descriptor_capacity.minimum_intake };
    var host_parts: TestParts = undefined;
    const wake = try linePair();
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    host_parts.attachWithWake(&host, &lease, wake[1]);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 0 }, &.{});
    host.retention = &retention;
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    intake.wake = wake;
    defer intake.polls.deinit(host.allocator);
    defer intake.exchanges.deinit(host.allocator);
    defer for (intake.exchanges.items) |exchange| {
        std.debug.assert(exchange.destroy());
    };
    intake.lines.attach(wake[1], product_defaults.line_capacity, null);
    defer intake.lines.deinit();
    intake.lines.subscribe(storage.commitSubscriber());
    defer line_intake.Pool.unsubscribe(storage.commitSubscriber());

    const pairs = [_][2]c_int{ try linePair(), try linePair(), try linePair(), try linePair(), try linePair(), try linePair() };
    defer for (pairs) |pair| {
        _ = std.c.close(pair[1]);
    };
    var request: [512]u8 = undefined;
    var sink: [1024]u8 = undefined;
    var wake_bytes: [16]u8 = undefined;

    var configure = try store_module.testingCompleteConfiguration("line-host-first", "", root, "model-a");
    _ = try storage.configure(&configure, .{});

    const watch_all = "{\"type\":\"watch\",\"sessions\":\"all\"}";
    try sendRequest(pairs[0][1], &request, line_test_instance, watch_all);
    try intake.accept(pairs[0][0]);
    intake.exchanges.items[0].read() catch |err| intake.exchanges.items[0].fail(err);
    try std.testing.expectEqual(@as(usize, 1), intake.lines.count);
    try passLines(&intake, 0);
    const opened = drainPeer(pairs[0][1], &sink);
    try std.testing.expect(std.mem.startsWith(u8, opened, "HTTP/1.1 101 Switching Protocols"));
    try std.testing.expect(std.mem.indexOf(u8, opened, "{\"type\":\"hello\"") != null);

    configure.key.set("line-host-second") catch unreachable;
    const second = (try storage.configure(&configure, .{})).accepted.session;
    const pending_sessions = pending: {
        const deferral = storage.queue().deferOnThisThread();
        defer deferral.end();
        configure.key.set("line-host-third") catch unreachable;
        const third = (try storage.configure(&configure, .{})).accepted.session;
        configure.key.set("line-host-fourth") catch unreachable;
        const fourth = (try storage.configure(&configure, .{})).accepted.session;

        const walks_before_commit = intake.lines.captures;
        try passLines(&intake, 0);
        try std.testing.expectEqual(walks_before_commit + 1, intake.lines.captures);
        const changed = drainPeer(pairs[0][1], &sink);
        try std.testing.expect(std.mem.indexOf(u8, changed, "{\"type\":\"changed\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, changed, second.slice()) != null);
        try std.testing.expect(std.mem.indexOf(u8, changed, third.slice()) == null);
        try std.testing.expect(std.mem.indexOf(u8, changed, fourth.slice()) == null);

        try sendRequest(pairs[4][1], &request, line_test_instance, watch_all);
        try intake.accept(pairs[4][0]);
        const late = intake.exchanges.items[intake.exchanges.items.len - 1];
        late.read() catch |err| late.fail(err);
        try passLines(&intake, 0);
        const late_open = drainPeer(pairs[4][1], &sink);
        try std.testing.expect(std.mem.startsWith(u8, late_open, "HTTP/1.1 101"));
        try std.testing.expect(std.mem.indexOf(u8, late_open, "{\"type\":\"changed\"") == null);

        break :pending [2]@TypeOf(second){ third, fourth };
    };

    try LineDispatchWait.run(&host, &execution_state, &intake);
    for ([_]c_int{ pairs[0][1], pairs[4][1] }) |peer| {
        const settled = drainPeer(peer, &sink);
        try std.testing.expect(std.mem.indexOf(u8, settled, "{\"type\":\"changed\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, settled, second.slice()) == null);
        for (pending_sessions) |session| {
            try std.testing.expect(std.mem.indexOf(u8, settled, session.slice()) != null);
        }
    }

    try passLines(&intake, 0);
    try std.testing.expectEqual(@as(usize, 0), drainPeer(pairs[0][1], &sink).len);
    try std.testing.expectEqual(@as(usize, 0), drainPeer(wake[0], &wake_bytes).len);
    const walks = intake.lines.captures;
    try passLines(&intake, 0);
    try std.testing.expectEqual(walks, intake.lines.captures);

    try sendRequest(pairs[1][1], &request, "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd", "");
    try intake.accept(pairs[1][0]);
    const mismatch = intake.exchanges.items[intake.exchanges.items.len - 1];
    mismatch.read() catch |err| mismatch.fail(err);
    try finishReply(mismatch);
    try std.testing.expect(std.mem.startsWith(u8, drainPeer(pairs[1][1], &sink), "HTTP/1.1 409"));
    try std.testing.expectEqual(@as(usize, 2), intake.lines.count);

    _ = host.lifecycle.advance(.stopping);
    try sendRequest(pairs[2][1], &request, line_test_instance, "");
    try intake.accept(pairs[2][0]);
    const stopping = intake.exchanges.items[intake.exchanges.items.len - 1];
    stopping.read() catch |err| stopping.fail(err);
    try finishReply(stopping);
    try std.testing.expect(std.mem.startsWith(u8, drainPeer(pairs[2][1], &sink), "HTTP/1.1 503"));
    try passLines(&intake, 0);
    try std.testing.expect(std.mem.indexOf(u8, drainPeer(pairs[0][1], &sink), "{\"type\":\"failed\",\"code\":\"host_stopping\"}") != null);
    try std.testing.expectEqual(@as(usize, 0), intake.lines.count);

    host_parts.attachWithWake(&host, &lease, wake[1]);
    try sendRequest(pairs[5][1], &request, line_test_instance, watch_all);
    try intake.accept(pairs[5][0]);
    const watching_failure = intake.exchanges.items[intake.exchanges.items.len - 1];
    watching_failure.read() catch |err| watching_failure.fail(err);
    try passLines(&intake, 0);
    try std.testing.expect(std.mem.startsWith(u8, drainPeer(pairs[5][1], &sink), "HTTP/1.1 101"));
    const pending = pending: {
        const deferral = storage.queue().deferOnThisThread();
        defer deferral.end();
        configure.key.set("line-host-sync-failure") catch unreachable;
        break :pending (try storage.configure(&configure, .{})).accepted.session;
    };
    {
        var fault: store_module.testing.TestingWalSyncFault = undefined;
        try fault.arm(&storage);
        defer fault.disarm();
        try LineDispatchWait.run(&host, &execution_state, &intake);
    }
    var wake_poll = [_]std.posix.pollfd{.{ .fd = wake[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&wake_poll, wake_poll.len, 0));
    try std.testing.expect(wake_poll[0].revents & std.posix.POLL.IN != 0);
    try passLines(&intake, 0);
    const failed = drainPeer(pairs[5][1], &sink);
    try std.testing.expect(std.mem.indexOf(u8, failed, "{\"type\":\"failed\",\"code\":\"store_failed\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed, pending.slice()) == null);
    try sendRequest(pairs[3][1], &request, line_test_instance, "");
    try intake.accept(pairs[3][0]);
    const fenced = intake.exchanges.items[intake.exchanges.items.len - 1];
    fenced.read() catch |err| fenced.fail(err);
    try finishReply(fenced);
    const refused = drainPeer(pairs[3][1], &sink);
    try std.testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 500"));
    try std.testing.expect(std.mem.indexOf(u8, refused, "canonical_store_failure") != null);
}

test "canonical failure classifier accepts every production mutation failure envelope" {
    const protocol_reply = @import("protocol_reply.zig");
    inline for (comptime std.meta.tags(command_spec.CommandKind)) |kind| {
        const render = host_reply.renderMutationReply(kind);
        const Subject = @typeInfo(@TypeOf(render)).@"fn".param_types[1].?;
        var response = protocol.ResponseBuffer{};
        try response.render(render, .{ std.mem.zeroes(Subject), .infrastructure_failure });
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"canonical_store_failure\"}", response.slice());
        try std.testing.expectError(error.CanonicalStoreFailure, protocol_reply.checkCanonicalFailure(.{ .status = 500, .body = response.slice() }));
    }
}

test "initial Message reply binds its allocated Session and original input before exposing acceptance" {
    const protocol_reply = @import("protocol_reply.zig");
    const content: store_module.ContentReference = .{ .length = 9, .digest = protocol.contentDigest("seven\nµ!") };
    const configuration: @import("creation_receipt.zig").Configuration = .{
        .connection = @import("connection.zig").Name.parse("codex").?,
        .model = try .from("model-a"),
        .reasoning_effort = null,
        .workspace = try .from("/workspace"),
        .tools = .{},
        .loaded_tools = .{},
        .permission_mode = .ask,
        .compaction_trigger = null,
    };
    var allocated: protocol.Bounded(protocol.max_session_bytes) = .{};
    try allocated.set("k7m2qx");
    var response: protocol.ResponseBuffer = .{};
    try response.render(host_reply.renderMessageReply, .{ "", store_module.MessageReply{ .accepted = .{
        .replayed = true,
        .admission_id = 17,
        .configuration = &configuration,
        .content = .{ .text = content },
        .session = allocated,
    } } });
    const target: protocol_reply.MutationTarget = .{ .message = .{ .bytes = content.length, .digest = content.digest, .creates_session = true } };
    const reply = protocol_reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "", target);
    try std.testing.expect(reply.isAccepted());
    try std.testing.expectEqualStrings("k7m2qx", reply.context.session.slice());
    try std.testing.expectError(error.RequestBindingMismatch, protocol_reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "111111", target).answer);
    var changed = target;
    changed.message.digest[0] ^= 1;
    try std.testing.expectError(error.RequestBindingMismatch, protocol_reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "", changed).answer);
    response = .{};
    try allocated.set("BAD-ID");
    try response.render(host_reply.renderMessageReply, .{ "", store_module.MessageReply{ .accepted = .{
        .replayed = true,
        .admission_id = 17,
        .configuration = &configuration,
        .content = .{ .text = content },
        .session = allocated,
    } } });
    try std.testing.expectError(error.RequestBindingMismatch, protocol_reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "", target).answer);
}

fn adoptRequestForTest(exchange: *Intake.Exchange, io: std.Io, allocator: std.mem.Allocator, request: wire_request.Request) !void {
    const ingress = try allocator.create(wire_request.Ingress);
    ingress.init(allocator, .{
        .io = io,
        .content_length = 0,
        .scratch_path = "",
        .request_number = 0,
        .retained_scratch = &exchange.retained_scratch,
    });
    ingress.request = request;
    exchange.ingress = ingress;
    exchange.request = &ingress.request;
}

test "inline skills binding under heap exhaustion answers 503 without key admission or Host fencing" {
    const skills = @import("skills.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const file = try tmp.dir.createFile(std.testing.io, "SKILL.md", .{});
    try file.writeStreamingAll(std.testing.io, &@as([512]u8, @splat('x')));
    file.close(std.testing.io);
    var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/SKILL.md", .{root});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var entries: [65]skills.Entry = undefined;
    entries[0] = .{ .name = "demo", .description = "Metadata", .path = path };
    var names: [64][6]u8 = undefined;
    const description = @as([1024]u8, @splat('d'));
    for (entries[1..], &names, 0..) |*entry, *name, index| {
        _ = try std.fmt.bufPrint(name, "pad-{d:0>2}", .{index});
        entry.* = .{ .name = name, .description = &description, .path = "/never-read" };
    }
    const initial = try skills.initialCatalog(arena.allocator(), .{ .entries = &entries });
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/pressure.sqlite", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, database, root);
    defer storage.close() catch unreachable;
    const configure = try store_module.testingCompleteConfiguration("pressure-config", "", root, "model-a");
    const configured = try storage.configureWithInitialSkills(&configure, null, &.{ .ready = .{ .encoded = initial.encoded, .instruction = initial.instruction } }, .{});
    try std.testing.expect(configured == .accepted);
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    const text = "prompt /demo";
    var command: wire_request.MessageCommand = .{ .session = configured.accepted.session, .text = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) } };
    try command.key.set("pressure-key");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var oom_offer = try SessionEnvironments.Offer.init(std.testing.allocator, 0);
        failing = .init(std.testing.allocator, .{ .fail_index = fail_index });
        host.allocator = failing.allocator();
        var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        const result = Replies.submitMessage(&replies, &command, &oom_offer, null);
        host.allocator = std.testing.allocator;
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
        if (!failing.has_induced_failure) break;
        try std.testing.expectError(error.OutOfMemory, result);
        try std.testing.expect(!try storage.commandExists(command.key.slice()));
    }
    try std.testing.expect(fail_index > 2);
    try std.testing.expect(try storage.commandExists(command.key.slice()));
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    const accepted_at = nowNs(std.testing.io);
    var exchange = Intake.Exchange{ .owner = &intake, .fd = -1, .accepted_at_ns = accepted_at, .deadline = @as(i128, accepted_at) + 10 * std.time.ns_per_s };
    defer if (exchange.reply) |reply| {
        reply.deinit();
        host.allocator.destroy(reply);
    };
    exchange.fail(error.OutOfMemory);
    const sent = try sentReplyWire(std.testing.io, std.testing.allocator, exchange.reply.?);
    defer std.testing.allocator.free(sent);
    try std.testing.expect(std.mem.startsWith(u8, sent, "HTTP/1.1 503 "));
    host.allocator = failing.allocator();
    replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    try std.testing.expectError(error.OutOfMemory, Replies.readSkillSuggestions(&replies, std.testing.allocator, .{ .session = configured.accepted.session.slice() }, ""));
    host.allocator = std.testing.allocator;
    try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
    replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    try std.testing.expectError(error.OutOfMemory, Replies.readSkillSuggestions(&replies, failing.allocator(), .{ .session = configured.accepted.session.slice() }, ""));
    try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
    replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var preview = try Replies.readSkillSuggestions(&replies, std.testing.allocator, .{ .session = configured.accepted.session.slice() }, "");
    defer preview.deinit(std.testing.allocator);
    try std.testing.expectEqual(@import("skill_suggestions.zig").capacity, preview.entries.len);
    try std.testing.expectEqual(entries.len, preview.total);
    var retry_offer = try SessionEnvironments.Offer.init(std.testing.allocator, 0);
    replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    const accepted = try Replies.submitMessage(&replies, &command, &retry_offer, null);
    try std.testing.expect(accepted == .accepted and accepted.accepted.replayed);
    try std.testing.expectEqual(@as(u64, text.len), accepted.accepted.content.text.length);
    try std.testing.expect(host.lifecycle.launchAllowed() and !storage.isFenced());
    var reload: wire_request.ConfigureCommand = .{ .session = configured.accepted.session, .reload_skills = true };
    try reload.key.set("pressure-reload");
    fail_index = 0;
    while (true) : (fail_index += 1) {
        failing = .init(std.testing.allocator, .{ .fail_index = fail_index });
        host.allocator = failing.allocator();
        replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        const result = Replies.submitConfigure(&replies, &reload, null);
        host.allocator = std.testing.allocator;
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
        if (!failing.has_induced_failure) {
            try std.testing.expectEqual(protocol.SkillsReloadStatus.reloaded, (try result).accepted.skills.?);
            break;
        }
        try std.testing.expectError(error.OutOfMemory, result);
        try std.testing.expect(!try storage.commandExists(reload.key.slice()));
    }
    try std.testing.expect(fail_index > 2);
    try store_module.testingFailReadsOf(&storage, "session");
    replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    try std.testing.expectError(error.CanonicalStoreFailure, Replies.readSkillSuggestions(&replies, std.testing.allocator, .{ .session = configured.accepted.session.slice() }, ""));
    try std.testing.expect(storage.isFenced() and !host.lifecycle.launchAllowed());
}

test "discovery identity exhaustion cannot start a new error delivery budget" {
    const Clock = struct {
        var fd: std.posix.fd_t = undefined;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            var descriptors = [_]std.c.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const available = std.c.poll(&descriptors, descriptors.len, 0);
            std.debug.assert(available >= 0);
            return .fromNanoseconds(if (available > 0) 0 else 10 * std.time.ns_per_s);
        }
    };
    var sockets: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
    defer _ = std.c.close(sockets[1]);
    const header = "POST /v1/host-info HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: 0\r\n\r\n";
    try writeAll(std.testing.io, sockets[1], header);
    Clock.fd = sockets[0];
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var host = try Fixture.intake(io, undefined);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    test_owner.requests.store(std.math.maxInt(u64), .release);
    const exchange = try host.allocator.create(Intake.Exchange);
    exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = 10 * std.time.ns_per_s };
    defer std.debug.assert(exchange.destroy());
    try std.testing.expectError(error.RequestIdentityExhausted, exchange.read());
    exchange.fail(error.RequestIdentityExhausted);
    try std.testing.expectError(error.ExchangeDeadlineExceeded, exchange.reply.?.advance(sockets[0]));
    const nonblocking: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(sockets[1], std.c.F.SETFL, nonblocking));
    var response: [512]u8 = undefined;
    try std.testing.expectEqual(@as(isize, -1), std.c.read(sockets[1], &response, response.len));
    try std.testing.expectEqual(std.posix.E.AGAIN, std.posix.errno(@as(isize, -1)));
}

test "message observation renders Host state binding live work and persistent recovery byte exactly" {
    const zero_digest = "0000000000000000000000000000000000000000000000000000000000000000";
    const full_digest = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    const head = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\",\"delta\":\"full\",\"since\":null,\"observation\":{";
    const accepted = head ++ "\"status\":\"accepted\",\"kind\":\"message\",\"target\":\"s\",\"state\":\"";
    const input = ",\"input\":{\"type\":\"text\",\"bytes\":\"3\",\"sha256\":\"" ++ zero_digest ++ "\"}";
    const queue = ",\"queue\":{\"admission\":\"1\",\"admitted_at\":\"11\"}";
    const binding = ",\"binding\":{\"turn\":\"2\",\"operation\":\"3\",\"attempt\":\"4\"}";
    const recovery = ",\"recovery\":{\"unknown_outcomes\":[{\"action\":\"8\",\"operation\":\"3\",\"call\":\"1\",\"description\":null,\"at\":\"12\"}],\"more\":false}";
    const Expect = struct {
        fn rendered(observation: *const store_module.CommandObservation, expected: []const u8) !void {
            var response: protocol.CommandObservationBuffer = .{};
            try response.render(host_reply.renderFullCommandObservation, .{ "k", observation, null });
            try std.testing.expectEqualStrings(expected, response.slice());
        }
    };
    var rejected = store_module.CommandObservation{ .status = .rejected, .kind = .{ .message = null } };
    try rejected.target.set("s");
    try rejected.code.set("unknown_session");
    try Expect.rendered(&rejected, head ++ "\"status\":\"rejected\",\"kind\":\"message\",\"target\":\"s\",\"code\":\"unknown_session\",\"state\":\"rejected\"}}");

    const content = store_module.ContentReference{ .length = 3, .digest = @splat(0) };
    const bound = store_module.AttemptBinding{ .session = "abcdef".*, .turn_id = 2, .operation_id = 3, .attempt_ordinal = 4 };
    var observation = store_module.CommandObservation{ .status = .accepted, .kind = .{ .message = .{
        .content = .{ .value = .{ .text = content } },
        .queue = .{ .admission_id = 1, .state = .queued },
        .admitted_at = 11,
        .work = .{ .state = .{ .pending = .{ .since = 10 } } },
    } } };
    try observation.target.set("s");
    const message = &observation.kind.message.?;
    try Expect.rendered(&observation, accepted ++ "queued\"" ++ input ++ queue ++ ",\"work\":{\"state\":{\"kind\":\"pending\",\"since\":\"10\"},\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null,\"retry_offer\":null}}}}");
    message.work = .{ .state = .{ .approval = .{ .since = 10 } }, .first_action = 7 };
    try Expect.rendered(&observation, accepted ++ "waiting_for_permission\"" ++ input ++ queue ++ ",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"10\"},\"first_action\":\"7\",\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null,\"retry_offer\":null}}}}");
    message.queue.?.state = .{ .processing = bound };
    message.work = .{ .state = .{ .working = .{ .since = 10 } } };
    message.recovery.count = 1;
    message.recovery.calls[0] = .{ .action_id = 8, .operation_id = 3, .call = 1, .at = 12 };
    try Expect.rendered(&observation, accepted ++ "processing\"" ++ input ++ queue ++ binding ++ ",\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"10\"},\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null,\"retry_offer\":null}}" ++ recovery ++ "}}");
    message.queue.?.state = .{ .completed = .{ .binding = bound, .answer = .{ .length = 6, .digest = @splat(0xff) } } };
    try Expect.rendered(&observation, accepted ++ "completed\"" ++ input ++ queue ++ binding ++ ",\"result\":{\"status\":\"completed\",\"text\":{\"type\":\"text\",\"bytes\":\"6\",\"sha256\":\"" ++ full_digest ++ "\"}}" ++ recovery ++ "}}");
    message.content = .unavailable;
    message.queue.?.state = .{ .completed = .{ .binding = bound, .answer = null } };
    try Expect.rendered(&observation, accepted ++ "completed\",\"input\":{\"type\":\"unavailable\"}" ++ queue ++ binding ++ ",\"result\":{\"status\":\"completed\",\"text\":{\"type\":\"unavailable\"}}" ++ recovery ++ "}}");
    message.content = .{ .value = .{ .text = content } };
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    try code.set("provider_http_422");
    message.queue.?.state = .{ .failed = .{ .binding = bound, .code = code } };
    try Expect.rendered(&observation, accepted ++ "failed\"" ++ input ++ queue ++ binding ++ ",\"result\":{\"status\":\"failed\",\"code\":\"provider_http_422\"}" ++ recovery ++ "}}");
    try code.set("cancelled");
    message.queue.?.state = .{ .cancelled = .{ .binding = bound, .code = code } };
    try Expect.rendered(&observation, accepted ++ "cancelled\"" ++ input ++ queue ++ binding ++ ",\"result\":{\"status\":\"cancelled\",\"code\":\"cancelled\"}" ++ recovery ++ "}}");
    message.queue.?.state = .{ .excluded = .{ .code = code } };
    message.recovery.count = 0;
    try Expect.rendered(&observation, accepted ++ "cancelled\"" ++ input ++ queue ++ ",\"result\":{\"status\":\"cancelled\",\"code\":\"cancelled\"}}}");
}

test "activity page both unchanged tiers render byte exactly with independent reservations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    storage.instance = @splat(0xab);
    var configure = try store_module.testingCompleteConfiguration("page-tier-create", "", root, "model-a");
    const session = (try storage.configure(&configure, .{})).accepted.session;
    var request: protocol.ActivityPage = .{};
    try request.session.set(session.slice());
    const page = try std.testing.allocator.create(protocol.ActivityFacts);
    defer std.testing.allocator.destroy(page);
    try storage.activityPage(&request, page);
    try std.testing.expect(!page.not_modified);
    try std.testing.expectEqual(activity_reply.max_page_bytes, host_reply.activityPageBytes(page));
    request.position = page.end;
    request.since = page.token.?;
    for (0..2) |tier| {
        if (tier == 1) {
            try configure.key.set("page-tier-sibling");
            try std.testing.expect(try storage.configure(&configure, .{}) == .accepted);
        }
        try storage.activityPage(&request, page);
        try std.testing.expect(page.not_modified);
        var bytes: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try host_reply.renderActivityPage(.{ .writer = &writer }, page);
        var expected: [256]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"activity_page\",\"delta\":\"not_modified\",\"since\":\"abababababababababababababababab.{d}.{s}\"}}", .{ storage.commitGeneration(), session.slice() }), writer.buffered());
        try std.testing.expectEqual(protocol.shapeBytes(activity_reply.page_reply.unchanged), host_reply.activityPageBytes(page));
        try std.testing.expect(host_reply.activityPageBytes(page) < activity_reply.max_page_bytes);
    }
}

test "command observation full and both unchanged tiers render byte exactly with independent reservations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    storage.instance = @splat(0xab);
    var configure = try store_module.testingCompleteConfiguration("tier-create", "", root, "model-a");
    const configured = try storage.configure(&configure, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    var observed: store_module.Observed = undefined;
    try storage.observeCommand("tier-create", null, &observed);
    const first = observed.full.token.?;
    const Expect = struct {
        fn full(value: *const store_module.Observed, id: []const u8, generation: u64) !void {
            var response: protocol.CommandObservationBuffer = .{};
            try response.render(host_reply.renderCommandObservation, .{ "tier-create", value });
            var expected: [1024]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"tier-create\",\"delta\":\"full\",\"since\":\"abababababababababababababababab.{d}.{s}\",\"observation\":{{\"status\":\"accepted\",\"kind\":\"configure\",\"target\":\"{s}\",\"revision\":\"1\",\"created\":true}}}}", .{ generation, id, id }), response.slice());
            try std.testing.expectEqual(protocol.command_observation_reply.maxBytes(.configure), host_reply.commandObservationBytes(value));
        }
        fn unchanged(value: *const store_module.Observed, id: []const u8, generation: u64) !void {
            var response: protocol.CommandObservationBuffer = .{};
            try response.render(host_reply.renderCommandObservation, .{ "tier-create", value });
            var expected: [256]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"tier-create\",\"delta\":\"not_modified\",\"since\":\"abababababababababababababababab.{d}.{s}\"}}", .{ generation, id }), response.slice());
            try std.testing.expectEqual(protocol.shapeBytes(protocol.command_observation_reply.not_modified), host_reply.commandObservationBytes(value));
            try std.testing.expect(host_reply.commandObservationBytes(value) < protocol.command_observation_reply.max_bytes);
        }
    };
    try Expect.full(&observed, session.slice(), first.generation);
    try storage.observeCommand("tier-create", first, &observed);
    try Expect.unchanged(&observed, session.slice(), first.generation);
    try configure.key.set("tier-sibling");
    try std.testing.expect(try storage.configure(&configure, .{}) == .accepted);
    try storage.observeCommand("tier-create", first, &observed);
    try std.testing.expect(observed.not_modified.generation > first.generation);
    try Expect.unchanged(&observed, session.slice(), storage.commitGeneration());
    const sibling = observed.not_modified;
    var update: wire_request.ConfigureCommand = .{};
    try update.key.set("tier-update");
    try update.session.set(session.slice());
    update.configuration.label.state = .value;
    try update.configuration.label.value.set("changed");
    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    try storage.observeCommand("tier-create", sibling, &observed);
    try Expect.full(&observed, session.slice(), storage.commitGeneration());
    try storage.observeCommand("absent", null, &observed);
    var absent: protocol.CommandObservationBuffer = .{};
    try absent.render(host_reply.renderCommandObservation, .{ "absent", &observed });
    try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"absent\",\"delta\":\"full\",\"since\":null,\"observation\":{\"status\":\"absent\"}}", absent.slice());
    try std.testing.expectEqual(protocol.shapeBytes(protocol.command_observation_reply.absent), host_reply.commandObservationBytes(&observed));
}

test "Message observation work and recovery fit their exchange-owned response bound" {
    try std.testing.expectEqual(
        protocol.shapeBytes(protocol.command_observation_reply.work_base) + protocol.shapeBytes(protocol.SessionWork.extra_fields) + "}".len,
        protocol.shapeBytes(protocol.command_observation_reply.work),
    );
    const max = std.math.maxInt(u64);
    const escaped_key = @as([protocol.max_key_bytes]u8, @splat(1));
    const escaped_session = @as([protocol.max_session_bytes]u8, @splat(1));
    var description: protocol.Bounded(protocol.max_tool_description_bytes) = .{};
    try description.set(&@as([protocol.max_tool_description_bytes]u8, @splat(1)));
    var bash_description: protocol.Bounded(protocol.session_work.max_description_bytes) = .{};
    try bash_description.set(&@as([protocol.session_work.max_description_bytes]u8, @splat(1)));
    var observation = store_module.CommandObservation{ .status = .accepted, .kind = .{ .message = .{
        .content = .{ .value = .{ .parts = .{
            .identity = .{ .length = max, .digest = @splat(0xff) },
            .owner = .{ .message = max },
        } } },
        .queue = .{ .admission_id = max, .state = .{ .processing = .{ .session = "abcdef".*, .turn_id = max, .operation_id = max, .attempt_ordinal = max } } },
        .admitted_at = max,
        .work = .{ .state = .{ .bash = .{ .since = max, .call = max, .description = bash_description, .running = max, .approvals = max } }, .first_action = max, .actions = .{ .stop = false, .interrupt = .{ .turn = max, .operation = max }, .decide = max, .retry_offer = max } },
    } } };
    try observation.target.set(&escaped_session);
    observation.kind.message.?.recovery.count = protocol.message_recovery_limit;
    for (&observation.kind.message.?.recovery.calls) |*call| call.* = .{ .action_id = max, .operation_id = max, .call = max, .description = description, .at = max };
    var response: protocol.CommandObservationBuffer = .{};
    try response.render(host_reply.renderFullCommandObservation, .{ &escaped_key, &observation, &@as([change_ring.SessionToken.max_bytes]u8, @splat(1)) });
    try std.testing.expectEqual(protocol.command_observation_reply.maxBytes(.message) - protocol.shapeBytes(protocol.command_observation_reply.code), response.len);
}

test "MCP rejection diagnostics fit the protocol-owned response bound" {
    try std.testing.expect(protocol.configuration_reply.max_bytes <= protocol.max_response_bytes);
    try std.testing.expect(protocol.message_reply.max_bytes <= protocol.max_response_bytes);
    var host_tool_set = tools.built_in_tool_set;
    host_tool_set.configured_servers = &.{"notes"};
    var response: protocol.ResponseBuffer = .{};
    try response.render(host_reply.renderMessageReply, .{ "", store_module.MessageReply{ .rejected = .{
        .replayed = false,
        .code = .mcp_server_unavailable,
        .message = host_tool_set.missingTool("lookup"),
        .content = .{ .length = 4, .digest = protocol.contentDigest("task") },
    } } });
    try std.testing.expect(std.mem.indexOf(u8, response.slice(), "MCP server notes is unavailable and may provide it") != null);
}

test "control response variants fit exact worst-case JSON bounds" {
    const escaped_session = @as([protocol.max_session_bytes]u8, @splat(1));
    const escaped_key = @as([protocol.max_key_bytes]u8, @splat(1));
    const escaped_code = @as([protocol.max_code_bytes]u8, @splat(1));
    const observation_shapes = protocol.command_observation_reply;
    const observationBytes = struct {
        fn bytes(comptime kind: protocol.CommandKind, comptime parts: anytype) usize {
            var total = protocol.shapeBytes(observation_shapes.head(kind)) + protocol.shapeBytes(observation_shapes.tail);
            inline for (parts) |part| total += protocol.shapeBytes(part);
            return total;
        }
    }.bytes;
    var stop_command: protocol.SessionStopCommand = .{};
    try stop_command.session.set(&escaped_session);
    var interruption_command: protocol.ModelInterruptionCommand = .{
        .turn_id = std.math.maxInt(u64),
        .operation_id = std.math.maxInt(u64),
    };
    try interruption_command.session.set(&escaped_session);

    const Cases = struct {
        fn expectStop(
            command: *const protocol.SessionStopCommand,
            result: store_module.SessionStopReply,
            expected: usize,
        ) !void {
            var response: protocol.ResponseBuffer = .{};
            try response.render(host_reply.renderMutationReply(.session_stop), .{ command.session.slice(), result });
            try std.testing.expectEqual(expected, response.len);
        }

        fn expectInterruption(
            command: *const protocol.ModelInterruptionCommand,
            result: store_module.ModelInterruptionReply,
            expected: usize,
        ) !void {
            var response: protocol.ResponseBuffer = .{};
            try response.render(host_reply.renderMutationReply(.model_interruption), .{ store_module.ModelInterruptionTarget{ .session = command.session, .turn_id = command.turn_id, .operation_id = command.operation_id }, result });
            try std.testing.expectEqual(expected, response.len);
        }

        fn expectObservation(
            key: []const u8,
            observation: store_module.CommandObservation,
            expected: usize,
        ) !void {
            var response: protocol.CommandObservationBuffer = .{};
            try response.render(host_reply.renderFullCommandObservation, .{ key, &observation, &@as([change_ring.SessionToken.max_bytes]u8, @splat(1)) });
            try std.testing.expectEqual(expected, response.len);
        }
    };

    try Cases.expectStop(&stop_command, .{ .accepted = .{
        .replayed = false,
        .selection = .{
            .selected_turn_id = std.math.maxInt(u64),
            .admission_cutoff = std.math.maxInt(u64),
        },
        .completion = .completed,
    } }, protocol.shapeBytes(protocol.session_stop_reply.accepted));
    var pending_response: protocol.ResponseBuffer = .{};
    try pending_response.render(host_reply.renderMutationReply(.session_stop), .{ stop_command.session.slice(), store_module.SessionStopReply{ .accepted = .{
        .replayed = false,
        .selection = .{
            .selected_turn_id = std.math.maxInt(u64),
            .admission_cutoff = std.math.maxInt(u64),
        },
        .completion = .pending,
    } } });
    try std.testing.expect(std.mem.endsWith(
        u8,
        pending_response.slice(),
        "\"completion\":{\"status\":\"pending\"}}",
    ));
    try Cases.expectStop(&stop_command, .{ .rejected = .{
        .replayed = false,
        .code = .invalid_session_reference,
    } }, protocol.shapeBytes(protocol.session_stop_reply.rejected));
    try Cases.expectStop(&stop_command, .conflict, protocol.shapeBytes(protocol.session_stop_reply.conflict));
    const canonical_error = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"invocation_error\",\"code\":\"canonical_store_failure\"}";
    try Cases.expectStop(
        &stop_command,
        .infrastructure_failure,
        canonical_error.len,
    );

    try Cases.expectInterruption(
        &interruption_command,
        .{ .accepted = .{ .replayed = false } },
        protocol.shapeBytes(protocol.model_interruption_reply.accepted),
    );
    try Cases.expectInterruption(&interruption_command, .{ .rejected = .{
        .replayed = false,
        .code = .invalid_session_reference,
    } }, protocol.shapeBytes(protocol.model_interruption_reply.rejected));
    try Cases.expectInterruption(
        &interruption_command,
        .conflict,
        protocol.shapeBytes(protocol.model_interruption_reply.conflict),
    );
    try Cases.expectInterruption(
        &interruption_command,
        .infrastructure_failure,
        canonical_error.len,
    );

    var stop_accepted = store_module.CommandObservation{
        .status = .accepted,
        .kind = .{ .session_stop = .{
            .selection = .{
                .selected_turn_id = std.math.maxInt(u64),
                .admission_cutoff = std.math.maxInt(u64),
            },
            .completion = .completed,
        } },
    };
    try stop_accepted.target.set(&escaped_session);
    try Cases.expectObservation(&escaped_key, stop_accepted, observationBytes(.session_stop, .{observation_shapes.session_stop}));

    var stop_rejected = store_module.CommandObservation{ .status = .rejected, .kind = .{ .session_stop = null } };
    try stop_rejected.target.set(&escaped_session);
    try stop_rejected.code.set(&escaped_code);
    try Cases.expectObservation(&escaped_key, stop_rejected, observationBytes(.session_stop, .{observation_shapes.code}));

    var target = store_module.ModelInterruptionTarget{
        .session = .{},
        .turn_id = std.math.maxInt(u64),
        .operation_id = std.math.maxInt(u64),
    };
    try target.session.set(&escaped_session);
    var interruption_accepted = store_module.CommandObservation{
        .status = .accepted,
        .kind = .{ .model_interruption = target },
    };
    try interruption_accepted.target.set(&escaped_session);
    try Cases.expectObservation(
        &escaped_key,
        interruption_accepted,
        observationBytes(.model_interruption, .{observation_shapes.model_interruption}),
    );

    var interruption_rejected = store_module.CommandObservation{
        .status = .rejected,
        .kind = .{ .model_interruption = target },
    };
    try interruption_rejected.target.set(&escaped_session);
    try interruption_rejected.code.set(&escaped_code);
    try Cases.expectObservation(
        &escaped_key,
        interruption_rejected,
        observationBytes(.model_interruption, .{ observation_shapes.code, observation_shapes.model_interruption }),
    );
}

test "an unchanged listing echoes its token with no rows, as a client reads it" {
    const protocol_reply = @import("protocol_reply.zig");
    const io = std.testing.io;
    const since = try protocol.SinceToken.parse("abababababababababababababababab.42");
    var response: protocol.ResponseBuffer = .{};
    try response.render(host_reply.renderSessionsNotModified, .{since});
    try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_list\",\"sessions\":[],\"left_out\":[],\"delta\":\"not_modified\",\"since\":\"abababababababababababababababab.42\",\"next\":null}", response.slice());
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "page", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, response.slice(), 0);
    const page = try protocol_reply.SessionListPage.read(io, file, response.len, null, .{ .since = since });
    try std.testing.expectEqual(protocol.ListDelta.not_modified, page.delta);
    try std.testing.expectEqual(@as(usize, 0), page.count);
}

test "retired reserved exchanges cannot block their successors while workers are occupied" {
    for (std.enums.values(Route)) |route| {
        if (!route.isControl() and route != .host_info) continue;
        for ([_]Intake.Exchange.State{ .retired, .closed }) |retired_state| {
            var host = try Fixture.intake(std.testing.io, undefined);
            host.intake_capacity = descriptor_capacity.minimum_intake;
            var host_parts: TestParts = undefined;
            host_parts.attach(&host, undefined);
            var execution_state: execution_owner.Execution = undefined;
            execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
            var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
            var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
            defer intake.exchanges.deinit(host.allocator);
            defer for (intake.exchanges.items) |exchange| {
                std.debug.assert(exchange.destroy());
            };
            for (&intake.workers) |*worker| worker.* = .{ .owner = &intake, .state = .running };
            const places: usize = if (route == .host_info) 1 else 2;
            for (0..places) |_| {
                var sockets: [2]c_int = undefined;
                try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
                defer _ = std.c.close(sockets[1]);
                try intake.accept(sockets[0]);
                const peer = intake.exchanges.items[intake.exchanges.items.len - 1];
                peer.route = route;
                peer.state = retired_state;
                if (retired_state == .closed) peer.closeSocket();
            }
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try intake.accept(sockets[0]);
            const successor = intake.exchanges.items[intake.exchanges.items.len - 1];
            const path = switch (route) {
                .host_info => "host-info",
                .host_stop => "control/host-stop",
                .host_pause => "control/host-pause",
                .mcp_manage => "control/mcp-manage",
                .tools_reload => "control/tools-reload",
                .session_stop => "control/session-stop",
                .session_archive => "control/session-archive",
                .session_pin => "control/session-pin",
                .session_retry => "control/session-retry",
                .model_interruption => "control/model-interruption",
                .permission_decision => "control/permission-decision",
                .action_background => "control/action-background",
                .action_stop => "control/action-stop",
                .unsupported_control => "control/unknown",
                else => unreachable,
            };
            var header: [128]u8 = undefined;
            const line = try std.fmt.bufPrint(&header, "POST /v1/{s} HTTP/1.1\r\n", .{path});
            try writeAll(host.io, sockets[1], line);
            try successor.read();
            try std.testing.expectEqual(.header, successor.state);
            for (intake.exchanges.items[0..places]) |peer| peer.state = .header;
            successor.route = null;
            try writeAll(host.io, sockets[1], line);
            successor.header_bytes.clearRetainingCapacity();
            try std.testing.expectError(if (route == .host_info) error.DiscoveryCapacity else error.ControlCapacity, successor.read());
            for (intake.exchanges.items[0..places]) |peer| peer.state = .retired;
            intake.serviceWorkers();
            for (intake.exchanges.items[0..places]) |peer| {
                try std.testing.expectEqual(.closed, peer.state);
                try std.testing.expectEqual(@as(c_int, -1), peer.fd);
            }
        }
    }
}

test "disconnected reserved peers release classification while half-closed peers receive errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    for ([_][]const u8{ "host-info", "control/session-stop" }) |path| {
        for ([_]bool{ false, true }) |half_closed| {
            for ([_]bool{ true, false }) |body| {
                var host = try Fixture.intake(std.testing.io, &lease);
                host.intake_capacity = descriptor_capacity.minimum_intake;
                var host_parts: TestParts = undefined;
                host_parts.attach(&host, &lease);
                var execution_state: execution_owner.Execution = undefined;
                execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
                var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
                host.retention = &retention;
                var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
                var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
                defer intake.exchanges.deinit(host.allocator);
                defer for (intake.exchanges.items) |exchange| std.debug.assert(exchange.destroy());
                const places: usize = if (std.mem.eql(u8, path, "host-info")) 1 else 2;
                var clients: [2]c_int = .{ -1, -1 };
                defer for (clients) |fd| {
                    if (fd >= 0) _ = std.c.close(fd);
                };
                var header: [128]u8 = undefined;
                const line = try std.fmt.bufPrint(&header, "POST /v1/{s} HTTP/1.1\r\n", .{path});
                for (0..places) |index| {
                    var sockets: [2]c_int = undefined;
                    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
                    clients[index] = sockets[1];
                    try setNonblocking(sockets[0]);
                    try intake.accept(sockets[0]);
                    const peer = intake.exchanges.items[index];
                    try writeAll(host.io, sockets[1], line);
                    if (body) try writeAll(host.io, sockets[1], "Content-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: 2\r\n\r\n{");
                    try peer.read();
                    if (half_closed) {
                        try std.testing.expectEqual(socket_os.Shutdown.done, socket_os.shutdown(sockets[1], std.c.SHUT.WR));
                    } else {
                        _ = std.c.close(sockets[1]);
                        clients[index] = -1;
                    }
                    peer.read() catch |err| peer.fail(err);
                }
                var sockets: [2]c_int = undefined;
                try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
                defer _ = std.c.close(sockets[1]);
                try intake.accept(sockets[0]);
                const successor = intake.exchanges.items[places];
                try writeAll(host.io, sockets[1], line);
                if (half_closed) {
                    try std.testing.expectError(if (places == 1) error.DiscoveryCapacity else error.ControlCapacity, successor.read());
                    for (intake.exchanges.items[0..places], clients[0..places]) |peer, client| {
                        while (!try peer.reply.?.advance(peer.fd)) {}
                        peer.state = .retired;
                        var response: [1024]u8 = undefined;
                        const length = try std.posix.read(client, &response);
                        try std.testing.expect(std.mem.startsWith(u8, response[0..length], "HTTP/1.1 400 "));
                        try std.testing.expect(std.mem.indexOf(u8, response[0..length], "UnexpectedEndOfBody") != null);
                    }
                    successor.route = null;
                    successor.header_bytes.clearRetainingCapacity();
                    try writeAll(host.io, sockets[1], line);
                }
                const failure: ?anyerror = if (successor.read()) |_| null else |err| err;
                try std.testing.expectEqual(@as(?anyerror, null), failure);
                try std.testing.expectEqual(.header, successor.state);
            }
        }
    }
}

test "file-free retirement releases intake places before acceptance with occupied workers" {
    for ([_]?Route{ null, .host_info, .host_stop, .configure, .inspect }) |route| {
        for ([_]bool{ false, true }) |service_workers| {
            var host = try Fixture.intake(std.testing.io, undefined);
            var host_parts: TestParts = undefined;
            host_parts.attach(&host, undefined);
            var execution_state: execution_owner.Execution = undefined;
            execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
            var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
            var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
            defer intake.exchanges.deinit(host.allocator);
            defer for (intake.exchanges.items) |exchange| {
                std.debug.assert(exchange.destroy());
            };
            for (&intake.workers) |*worker| worker.* = .{ .owner = &intake, .state = .running };
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try setNonblocking(sockets[1]);
            try intake.accept(sockets[0]);
            const peer = intake.exchanges.items[0];
            peer.route = route;
            peer.fail(error.ClientCapacity);
            while (!try peer.reply.?.advance(peer.fd)) {}
            peer.state = .retired;
            if (service_workers) intake.serviceWorkers();
            intake.retireExchanges(.serving);
            try std.testing.expectEqual(@as(usize, 0), intake.exchanges.items.len);
            var byte: [1024]u8 = undefined;
            while (try std.posix.read(sockets[1], &byte) != 0) {}
        }
    }
}

test "intake teardown releases healthy peers before retrying retained scratch" {
    const Probe = struct {
        var failed: *Intake.Exchange = undefined;
        var peer_fd: c_int = undefined;
        var released = false;

        fn sleep(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            released = std.c.fcntl(peer_fd, std.c.F.GETFL) == -1;
            failed.retained_scratch.?.resources.?.removal = .native;
            failed.cleanup_retry_at = 0;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)]);
    var vtable = std.testing.io.vtable.*;
    vtable.sleep = Probe.sleep;
    var host = try Fixture.intake(.{ .userdata = std.testing.io.userdata, .vtable = &vtable }, &lease);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), null, &replies);
    intake.wake = try Intake.openIntakeWake();
    {
        defer intake.deinit(.intake);
        for (0..2) |_| {
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try intake.accept(sockets[0]);
        }
        Probe.failed = intake.exchanges.items[0];
        Probe.peer_fd = intake.exchanges.items[1].fd;
        const file = try tmp.dir.createFile(host.io, "retained", .{ .read = true });
        const budget: ScratchBudget = .{ .used = &host.scratch_used, .limit = 3 };
        try std.testing.expect(budget.charge(3));
        Probe.failed.retained_scratch = named_scratch.Owner.init(host.io, file, null, "retained", budget, 3, .injected_failure);
    }
    try std.testing.expect(Probe.released);
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
}

test "retired ordinary capture still consumes its intake classification and resource place" {
    for (std.enums.values(enum { ingress, retained_scratch, report })) |custody| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var lease: platform.StoreLease = undefined;
        lease.paths = .{};
        try lease.paths.scratch.set(root);
        var host = try Fixture.intake(std.testing.io, &lease);
        host.intake_capacity = descriptor_capacity.minimum_intake;
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
        var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
        defer intake.exchanges.deinit(host.allocator);
        defer {
            for (intake.exchanges.items) |exchange| {
                if (exchange.retained_scratch) |*scratch| scratch.resources.?.removal = .native;
                exchange.cleanup_retry_at = 0;
                std.debug.assert(exchange.destroy());
            }
            std.debug.assert(host.scratch_used.load(.acquire) == 0);
        }
        for (&intake.workers) |*worker| worker.* = .{ .owner = &intake, .state = .running };
        for (0..host.intake_capacity) |_| {
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try intake.accept(sockets[0]);
            intake.exchanges.items[intake.exchanges.items.len - 1].route = .message;
        }
        const retained = intake.exchanges.items[0];
        var retained_fd: ?c_int = null;
        const budget: ScratchBudget = .{ .used = &host.scratch_used, .limit = 9000 };
        switch (custody) {
            .ingress => {
                const ingress = try host.allocator.create(wire_request.Ingress);
                ingress.init(host.allocator, .{
                    .io = host.io,
                    .content_length = 4096,
                    .scratch_path = root,
                    .request_number = 7,
                    .retained_scratch = &retained.retained_scratch,
                    .scratch_budget = budget,
                    .expected_kind = .message,
                });
                retained.ingress = ingress;
                try ingress.feed("{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"text\":{\"state\":\"value\",\"value\":\"abc\"");
            },
            .retained_scratch, .report => {
                const file = try tmp.dir.createFile(host.io, "retained", .{ .read = true });
                try file.writeStreamingAll(host.io, "abc");
                try std.testing.expect(budget.charge(3));
                retained_fd = file.handle;
                if (custody == .retained_scratch) {
                    retained.retained_scratch = named_scratch.Owner.init(host.io, file, null, "retained", budget, 3, .injected_failure);
                } else {
                    retained.route = .inspect;
                    const reply = try retained.ensureReply();
                    _ = try reply.start(.{ .report = .{ .status = 200, .content_type = "application/json", .value = .{ .io = host.io, .file = file, .length = 3, .charged = 3, .budget = budget } } }, .{});
                }
            },
        }
        retained.apply(.retire);
        var sockets: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
        defer _ = std.c.close(sockets[1]);
        try intake.accept(sockets[0]);
        const successor = intake.exchanges.items[intake.exchanges.items.len - 1];
        try writeAll(host.io, sockets[1], "POST /v1/message HTTP/1.1\r\n");
        try std.testing.expectError(error.ClientCapacity, successor.read());
        intake.serviceWorkers();
        intake.retireExchanges(.serving);
        try std.testing.expectEqual(host.intake_capacity + 1, intake.exchanges.items.len);
        try std.testing.expectEqual(.retired, retained.state);
        try std.testing.expectEqual(@as(u64, 3), host.scratch_used.load(.acquire));
        if (retained_fd) |fd| try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFL) >= 0);
        if (retained.retained_scratch) |*scratch| scratch.resources.?.removal = .native;
        retained.job = .cleanup;
        retained.apply(try retained.work());
        try std.testing.expectEqual(.closed, retained.state);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        if (retained_fd) |fd| try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(fd, std.c.F.GETFL));
    }
}

test "shutdown fences every unhanded route while preserving request and reply custody" {
    var host = try Fixture.intake(std.testing.io, undefined);
    var host_parts: TestParts = undefined;
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set("s");
    host.lease = &lease;
    host.instance = @splat(17);
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    var exchange = Intake.Exchange{ .owner = &test_owner, .fd = -1, .accepted_at_ns = 0, .deadline = 0 };
    const State = @TypeOf(exchange.state);
    for (std.enums.values(Route)) |route| {
        for ([_][2]State{
            .{ .header, .retired },  .{ .body, .retired },    .{ .ready, .retired },
            .{ .working, .working }, .{ .parked, .parked },   .{ .returned, .returned },
            .{ .reply, .reply },     .{ .retired, .retired }, .{ .closed, .closed },
        }) |states| {
            exchange.route = route;
            exchange.state = states[0];
            exchange.retireUnhanded();
            try std.testing.expectEqual(if (route == .host_stop and states[0] == .ready) .ready else states[1], exchange.state);
        }
    }
    exchange.route = null;
    exchange.state = .header;
    exchange.retireUnhanded();
    try std.testing.expectEqual(.retired, exchange.state);

    var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    defer intake.exchanges.deinit(std.testing.allocator);
    for (&intake.workers) |*worker| worker.* = .{ .owner = &intake };
    try intake.exchanges.append(std.testing.allocator, &exchange);
    exchange.route = .configure;
    exchange.state = .ready;
    try adoptRequestForTest(&exchange, std.testing.io, std.testing.allocator, .{ .configure = .{} });
    defer exchange.releaseRequest();
    _ = host.lifecycle.advance(.stopping);
    intake.serviceWorkers();
    try std.testing.expectEqual(.retired, exchange.state);
    try std.testing.expectEqual(.prepare, exchange.job);
    for (&intake.workers) |*worker| {
        try std.testing.expectEqual(.idle, worker.state);
        try std.testing.expectEqual(null, worker.exchange);
    }
    intake.serviceWorkers();
    try std.testing.expectEqual(.cleanup, exchange.job);
    for (&intake.workers) |*worker| {
        if (worker.exchange) |owned| {
            try std.testing.expectEqual(.cleanup, owned.job);
            worker.apply(.start);
            worker.outcome = try owned.work();
            worker.apply(.finish);
        }
    }
    intake.serviceWorkers();
    try std.testing.expectEqual(.closed, exchange.state);
    exchange.job = .fill;
    exchange.state = .ready;
    exchange.retireUnhanded();
    intake.serviceWorkers();
    try std.testing.expectEqual(.working, exchange.state);
    try std.testing.expectEqual(.requested, intake.workers[0].state);
    try std.testing.expectEqual(&exchange, intake.workers[0].exchange.?);

    for ([_]?protocol.InstanceId{ @splat(0), host.instance, host.instance, null }, [_][]const u8{
        "host_instance_changed", protocol.host_stop_ack, protocol.host_stop_ack, "host_instance_required",
    }) |instance_id, expected| {
        var sockets: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sockets));
        defer _ = std.c.close(sockets[0]);
        defer _ = std.c.close(sockets[1]);
        var retry = Intake.Exchange{
            .owner = &intake,
            .fd = sockets[0],
            .accepted_at_ns = nowNs(host.io),
            .deadline = 0,
            .route = .host_stop,
            .state = .ready,
            .number = 1,
            .header = .{ .route = .host_stop, .content_length = 0, .instance = instance_id },
        };
        defer std.debug.assert(retry.cleanup());
        try adoptRequestForTest(&retry, std.testing.io, std.testing.allocator, .{ .host_stop = .{ .store = lease.paths.store_identity } });
        retry.retireUnhanded();
        try std.testing.expectEqual(.ready, retry.state);
        try retry.prepare();
        try sendReply(std.testing.io, sockets[0], retry.reply.?);
        try std.testing.expectEqual(socket_os.Shutdown.done, socket_os.shutdown(sockets[0], std.c.SHUT.WR));
        var response: [1024]u8 = undefined;
        var length: usize = 0;
        while (true) {
            try std.testing.expect(length < response.len);
            const count = std.c.read(sockets[1], response[length..].ptr, response.len - length);
            try std.testing.expect(count >= 0);
            if (count == 0) break;
            length += @intCast(count);
        }
        try std.testing.expect(std.mem.indexOf(u8, response[0..length], expected) != null);
    }
}

test "intake accepts and physically retires a hundred incomplete exchanges" {
    var host = try Fixture.intake(std.testing.io, undefined);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    const wake = try Intake.openIntakeWake();
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var intake: Intake = undefined;
    intake.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies, wake) catch |err| {
        for (wake) |fd| _ = std.c.close(fd);
        return err;
    };
    var intake_owned = true;
    defer if (intake_owned) intake.deinit(.intake);
    var sockets: [100][2]std.posix.fd_t = undefined;
    var count: usize = 0;
    defer {
        for (sockets[0..count]) |pair| {
            _ = std.c.close(pair[1]);
            if (!intake_owned and std.c.fcntl(pair[0], std.c.F.GETFL) >= 0) _ = std.c.close(pair[0]);
        }
    }
    for (&sockets) |*pair| {
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, pair));
        errdefer {
            _ = std.c.close(pair[0]);
            _ = std.c.close(pair[1]);
        }
        try setNonblocking(pair[0]);
        try intake.accept(pair[0]);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 100), intake.exchanges.items.len);
    intake.deinit(.intake);
    intake_owned = false;
    for (sockets) |pair| {
        try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(pair[0], std.c.F.GETFL));
        try std.testing.expectEqual(std.posix.E.BADF, std.posix.errno(@as(c_int, -1)));
    }
}

test "Host settings fields decide fenced MySQL shutdown once at the return boundary without clients" {
    const Probe = struct {
        var storage: *store_module.Store = undefined;
        var fence_on_delete: bool = false;
        var output: [1024]u8 = undefined;
        var used: usize = 0;

        fn delete(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
            if (fence_on_delete) store_module.fenceForTesting(storage, error.StoreFenced);
            return std.testing.io.vtable.dirDeleteFile(userdata, dir, path);
        }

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
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const interface = tmp.root[0..tmp.root_len];
    var vtable = std.testing.io.vtable.*;
    vtable.dirDeleteFile = Probe.delete;
    vtable.operate = Probe.operate;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    for ([_]host_settings.Interface.Lifetime{ .detached, .stdin }) |lifetime| {
        for ([_]bool{ false, true }) |mysql| {
            for ([_]bool{ false, true }) |early| {
                for ([_]bool{ false, true }) |late| {
                    var storage: store_module.Store = undefined;
                    try storage.initKindForTesting(io, if (mysql) .mysql else .sqlite);
                    defer storage.deinitKindForTesting();
                    if (early) store_module.fenceForTesting(&storage, error.StoreFenced);
                    Probe.storage = &storage;
                    Probe.fence_on_delete = late;
                    Probe.used = 0;
                    var lease: platform.StoreLease = .{
                        .io = io,
                        .paths = .{},
                        .store_dir = .cwd(),
                        .lock_file = undefined,
                    };
                    var endpoint = try host_endpoint.claim(io, try .init(interface));
                    defer endpoint.retire() catch unreachable;
                    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
                    var host_parts: TestParts = undefined;
                    host_parts.attach(&host, &lease);
                    var execution_state: execution_owner.Execution = undefined;
                    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
                    _ = host.lifecycle.advance(.stopping);
                    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
                    var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
                    var startup_lifetime: StartupLifetime = .{ .lifetime = lifetime, .deadline_armed = .init(true) };
                    intake.lifetime = &startup_lifetime;
                    for (&intake.workers) |*worker| worker.* = .{ .owner = &intake };
                    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &intake.wake));
                    try setNonblocking(intake.wake[0]);
                    defer intake.deinit(.intake);
                    var listener = try endpoint.listen(.{ .kernel_backlog = 8 });
                    var open = true;
                    defer if (open) listener.deinit(io);
                    var failure: ?start_report.Failure = null;
                    const served: anyerror!void = if (intake.run(&listener, &open, &endpoint)) |_| {} else |err| err;
                    const outcome = finishServing(&storage, &failure, served);
                    const fenced = mysql and (early or late);
                    try std.testing.expectError(if (fenced) error.StoreFenced else error.EffectAwareShutdown, outcome);
                    try std.testing.expectEqual(@as(usize, 0), Probe.used);
                    var line_buffer: [start_report.max_line_bytes]u8 = undefined;
                    try std.testing.expectEqual(fenced, failure != null);
                    try std.testing.expectEqualStrings(if (fenced)
                        "{\"rui_start_error\":{\"code\":\"store_fenced\",\"message\":\"the MySQL Store lost ownership or its connection; restart the Host\"}}\n"
                    else
                        "", if (failure) |*value| start_report.line(value, &line_buffer) else "");
                    try std.testing.expectEqual(@as(usize, 0), intake.exchanges.items.len);
                }
            }
        }
    }
}

test "blocked ingress file work leaves controls discovery and shutdown responsive with per-request profile timing" {
    const Probe = struct {
        const Phase = enum { write, cleanup, action_publish, app_call_result, history_import_item };
        var entered = std.atomic.Value(bool).init(false);
        var released = std.atomic.Value(bool).init(false);
        var phase: Phase = .write;

        fn hold() void {
            entered.store(true, .release);
            test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(30)), &released, test_poll.isSet) catch
                @panic("held ingress write was never released");
        }

        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (phase != .cleanup and operation == .file_write_streaming) hold();
            return std.testing.io.vtable.operate(userdata, operation);
        }

        fn delete(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
            if (phase == .cleanup and (std.mem.startsWith(u8, path, "request-") or std.mem.indexOf(u8, path, "/request-") != null)) hold();
            return std.testing.io.vtable.dirDeleteFile(userdata, dir, path);
        }

        fn run(intake: *Intake, listener: *std.Io.net.Server, endpoint: *host_endpoint.Endpoint) void {
            var open = true;
            _ = intake.run(listener, &open, endpoint) catch .unasked;
            if (open) listener.deinit(std.testing.io);
        }

        fn send(fd: c_int, route: []const u8, body: []const u8, identity: bool) !void {
            var header: [512]u8 = undefined;
            const message = std.mem.eql(u8, route, "/v1/message");
            const bytes = try std.fmt.bufPrint(&header, "POST {s} HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n{s}{s}Content-Length: {d}\r\n\r\n", .{ route, if (identity) "X-Rui-Host-Instance: 00000000000000000000000000000000\r\n" else "", if (message) "X-Rui-Environment-Bytes: 0\r\n" else if (std.mem.startsWith(u8, route, "/v1/control/") and !identity) "X-Rui-Profile: 41\r\n" else "", body.len });
            try writeAll(std.testing.io, fd, bytes);
            if (phase == .cleanup and message) {
                try writeAll(std.testing.io, fd, body[0 .. body.len - 3]);
                try std.testing.expectEqual(socket_os.Shutdown.done, socket_os.shutdown(fd, std.c.SHUT.WR));
            } else try writeAll(std.testing.io, fd, body);
        }

        fn response(fd: c_int, profiled: bool) !void {
            var polls = [_]std.c.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            var bytes: [1024]u8 = undefined;
            var used: usize = 0;
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds + 3 * std.time.ns_per_s;
            while (true) {
                const remaining = deadline - std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds;
                try std.testing.expect(remaining > 0);
                try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&polls, 1, @intCast(@divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms))));
                try std.testing.expect(used < bytes.len);
                const count = std.c.read(fd, bytes[used..].ptr, bytes.len - used);
                try std.testing.expect(count >= 0);
                if (count == 0) break;
                used += @intCast(count);
            }
            const response_bytes = bytes[0..used];
            try std.testing.expect(std.mem.startsWith(u8, response_bytes, "HTTP/1.1 200 "));
            const header_end = std.mem.indexOf(u8, response_bytes, "\r\n\r\n") orelse return error.IncompleteReply;
            const timing = profile_header.Timing.parse(response_bytes[0..header_end], 41);
            if (profiled) {
                try std.testing.expect(timing != null);
                try std.testing.expect(timing.?.store_ns > 0);
            } else try std.testing.expect(std.mem.indexOf(u8, response_bytes[0..header_end], profile_header.name) == null);
            const length_start = (std.mem.indexOf(u8, response_bytes[0..header_end], "Content-Length: ") orelse return error.MissingReplyLength) + "Content-Length: ".len;
            const length_end = std.mem.indexOfPos(u8, response_bytes, length_start, "\r\n").?;
            const length = try std.fmt.parseInt(usize, response_bytes[length_start..length_end], 10);
            try std.testing.expectEqual(length, used - header_end - 4);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var interface_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const interface = try std.fmt.bufPrint(&interface_buffer, "/tmp/rui-{s}", .{std.fs.path.basename(root)});
    defer std.Io.Dir.deleteDirAbsolute(std.testing.io, interface) catch {};
    const message_template = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"text\":{\"state\":\"value\",\"value\":\"" ++
        @as([4097]u8, @splat('x')) ++ "\"}}";
    for (std.enums.values(Probe.Phase)) |phase| {
        Probe.phase = phase;
        Probe.entered.store(false, .release);
        Probe.released.store(false, .release);
        var vtable = std.testing.io.vtable.*;
        vtable.operate = Probe.operate;
        vtable.dirDeleteFile = Probe.delete;
        const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
        var lease: platform.StoreLease = .{
            .io = std.testing.io,
            .paths = .{},
            .store_dir = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{}),
            .lock_file = undefined,
        };
        try lease.paths.store_identity.set("s");
        try lease.paths.scratch.set(root);
        defer lease.store_dir.close(std.testing.io);
        var endpoint = try host_endpoint.claim(std.testing.io, try .init(interface));
        defer endpoint.retire() catch unreachable;
        var socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        const address = try std.Io.net.UnixAddress.init(try endpoint.socketPath(&socket_buffer));
        var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const database = try std.fmt.bufPrint(&database_buffer, "{s}/{s}.sqlite", .{ root, @tagName(phase) });
        var storage: store_module.Store = undefined;
        try store_module.opening.open(&storage, std.testing.io, database, root);
        defer storage.close() catch unreachable;
        var configure: wire_request.ConfigureCommand = .{};
        try configure.key.set("config");
        configure.configuration.workspace.state = .value;
        try configure.configuration.workspace.value.set(root);
        configure.configuration.provider.state = .value;
        try configure.configuration.provider.value.set("codex");
        configure.configuration.model.state = .value;
        try configure.configuration.model.value.set("model-a");
        configure.configuration.tools = try .of(&.{ "bash", "web_search" });
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        configure.configuration.compaction_trigger.state = .value;
        try configure.configuration.compaction_trigger.value.set("115200");
        configure.configuration.reasoning_effort.state = .explicit_null;
        const configured = try storage.configure(&configure, .{});
        try std.testing.expect(configured == .accepted);
        const session = configured.accepted.session.slice();
        const message = try std.mem.replaceOwned(u8, std.testing.allocator, message_template, "peer", session);
        defer std.testing.allocator.free(message);
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage, .instance = @splat(0) };
        const wake = try Intake.openIntakeWake();
        var host_parts: TestParts = undefined;
        host_parts.attachWithWake(&host, &lease, wake[1]);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
        var retention = output_retention.Queue.initialize(io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
        host.retention = &retention;
        var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        var intake: Intake = undefined;
        intake.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies, wake) catch |err| {
            for (wake) |fd| _ = std.c.close(fd);
            return err;
        };
        defer intake.deinit(.intake);
        var listener = try endpoint.listen(.{ .kernel_backlog = 8 });
        const partial_header = try address.connect(std.testing.io);
        defer partial_header.socket.close(std.testing.io);
        const partial_body = try address.connect(std.testing.io);
        defer partial_body.socket.close(std.testing.io);
        for ([_]c_int{ partial_header.socket.handle, partial_body.socket.handle }, [_][]const u8{
            "POST /v1/control/host-stop HTTP/1.1\r\nContent-Type: application/json\r\n",
            "POST /v1/control/host-stop HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: 1024\r\n\r\n{",
        }, [_]Intake.Exchange.State{ .header, .body }) |peer, bytes, state| {
            try writeAll(std.testing.io, peer, bytes);
            const accepted = try intake.acceptSocket(listener.socket.handle);
            intake.accept(accepted) catch |err| {
                _ = std.c.close(accepted);
                return err;
            };
            const exchange = intake.exchanges.items[intake.exchanges.items.len - 1];
            try exchange.read();
            try std.testing.expectEqual(state, exchange.state);
            try std.testing.expectEqual(.host_stop, exchange.route.?);
        }
        const before_uploads = intake.requests.load(.acquire);
        const thread = try std.Thread.spawn(.{}, Probe.run, .{ &intake, &listener, &endpoint });
        var joined = false;
        defer if (!joined) {
            Probe.released.store(true, .release);
            _ = host.lifecycle.advance(.stopping);
            intake.notify();
            thread.join();
        };
        const upload = try address.connect(std.testing.io);
        defer upload.socket.close(std.testing.io);
        const value = ",\"value\":\"" ++ @as([4097]u8, @splat('x')) ++ "\"}";
        const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"store\":\"s\",\"kind\":\"";
        const handle = "\",\"handle\":\"00000000000000000000000000000000\"";
        switch (phase) {
            .write, .cleanup => try Probe.send(upload.socket.handle, "/v1/message", message, false),
            .action_publish => try Probe.send(upload.socket.handle, "/v1/action-publish", prefix ++ "action_publish" ++ handle ++ ",\"key\":\"publish\"" ++ value, false),
            .app_call_result => try Probe.send(upload.socket.handle, "/v1/app-call-result", prefix ++ "app_call_result" ++ handle ++ ",\"outcome\":\"failed\"" ++ value, false),
            .history_import_item => try Probe.send(upload.socket.handle, "/v1/history-import-item", prefix ++ "history_import_item\",\"session\":\"peer\",\"import_id\":\"1\",\"ordinal\":\"1\"" ++ value, false),
        }
        const deadline = test_poll.after(std.testing.io, .fromSeconds(3));
        try test_poll.waitUntil(std.testing.io, deadline, &Probe.entered, test_poll.isSet);
        const sibling = try address.connect(std.testing.io);
        defer sibling.socket.close(std.testing.io);
        try Probe.send(sibling.socket.handle, "/v1/message", message, false);
        const Uploads = struct {
            intake: *const Intake,
            expected: u64,

            fn classified(self: @This()) bool {
                return self.intake.requests.load(.acquire) >= self.expected;
            }
        };
        try test_poll.waitUntil(std.testing.io, deadline, Uploads{ .intake = &intake, .expected = before_uploads + 2 }, Uploads.classified);
        try std.testing.expectEqual(before_uploads + 2, intake.requests.load(.acquire));
        for ([_]struct { route: []const u8, body: []const u8, key: []const u8, kind: protocol.CommandKind, status: @FieldType(store_module.CommandObservation, "status") }{
            .{ .route = "/v1/control/session-stop", .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"session_stop\",\"store\":\"s\",\"key\":\"stop\",\"session\":\"peer\"}", .key = "stop", .kind = .session_stop, .status = .accepted },
            .{ .route = "/v1/control/session-archive", .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"session_archive\",\"store\":\"s\",\"key\":\"archive\",\"session\":\"peer\",\"archived\":true}", .key = "archive", .kind = .session_archive, .status = .accepted },
            .{ .route = "/v1/control/session-archive", .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"session_archive\",\"store\":\"s\",\"key\":\"restore\",\"session\":\"peer\",\"archived\":false}", .key = "restore", .kind = .session_archive, .status = .accepted },
            .{ .route = "/v1/control/model-interruption", .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"model_interruption\",\"store\":\"s\",\"key\":\"interrupt\",\"target\":{\"session\":\"peer\",\"turn\":\"1\",\"operation\":\"1\"}}", .key = "interrupt", .kind = .model_interruption, .status = .rejected },
            .{ .route = "/v1/control/permission-decision", .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"permission_decision\",\"store\":\"s\",\"key\":\"decision\",\"session\":\"peer\",\"action\":\"1\",\"decision\":\"deny\"}", .key = "decision", .kind = .permission_decision, .status = .rejected },
        }) |control| {
            const peer = try address.connect(std.testing.io);
            defer peer.socket.close(std.testing.io);
            const body = try std.mem.replaceOwned(u8, std.testing.allocator, control.body, "peer", session);
            defer std.testing.allocator.free(body);
            try Probe.send(peer.socket.handle, control.route, body, false);
            try Probe.response(peer.socket.handle, true);
            var saved: store_module.Observed = undefined;
            try storage.observeCommand(control.key, null, &saved);
            try std.testing.expectEqual(control.kind, std.meta.activeTag(saved.full.observation.kind));
            try std.testing.expectEqual(control.status, saved.full.observation.status);
            try std.testing.expect(!Probe.released.load(.acquire));
        }
        const discovery = try address.connect(std.testing.io);
        defer discovery.socket.close(std.testing.io);
        try Probe.send(discovery.socket.handle, "/v1/host-info", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"host_info\",\"store\":\"s\"}", false);
        try Probe.response(discovery.socket.handle, false);
        const stop = try address.connect(std.testing.io);
        defer stop.socket.close(std.testing.io);
        try Probe.send(stop.socket.handle, "/v1/control/host-stop", "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"host_stop\",\"store\":\"s\"}", true);
        try Probe.response(stop.socket.handle, false);
        try std.testing.expect(host.lifecycle.stopping());
        try std.testing.expect(!Probe.released.load(.acquire));
        for ([_]c_int{ partial_header.socket.handle, partial_body.socket.handle }) |peer| {
            var polls = [_]std.c.pollfd{.{ .fd = peer, .events = std.posix.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&polls, 1, 3000));
            var byte: [1]u8 = undefined;
            try std.testing.expectEqual(@as(isize, 0), std.c.read(peer, &byte, 1));
        }
        Probe.released.store(true, .release);
        thread.join();
        joined = true;
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    }
}

test "readable ingress cannot cross its header or body deadline" {
    const Clock = struct {
        var nanoseconds: i96 = std.time.ns_per_s;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = nanoseconds };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    var host = try Fixture.intake(.{ .userdata = std.testing.io.userdata, .vtable = &vtable }, &lease);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    for ([_]Route{ .host_stop, .host_info }) |route| {
        for ([_]bool{ false, true }) |body_only| {
            for ([_]i96{ -1, 0, 1 }) |offset| {
                Clock.nanoseconds = std.time.ns_per_s;
                var sockets: [2]c_int = undefined;
                try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
                defer _ = std.c.close(sockets[1]);
                try setNonblocking(sockets[0]);
                const exchange = try std.testing.allocator.create(Intake.Exchange);
                exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = 10 * std.time.ns_per_s };
                defer std.debug.assert(exchange.destroy());
                var body_buffer: [128]u8 = undefined;
                const body = try std.fmt.bufPrint(&body_buffer, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"{s}\",\"store\":\"s\"}}", .{@tagName(route)});
                var header_buffer: [256]u8 = undefined;
                const header = try std.fmt.bufPrint(&header_buffer, "POST /v1/{s} HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: {d}\r\n\r\n", .{ if (route == .host_stop) "control/host-stop" else "host-info", body.len });
                if (body_only) {
                    try writeAll(std.testing.io, sockets[1], header);
                    try exchange.read();
                    try std.testing.expectEqual(.body, exchange.state);
                }
                const deadline = exchange.deadline;
                Clock.nanoseconds = @intCast(deadline + offset);
                var wire_buffer: [384]u8 = undefined;
                const wire = try std.fmt.bufPrint(&wire_buffer, "{s}{s}", .{ if (body_only) "" else header, body });
                try writeAll(std.testing.io, sockets[1], wire);
                var poll = [_]std.c.pollfd{.{ .fd = sockets[0], .events = std.posix.POLL.IN, .revents = 0 }};
                try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&poll, poll.len, 0));
                if (offset >= 0) {
                    try std.testing.expectError(error.TransferInactive, exchange.read());
                    try std.testing.expectEqual(deadline, exchange.deadline);
                    try std.testing.expectEqual(null, exchange.request);
                    var remaining: [384]u8 = undefined;
                    const count = std.c.read(sockets[0], &remaining, remaining.len);
                    try std.testing.expectEqual(@as(isize, @intCast(wire.len)), count);
                    try std.testing.expectEqualStrings(wire, remaining[0..@intCast(count)]);
                } else {
                    try exchange.read();
                    try std.testing.expectEqual(.ready, exchange.state);
                    try std.testing.expectEqual(route.kind(), std.meta.activeTag(exchange.request.?.*));
                    const expected = if (route == .host_info) deadline else Clock.nanoseconds + intake_transitions.Exchange.body_inactivity_ns;
                    try std.testing.expectEqual(@as(i128, expected), exchange.deadline);
                }
            }
        }
    }
}

test "ingress resumes its peer wait after local capture completion" {
    const Clock = struct {
        var nanoseconds: i96 = std.time.ns_per_s;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = nanoseconds };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    Clock.nanoseconds = std.time.ns_per_s;
    var host = try Fixture.intake(.{ .userdata = std.testing.io.userdata, .vtable = &vtable }, &lease);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
    defer _ = std.c.close(sockets[1]);
    try setNonblocking(sockets[0]);
    const payload = @as([4097]u8, @splat('x'));
    const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"text\":{\"state\":\"value\",\"value\":\"" ++ payload ++ "\"}}";
    var header_buffer: [256]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buffer, "POST /v1/message HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nX-Rui-Environment-Bytes: 0\r\nContent-Length: {d}\r\n\r\n", .{body.len});
    try writeAll(std.testing.io, sockets[1], header);
    try writeAll(std.testing.io, sockets[1], body);
    const exchange = try std.testing.allocator.create(Intake.Exchange);
    exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = std.time.ns_per_s, .deadline = 10 * std.time.ns_per_s };
    defer std.debug.assert(exchange.destroy());

    var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    defer intake.exchanges.deinit(std.testing.allocator);
    for (&intake.workers) |*worker| worker.* = .{ .owner = &intake };
    try intake.exchanges.append(std.testing.allocator, exchange);
    try exchange.read();
    intake.serviceWorkers();
    const worker = &intake.workers[0];
    try std.testing.expectEqual(.working, exchange.state);
    Clock.nanoseconds = 70 * std.time.ns_per_s;
    worker.apply(.start);
    worker.outcome = try exchange.work();
    worker.apply(.finish);
    intake.serviceWorkers();
    try std.testing.expectEqual(.body, exchange.state);
    try std.testing.expectEqual(@as(i128, 130 * std.time.ns_per_s), exchange.deadline);
    while (exchange.state == .body) try exchange.read();
    exchange.apply(.hand_off);
    exchange.apply(try exchange.work());
    try std.testing.expectEqual(.ready, exchange.state);
    try std.testing.expectEqual(@as(u64, payload.len), exchange.request.?.message.text.length);
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest(&payload), &exchange.request.?.message.text.digest);
}

test "a Message's environment header and entries are checked before admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    var host = try Fixture.intake(std.testing.io, &lease);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    const request = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"text\":{\"state\":\"value\",\"value\":\"x\"}}";
    const Case = struct { route: []const u8 = "message", header: []const u8, entries: []const u8 = "", record: bool = true, result: anyerror!?[]const u8 };
    for ([_]Case{
        .{ .header = "", .result = error.EnvironmentRequired },
        .{ .header = "X-Rui-Environment-Bytes: 65537\r\n", .result = error.EnvironmentTooLarge },
        .{ .header = "X-Rui-Environment-Bytes: 999999\r\n", .result = error.EnvironmentTooLarge },
        .{ .header = "X-Rui-Environment-Bytes: -1\r\n", .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 0\r\nX-Rui-Environment-Bytes: 0\r\n", .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 3\r\n", .entries = "A=1", .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 8\r\n", .entries = "A=1\x00A=2\x00", .result = error.InvalidEnvironment },
        .{ .route = "configure", .header = "X-Rui-Environment-Bytes: 0\r\n", .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 4\r\n", .entries = "A=1\x00", .record = false, .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 0\r\n", .record = false, .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 0\r\n", .result = "" },
        .{ .header = "X-Rui-Environment-Bytes: 14\r\n", .entries = "A=1\x00RUI_X=2\x00C=", .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 14\r\n", .entries = "A=1\x00RUI_X=2\x00C\x00", .result = error.InvalidEnvironment },
        .{ .header = "X-Rui-Environment-Bytes: 16\r\n", .entries = "A=1\x00RUI_X=2\x00C=3\x00", .result = "A=1\x00C=3\x00" },
    }) |case| {
        var sockets: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
        defer _ = std.c.close(sockets[1]);
        try setNonblocking(sockets[0]);
        var header_buffer: [256]u8 = undefined;
        const record: []const u8 = if (case.record) request else "";
        const header = try std.fmt.bufPrint(&header_buffer, "POST /v1/{s} HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n{s}Content-Length: {d}\r\n\r\n", .{ case.route, case.header, case.entries.len + record.len });
        try writeAll(std.testing.io, sockets[1], header);
        try writeAll(std.testing.io, sockets[1], case.entries);
        try writeAll(std.testing.io, sockets[1], record);
        const exchange = try std.testing.allocator.create(Intake.Exchange);
        exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = std.math.maxInt(i128) };
        defer std.debug.assert(exchange.destroy());
        const read = exchange.read();
        if (case.result) |expected| {
            try read;
            try std.testing.expectEqualStrings(expected.?, exchange.environment.?.value().?);
            try std.testing.expectEqualStrings(request, exchange.input.items);
        } else |expected| try std.testing.expectError(expected, read);
    }
}

test "only a fresh Message changes its Session's environment; a replay or a rejection leaves the register as it was" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    try lease.paths.store_identity.set("s");
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    var configure: wire_request.ConfigureCommand = .{};
    try configure.key.set("config");
    configure.configuration.workspace.state = .value;
    try configure.configuration.workspace.value.set(root);
    configure.configuration.provider.state = .value;
    try configure.configuration.provider.value.set("codex");
    configure.configuration.model.state = .value;
    try configure.configuration.model.value.set("model-a");
    configure.configuration.tools = try .of(&.{ "bash", "web_search" });
    configure.configuration.permission_mode.state = .value;
    try configure.configuration.permission_mode.value.set("bypass");
    configure.configuration.compaction_trigger.state = .value;
    try configure.configuration.compaction_trigger.value.set("115200");
    configure.configuration.reasoning_effort.state = .explicit_null;
    const configured = try storage.configure(&configure, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session.slice();
    var environments: SessionEnvironments = undefined;
    try environments.init(std.testing.io, std.testing.allocator);
    defer environments.deinit();
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage, .environments = &environments };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;
    const Send = struct {
        fn message(owner: *Fixture, key: []const u8, to: []const u8, entries: []const u8) !void {
            var helper_execution: execution_owner.Execution = undefined;
            helper_execution.init(&.{}, null, owner.lifecycle, &owner.scratch_used, null);
            var replies = Replies.init(server_replies.testing_parts.sharedOf(owner), server_replies.testing_parts.factsOf(owner), &helper_execution);
            var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(owner), server_replies.testing_parts.factsOf(owner), owner.limits.client_send_buffer_bytes, &replies);
            var request_buffer: [512]u8 = undefined;
            const request = try std.fmt.bufPrint(&request_buffer, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"{s}\",\"session\":\"{s}\",\"text\":{{\"state\":\"value\",\"value\":\"x\"}}}}", .{ key, to });
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try setNonblocking(sockets[0]);
            var header_buffer: [256]u8 = undefined;
            try writeAll(std.testing.io, sockets[1], try std.fmt.bufPrint(&header_buffer, "POST /v1/message HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nX-Rui-Environment-Bytes: {d}\r\nContent-Length: {d}\r\n\r\n", .{ entries.len, entries.len + request.len }));
            try writeAll(std.testing.io, sockets[1], entries);
            try writeAll(std.testing.io, sockets[1], request);
            const exchange = try std.testing.allocator.create(Intake.Exchange);
            exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = std.math.maxInt(i128) };
            defer std.debug.assert(exchange.destroy());
            try exchange.read();
            try std.testing.expectEqual(.ready, exchange.state);
            exchange.apply(.hand_off);
            exchange.apply(try exchange.work());
            try std.testing.expectEqual(.ready, exchange.state);
            exchange.apply(.prepare);
            try exchange.prepare();
            try std.testing.expectEqual(null, exchange.environment);
        }
    };
    const expectCopy = struct {
        fn of(table: *SessionEnvironments, from: []const u8, expected: ?[]const u8) !void {
            const copied = try table.copy(from, std.testing.allocator);
            defer if (copied) |bytes| std.testing.allocator.free(bytes);
            if (expected) |bytes| try std.testing.expectEqualStrings(bytes, copied.?) else try std.testing.expectEqual(null, copied);
        }
    }.of;
    try Send.message(&host, "first", session, "A=1\x00");
    try expectCopy(&environments, session, "A=1\x00");
    const held = .{ environments.len, environments.value_count, environments.value_bytes };
    try Send.message(&host, "first", session, "B=2\x00");
    try expectCopy(&environments, session, "A=1\x00");
    try Send.message(&host, "rejected", "zzzzzz", "C=3\x00");
    try expectCopy(&environments, "zzzzzz", null);
    try expectCopy(&environments, session, "A=1\x00");
    try std.testing.expectEqual(held, .{ environments.len, environments.value_count, environments.value_bytes });
    try Send.message(&host, "second", session, "D=4\x00");
    try expectCopy(&environments, session, "D=4\x00");
}

test "exchange retirement retains failed ingress cleanup through retry" {
    const FailDelete = struct {
        fn delete(_: ?*anyopaque, _: std.Io.Dir, _: []const u8) std.Io.Dir.DeleteFileError!void {
            return error.AccessDenied;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var paths: platform.Paths = .{};
    try paths.scratch.set(root);
    var lease: platform.StoreLease = undefined;
    lease.paths = paths;
    var host = try Fixture.intake(std.testing.io, &lease);
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"text\":{\"state\":\"value\",\"value\":\"";
    const payload = @as([8192]u8, @splat('x'));
    const suffix = "\"}}";
    for ([_]bool{ false, true }) |seal| {
        var vtable = std.testing.io.vtable.*;
        vtable.dirDeleteFile = FailDelete.delete;
        const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
        var sockets: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
        defer _ = std.c.close(sockets[1]);
        const exchange = try std.testing.allocator.create(Intake.Exchange);
        exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = 0, .state = .retired };
        const ingress = try std.testing.allocator.create(wire_request.Ingress);
        ingress.init(std.testing.allocator, .{
            .io = io,
            .content_length = prefix.len + payload.len + suffix.len,
            .scratch_path = root,
            .request_number = 7,
            .retained_scratch = &exchange.retained_scratch,
            .scratch_budget = .{ .used = &host.scratch_used, .limit = 9000 },
            .expected_kind = .message,
        });
        exchange.ingress = ingress;
        var destroyed = false;
        defer if (!destroyed) {
            vtable.dirDeleteFile = std.testing.io.vtable.dirDeleteFile;
            exchange.cleanup_retry_at = 0;
            std.debug.assert(exchange.destroy());
        };
        host.scratch_used.store(23, .release);
        try ingress.feed(prefix ++ payload);
        if (seal) {
            try ingress.feed(suffix);
            try std.testing.expectError(error.AccessDenied, ingress.finish());
        }

        var intake = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
        defer intake.exchanges.deinit(std.testing.allocator);
        for (&intake.workers) |*worker| worker.* = .{ .owner = &intake };
        try intake.exchanges.append(std.testing.allocator, exchange);
        exchange.cleanup_retry_at = @as(i128, nowNs(host.io)) + std.time.ns_per_s;
        intake.serviceWorkers();
        try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(sockets[0], std.c.F.GETFL));
        try std.testing.expect(!exchange.destroy());
        try std.testing.expect(!exchange.destroy());
        try std.testing.expectEqual(@as(u64, 8215), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(sockets[0], std.c.F.GETFL));
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 0), std.c.read(sockets[1], &byte, 1));
        const retained_fd = exchange.retained_scratch.?.resources.?.primary.handle;
        try std.testing.expect(std.c.fcntl(retained_fd, std.c.F.GETFL) >= 0);
        const recycled = @import("posix").dup2(sockets[1], sockets[0]);
        try std.testing.expectEqual(sockets[0], recycled);
        defer _ = std.c.close(recycled);
        exchange.cleanup_retry_at = 0;
        try std.testing.expect(!exchange.destroy());
        try std.testing.expect(std.c.fcntl(recycled, std.c.F.GETFL) >= 0);
        vtable.dirDeleteFile = std.testing.io.vtable.dirDeleteFile;
        exchange.cleanup_retry_at = 0;
        try std.testing.expect(exchange.destroy());
        destroyed = true;
        try std.testing.expectEqual(@as(u64, 23), host.scratch_used.load(.acquire));
        try std.testing.expect(std.c.fcntl(recycled, std.c.F.GETFL) >= 0);
        try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(retained_fd, std.c.F.GETFL));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "request-7-1.tmp", .{}));
    }
}

test "MySQL Host readiness reports doublewrite OFF while SQLite stays unchanged" {
    const protocol_reply = @import("protocol_reply.zig");
    var response: protocol.ResponseBuffer = .{};
    const id = "0123456789abcdef0123456789abcdef";
    var info: host_reply.HostInfo = .{ .store = id, .instance = @splat(1), .active_capacity = 2, .intake_capacity = 100, .descriptor_soft_limit = 1024, .started_at = 1792918800, .custody_occupied = 0, .paused = false, .connections = &.{}, .doublewrite = "OFF", .settings_digest = null };
    try response.render(host_reply.renderHostInfo, .{info});
    const status = try protocol_reply.parseHostInfo(response.slice(), id);
    try std.testing.expectEqualStrings("OFF", status.ready.innodb_doublewrite.?.slice());
    response.len = 0;
    info.store = "/sqlite";
    info.doublewrite = null;
    try response.render(host_reply.renderHostInfo, .{info});
    try std.testing.expect(std.mem.indexOf(u8, response.slice(), "innodb_doublewrite") == null);
    const shape = protocol.host_info_reply;
    const optional_bytes = protocol.shapeBytes(shape.doublewrite) + protocol.shapeBytes(shape.settings_digest);
    try std.testing.expect(response.slice().len <= protocol.max_host_info_response_bytes);
    try std.testing.expect(protocol.shapeBytes(shape.head) + optional_bytes <= protocol.max_host_info_response_bytes);
}

fn prepareTest(replies: *Replies, reply: *Reply, header: Header, request: *wire_request.Request, offer: ?*SessionEnvironments.Offer, parts: ?@import("InputCapture.zig").Loan) !void {
    var retained: ?named_scratch.Owner = null;
    defer std.debug.assert(retained == null);
    try replies.prepare(reply, .{
        .socket = -1,
        .drop = header.drop,
        .instance = header.instance,
        .needs_instance = header.route == .host_stop,
        .number = 0,
        .accepted_at_ns = 0,
        .request = request,
        .environment = offer,
        .parts = parts,
        .retained_scratch = &retained,
    });
}

fn sentBody(allocator: std.mem.Allocator, reply: *Reply) ![]u8 {
    const wire = try server_reply.sentWire(std.testing.io, allocator, reply);
    defer allocator.free(wire);
    if (std.mem.indexOf(u8, wire, "\r\n\r\n") == null) return error.MissingHeaders;
    return allocator.dupe(u8, server_reply.bodyOf(wire));
}

test "creation receipt survives dropped and failed reply allocation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    const request = try std.testing.allocator.create(wire_request.Request);
    defer std.testing.allocator.destroy(request);
    request.* = .{ .configure = try store_module.testingCompleteConfiguration("receipt-allocation", "", root, "model-a") };
    try request.configure.store.set(root);
    var header = Header{ .route = .configure, .content_length = 0 };
    var receipt_failure = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    host.allocator = receipt_failure.allocator();
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var reply: Reply = undefined;
    reply.init(std.testing.io, std.testing.allocator, null);
    defer reply.deinit();
    try std.testing.expectError(error.OutOfMemory, prepareTest(&replies, &reply, header, request, null, null));
    try std.testing.expect(!try storage.commandExists(request.configure.key.slice()));
    try std.testing.expectEqual(receipt_failure.allocated_bytes, receipt_failure.freed_bytes);
    var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    host.allocator = accounting.allocator();
    var output_failure = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    reply.deinit();
    replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    reply.init(std.testing.io, output_failure.allocator(), null);
    try prepareTest(&replies, &reply, header, request, null, null);
    try std.testing.expect(reply.next(0) == .retire);
    try std.testing.expect(try storage.commandExists(request.configure.key.slice()));
    try std.testing.expect(accounting.allocations > 0);
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
    reply.deinit();
    reply.init(std.testing.io, std.testing.allocator, null);
    try prepareTest(&replies, &reply, header, request, null, null);
    const first_body = try sentBody(std.testing.allocator, &reply);
    defer std.testing.allocator.free(first_body);
    try std.testing.expect(std.mem.indexOf(u8, first_body, "\"configuration\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_body, "\"replayed\":true") != null);
    const Session = protocol.Bounded(protocol.max_session_bytes);
    const readSession = struct {
        fn call(body: []const u8) !Session {
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
            defer parsed.deinit();
            return Session.from(parsed.value.object.get("answer").?.object.get("session").?.string);
        }
    }.call;
    const first_session = try readSession(first_body);
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
    reply.deinit();
    try prepareTest(&replies, &reply, header, request, null, null);
    const replayed_body = try sentBody(std.testing.allocator, &reply);
    defer std.testing.allocator.free(replayed_body);
    try std.testing.expectEqualStrings(first_session.slice(), (try readSession(replayed_body)).slice());
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
    reply.deinit();
    try request.configure.key.set("receipt-drop");
    header.drop = .after_commit;
    try prepareTest(&replies, &reply, header, request, null, null);
    try std.testing.expect(reply.next(0) == .retire);
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
    header.drop = .none;
    try prepareTest(&replies, &reply, header, request, null, null);
    const dropped_body = try sentBody(std.testing.allocator, &reply);
    defer std.testing.allocator.free(dropped_body);
    try std.testing.expect(std.mem.indexOf(u8, dropped_body, "\"configuration\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dropped_body, "\"replayed\":true") != null);
    const dropped_session = try readSession(dropped_body);
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
    reply.deinit();
    try prepareTest(&replies, &reply, header, request, null, null);
    const dropped_replay = try sentBody(std.testing.allocator, &reply);
    defer std.testing.allocator.free(dropped_replay);
    try std.testing.expectEqualStrings(dropped_session.slice(), (try readSession(dropped_replay)).slice());
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
}

test "session archive renders accepted intent and completion for both archive and restore" {
    const protocol_reply = @import("protocol_reply.zig");
    var command: protocol.SessionArchiveCommand = .{};
    try command.session.set("k7m2qx");
    inline for (.{ false, true }) |archived| {
        command.archived = archived;
        for (std.meta.tags(protocol.SessionStopCompletion)) |completion| {
            for ([_]bool{ false, true }) |replayed| {
                var response: protocol.ResponseBuffer = .{};
                try response.render(host_reply.renderMutationReply(.session_archive), .{ command.session.slice(), store_module.SessionArchiveReply{ .accepted = .{
                    .replayed = replayed,
                    .archived = archived,
                    .completion = completion,
                } } });
                const decoded = try protocol_reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "k7m2qx", .{ .session_archive = .{ .archived = archived } }).answer;
                try std.testing.expectEqual(replayed, decoded.replayed);
                try std.testing.expectEqual(archived, decoded.result.accepted.session_archive.archived);
                try std.testing.expectEqual(completion, decoded.result.accepted.session_archive.completion);
            }
        }
    }
    for (std.meta.tags(protocol.SessionArchiveRejection)) |code| {
        var response: protocol.ResponseBuffer = .{};
        try response.render(host_reply.renderMutationReply(.session_archive), .{ command.session.slice(), store_module.SessionArchiveReply{ .rejected = .{ .replayed = true, .code = code } } });
        const decoded = try protocol_reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "k7m2qx", .{ .session_archive = .{ .archived = true } }).answer;
        try std.testing.expectEqualStrings(@tagName(code), decoded.result.rejected.slice());
    }
}

test "inline skills suggestions answer heap exhaustion as busy, not a catalog refusal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    try lease.paths.store_identity.set("s");
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;
    var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
    var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"skill_suggestions\",\"store\":\"s\",\"workspace\":\"{s}\",\"prefix\":\"\"}}", .{root});
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var sockets: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
        defer _ = std.c.close(sockets[1]);
        try setNonblocking(sockets[0]);
        var header_buffer: [256]u8 = undefined;
        try writeAll(std.testing.io, sockets[1], try std.fmt.bufPrint(&header_buffer, "POST /v1/skill-suggestions HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: {d}\r\n\r\n", .{request.len}));
        try writeAll(std.testing.io, sockets[1], request);
        const exchange = try std.testing.allocator.create(Intake.Exchange);
        exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = std.math.maxInt(i128) };
        defer std.debug.assert(exchange.destroy());
        try exchange.read();
        try std.testing.expectEqual(.ready, exchange.state);
        const reply = try exchange.ensureReply();
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        host.allocator = failing.allocator();
        replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
        exchange.apply(.prepare);
        exchange.prepare() catch |err| exchange.fail(err);
        host.allocator = std.testing.allocator;
        replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        test_owner = Intake.parts(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), host.limits.client_send_buffer_bytes, &replies);
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
        const status = reply.header[0..reply.header_length];
        if (!failing.has_induced_failure) {
            try std.testing.expect(std.mem.startsWith(u8, status, "HTTP/1.1 200 "));
            break;
        }
        try std.testing.expect(std.mem.startsWith(u8, status, "HTTP/1.1 503 "));
    }
    try std.testing.expect(fail_index > 0);
}

test "SH-51 a route that cannot serve a parts value refuses it as ordinary and leaves the Host serving" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    try lease.paths.store_identity.set("s");
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try store_module.testingCompleteConfiguration("parts-config", "", try store_module.testingCanonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    configure.configuration.tools = try .of(&.{"read_image"});
    const session = (try storage.configure(&configure, .{})).accepted.session;
    try store_module.testingSubmitMessage(&storage, &tmp, "parts-task", "parts-task", session.slice(), "look");
    const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const call: store_module.TestingCall = .{ .item_id = "parts-call", .name = "read_image", .encoded_call_id = "parts-call", .decoded_call_id = "parts-call", .encoded_arguments = "{\\\"path\\\":\\\"image.png\\\"}", .decoded_arguments = "{\"path\":\"image.png\"}" };
    try store_module.settleCallsForTesting(&storage, &tmp, attempt, "parts-call", &.{call});
    const selected = (try storage.nextAction(.read_image, .fromFree(1, false))).?;
    const effect = (try storage.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    try store_module.testing.settleTestActionParts(&storage, &tmp, effect, &.{.{ .bytes = png, .kind = .{ .image = .{} } }});
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleAnswerItemsForTesting(&storage, &tmp, continuation, &.{"{\"type\":\"message\",\"id\":\"parts-answer\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
    try store_module.testing.submitTestMessagePartsWithSkills(&storage, &tmp, "parts-message", session.slice(), &.{
        .{ .bytes = "before" }, .{ .bytes = png, .kind = .{ .image = .{} } }, .{ .bytes = "after" },
    }, null);
    _ = (try storage.admitNextModelAttempt(.{})).?;
    try std.testing.expect(!storage.isFenced());

    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;
    const head = "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"";
    const Read = struct { path: []const u8, body: []const u8, status: []const u8 = "200", has: ?[]const u8 = null };
    const result_position = try store_module.testing.queryU64(&storage, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{selected.action_id});
    const text_admission = try store_module.testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{"parts-task"});
    const action_owner = try std.fmt.allocPrint(arena, "\"owner\":{{\"action\":\"{d}\"}}", .{selected.action_id});
    const parts_admission = try store_module.testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{"parts-message"});
    const admission_position = try store_module.testing.queryU64(&storage, "SELECT admission_position FROM admission WHERE admission_id=?1", .{parts_admission});
    const message_position = try store_module.testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE source_admission_id=?1", .{parts_admission});
    const message_owner = try std.fmt.allocPrint(arena, "\"owner\":{{\"message\":\"{d}\"}}", .{parts_admission});
    const reads = [_]Read{
        .{ .path = "read-action", .body = try std.fmt.allocPrint(arena, head ++ "read_action\",\"store\":\"s\",\"session\":\"{s}\",\"action\":\"{d}\"}}", .{ session.slice(), selected.action_id }), .has = action_owner },
        .{ .path = "activity-page", .body = try std.fmt.allocPrint(arena, head ++ "activity_page\",\"store\":\"s\",\"session\":\"{s}\",\"end\":null,\"position\":\"0\",\"ordinal\":null,\"direction\":\"forward\",\"kinds\":[\"admission\",\"user\",\"assistant\",\"call\",\"tool_result\"],\"limit\":\"16\"}}", .{session.slice()}), .has = action_owner },
        .{ .path = "activity-page", .body = try std.fmt.allocPrint(arena, head ++ "activity_page\",\"store\":\"s\",\"session\":\"{s}\",\"end\":null,\"position\":\"0\",\"ordinal\":null,\"direction\":\"forward\",\"kinds\":[\"admission\",\"user\",\"assistant\",\"call\",\"tool_result\"],\"limit\":\"16\"}}", .{session.slice()}), .has = message_owner },
        .{ .path = "observe-command", .body = try std.fmt.allocPrint(arena, head ++ "observe_command\",\"store\":\"s\",\"key\":\"parts-message\"}}", .{}), .has = "\"type\":\"parts\"" },
        .{ .path = "inspect-session", .body = try std.fmt.allocPrint(arena, head ++ "inspect_session\",\"store\":\"s\",\"session\":\"{s}\"}}", .{session.slice()}) },
        .{ .path = "activity-search", .body = try std.fmt.allocPrint(arena, head ++ "activity_search\",\"store\":\"s\",\"session\":\"{s}\",\"query\":\"after\",\"kinds\":[\"admission\",\"user\",\"tool_result\"],\"before_position\":null,\"before_ordinal\":null,\"limit\":\"16\"}}", .{session.slice()}), .has = "\"part\":\"2\"" },
        .{ .path = "list-sessions", .body = try std.fmt.allocPrint(arena, head ++ "list_sessions\",\"store\":\"s\",\"workspace\":null,\"after\":\"0\",\"ceiling\":\"0\"}}", .{}) },
        .{ .path = "read-action-arguments", .body = try std.fmt.allocPrint(arena, head ++ "read_action_arguments\",\"store\":\"s\",\"session\":\"{s}\",\"action\":\"{d}\"}}", .{ session.slice(), selected.action_id }) },
        .{ .path = "read-action-call-id", .body = try std.fmt.allocPrint(arena, head ++ "read_action_call_id\",\"store\":\"s\",\"session\":\"{s}\",\"action\":\"{d}\"}}", .{ session.slice(), selected.action_id }) },
        .{ .path = "read-result", .body = try std.fmt.allocPrint(arena, head ++ "read_result\",\"store\":\"s\",\"key\":\"parts-message\"}}", .{}), .status = "409", .has = "result_not_ready" },
        .{ .path = "activity-content", .body = try std.fmt.allocPrint(arena, head ++ "activity_content\",\"store\":\"s\",\"session\":\"{s}\",\"position\":\"{d}\",\"ordinal\":\"0\"}}", .{ session.slice(), admission_position }), .status = "409", .has = "ContentIsParts" },
        .{ .path = "activity-content", .body = try std.fmt.allocPrint(arena, head ++ "activity_content\",\"store\":\"s\",\"session\":\"{s}\",\"position\":\"{d}\",\"ordinal\":\"0\"}}", .{ session.slice(), message_position }), .status = "409", .has = "ContentIsParts" },
        .{ .path = "activity-content", .body = try std.fmt.allocPrint(arena, head ++ "activity_content\",\"store\":\"s\",\"session\":\"{s}\",\"position\":\"{d}\",\"ordinal\":\"1\"}}", .{ session.slice(), result_position }), .status = "409", .has = "ContentIsParts" },
        .{ .path = "read-action", .body = try std.fmt.allocPrint(arena, head ++ "read_action\",\"store\":\"s\",\"session\":\"{s}\",\"action\":\"{d}\",\"offset\":\"1\"}}", .{ session.slice(), selected.action_id }), .status = "400", .has = "invalid_cursor" },
        .{ .path = "public-parts", .body = try std.fmt.allocPrint(arena, head ++ "public_parts\",\"store\":\"s\",\"session\":\"{s}\",\"owner\":{{\"message\":\"{d}\"}}}}", .{ session.slice(), text_admission }), .status = "409", .has = "ContentIsText" },
        .{ .path = "public-part-content", .body = try std.fmt.allocPrint(arena, head ++ "public_part_content\",\"store\":\"s\",\"session\":\"{s}\",\"owner\":{{\"message\":\"{d}\"}},\"part\":\"0\",\"start\":\"0\"}}", .{ session.slice(), text_admission }), .status = "409", .has = "ContentIsText" },
        .{ .path = "read-result", .body = try std.fmt.allocPrint(arena, head ++ "read_result\",\"store\":\"s\",\"key\":\"parts-task\"}}", .{}), .has = "Done." },
    };
    const Answer = struct { status: []const u8, body: []const u8 };
    const exchangeRead = struct {
        fn run(serving: *Fixture, allocator: std.mem.Allocator, read: Read) !Answer {
            var helper_execution: execution_owner.Execution = undefined;
            helper_execution.init(&.{}, null, serving.lifecycle, &serving.scratch_used, null);
            var replies = Replies.init(server_replies.testing_parts.sharedOf(serving), server_replies.testing_parts.factsOf(serving), &helper_execution);
            var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(serving), server_replies.testing_parts.factsOf(serving), serving.limits.client_send_buffer_bytes, &replies);
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try setNonblocking(sockets[0]);
            var header_buffer: [256]u8 = undefined;
            try writeAll(std.testing.io, sockets[1], try std.fmt.bufPrint(&header_buffer, "POST /v1/{s} HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: {d}\r\n\r\n", .{ read.path, read.body.len }));
            try writeAll(std.testing.io, sockets[1], read.body);
            const exchange = try std.testing.allocator.create(Intake.Exchange);
            exchange.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = std.math.maxInt(i128) };
            defer std.debug.assert(exchange.destroy());
            try exchange.read();
            try std.testing.expectEqual(.ready, exchange.state);
            const reply = try exchange.ensureReply();
            exchange.apply(.prepare);
            exchange.prepare() catch |err| exchange.fail(err);
            return .{
                .status = try allocator.dupe(u8, reply.header[0..reply.header_length]),
                .body = try allocator.dupe(u8, switch (reply.body) {
                    .json => |bytes| bytes,
                    .content => content: {
                        try reply.fill();
                        break :content reply.window[0..reply.window_length];
                    },
                    else => "",
                }),
            };
        }
    }.run;

    for (reads) |read| {
        const answer = try exchangeRead(&host, arena, read);
        const status = std.mem.startsWith(u8, answer.status, "HTTP/1.1 ") and std.mem.startsWith(u8, answer.status["HTTP/1.1 ".len..], read.status);
        const carries = if (read.has) |member| std.mem.indexOf(u8, answer.body, member) != null else true;
        if (!status or !carries or storage.isFenced() or !host.lifecycle.launchAllowed()) {
            std.debug.print("{s}: expected {s} with {?s}, got {s}{s}\n", .{ read.path, read.status, read.has, answer.status, answer.body });
            return error.TestUnexpectedResult;
        }
    }

    for ([_][]const u8{ "arguments", "call_id" }) |field| {
        const content_id = try store_module.testing.queryU64(&storage, "SELECT CASE ?2 WHEN 'arguments' THEN t.arguments_content_id ELSE t.call_id_content_id END FROM model_output_item t " ++
            "JOIN action_operation a ON a.parent_operation_id=t.operation_id AND a.call_ordinal=t.call_ordinal WHERE a.action_id=?1", .{ selected.action_id, field });
        try store_module.testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
        const path, const kind = if (std.mem.eql(u8, field, "arguments")) .{ "read-action-arguments", "read_action_arguments" } else .{ "read-action-call-id", "read_action_call_id" };
        const answer = try exchangeRead(&host, arena, .{ .path = path, .body = try std.fmt.allocPrint(arena, head ++ "{s}\",\"store\":\"s\",\"session\":\"{s}\",\"action\":\"{d}\"}}", .{ kind, session.slice(), selected.action_id }) });
        try std.testing.expect(std.mem.startsWith(u8, answer.status, "HTTP/1.1 409 "));
        try std.testing.expectEqualStrings("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"action_unavailable\",\"code\":\"ContentNotFound\"}", answer.body);
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
    }

    try store_module.testingFailReadsOf(&storage, "action_operation");
    const failed = try exchangeRead(&host, arena, reads[0]);
    try std.testing.expect(std.mem.indexOf(u8, failed.body, "canonical_store_failure") != null);
    try std.testing.expect(storage.isFenced() and !host.lifecycle.launchAllowed());
}

test "INS-11 public part content windows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    try lease.paths.store_identity.set("s");
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try store_module.testingCanonicalCwd(std.testing.io, &workspace_buffer);
    var own_configure = try store_module.testingCompleteConfiguration("parts-own", "", workspace, "model-a");
    const own = (try storage.configure(&own_configure, .{})).accepted.session;
    var foreign_configure = try store_module.testingCompleteConfiguration("parts-foreign", "", workspace, "model-a");
    const foreign = (try storage.configure(&foreign_configure, .{})).accepted.session;
    var text: [5000]u8 = undefined;
    for (&text, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    var name: @import("input_parts.zig").Name = .{};
    try name.set("cat \"雪\".png");
    try store_module.testing.submitTestMessageParts(&storage, &tmp, "parts-mixed", own.slice(), &.{
        .{ .bytes = &text }, .{ .bytes = png, .kind = .{ .image = .{ .assertion = .png, .name = name } } },
    });
    try store_module.testing.submitTestMessageParts(&storage, &tmp, "parts-text", own.slice(), &.{.{ .bytes = "only text" }});
    const mixed = try store_module.testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{"parts-mixed"});
    const only_text = try store_module.testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{"parts-text"});
    const manifest = manifest: {
        var reader = try store_module.PublicParts.Reader.init(own, .{ .message = mixed });
        defer reader.deinit();
        while (true) switch (try storage.readPublicParts(&reader)) {
            .certified => |value| break :manifest value.identity,
            .done => return error.TestUnexpectedResult,
            .pending, .part => {},
        };
    };

    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var retention = output_retention.Queue.initialize(host.io, root, .{ .used = &host.scratch_used, .limit = 9000 }, &.{});
    host.retention = &retention;

    const Answer = struct { header: []const u8, body: []const u8 };
    const exchange = struct {
        fn run(serving: *Fixture, allocator: std.mem.Allocator, path: []const u8, body: []const u8) !Answer {
            var helper_execution: execution_owner.Execution = undefined;
            helper_execution.init(&.{}, null, serving.lifecycle, &serving.scratch_used, null);
            var replies = Replies.init(server_replies.testing_parts.sharedOf(serving), server_replies.testing_parts.factsOf(serving), &helper_execution);
            var test_owner = Intake.parts(server_replies.testing_parts.sharedOf(serving), server_replies.testing_parts.factsOf(serving), serving.limits.client_send_buffer_bytes, &replies);
            var sockets: [2]c_int = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
            defer _ = std.c.close(sockets[1]);
            try setNonblocking(sockets[0]);
            var header_buffer: [256]u8 = undefined;
            try writeAll(std.testing.io, sockets[1], try std.fmt.bufPrint(&header_buffer, "POST /v1/{s} HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\nContent-Length: {d}\r\n\r\n", .{ path, body.len }));
            try writeAll(std.testing.io, sockets[1], body);
            const intake = try std.testing.allocator.create(Intake.Exchange);
            intake.* = .{ .owner = &test_owner, .fd = sockets[0], .accepted_at_ns = 0, .deadline = std.math.maxInt(i128) };
            defer std.debug.assert(intake.destroy());
            try intake.read();
            try std.testing.expectEqual(.ready, intake.state);
            const reply = try intake.ensureReply();
            intake.prepare() catch |err| intake.fail(err);
            try sendReply(serving.io, sockets[0], reply);
            var received: std.ArrayList(u8) = .empty;
            var chunk: [4096]u8 = undefined;
            while (true) {
                const count = std.c.recv(sockets[1], &chunk, chunk.len, std.c.MSG.DONTWAIT);
                if (count <= 0) break;
                try received.appendSlice(allocator, chunk[0..@intCast(count)]);
            }
            const split = (std.mem.indexOf(u8, received.items, "\r\n\r\n") orelse return error.MissingHeaders) + 4;
            return .{ .header = received.items[0..split], .body = received.items[split..] };
        }
    }.run;
    const head = "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"";

    const list = try exchange(&host, arena, "public-parts", try std.fmt.allocPrint(arena, head ++ "public_parts\",\"store\":\"s\",\"session\":\"{s}\",\"owner\":{{\"message\":\"{d}\"}}}}", .{ own.slice(), mixed }));
    try std.testing.expect(std.mem.startsWith(u8, list.header, "HTTP/1.1 200 "));
    const expected_list = try std.fmt.allocPrint(arena, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"public_parts\",\"session\":\"{s}\",\"value\":{{\"type\":\"parts\",\"bytes\":\"{d}\",\"sha256\":\"{s}\",\"owner\":{{\"message\":\"{d}\"}}}},\"parts\":[" ++
        "{{\"ordinal\":\"0\",\"type\":\"text\",\"bytes\":\"5000\",\"sha256\":\"{s}\"}}," ++
        "{{\"ordinal\":\"1\",\"type\":\"image\",\"mime\":\"image/png\",\"width\":\"1\",\"height\":\"1\",\"name\":\"cat \\\"雪\\\".png\",\"bytes\":\"{d}\",\"sha256\":\"{s}\"}}]}}", .{
        own.slice(),                                               manifest.length, std.fmt.bytesToHex(manifest.digest, .lower),             mixed,
        std.fmt.bytesToHex(protocol.contentDigest(&text), .lower), png.len,         std.fmt.bytesToHex(protocol.contentDigest(png), .lower),
    });
    try std.testing.expectEqualStrings(expected_list, list.body);

    const Read = struct { session: []const u8, owner: []const u8, part: u32, start: u64, stream: bool = false, bytes: ?[]const u8 = null, next: u64 = 0, refusal: []const u8 = "" };
    const message = try std.fmt.allocPrint(arena, "{{\"message\":\"{d}\"}}", .{mixed});
    const text_message = try std.fmt.allocPrint(arena, "{{\"message\":\"{d}\"}}", .{only_text});
    const reads = [_]Read{
        .{ .session = own.slice(), .owner = message, .part = 0, .start = 0, .bytes = text[0..4096], .next = 4096 },
        .{ .session = own.slice(), .owner = message, .part = 0, .start = 100, .bytes = text[100..4196], .next = 4196 },
        .{ .session = own.slice(), .owner = message, .part = 0, .start = 4096, .bytes = text[4096..], .next = 5000 },
        .{ .session = own.slice(), .owner = message, .part = 0, .start = 0, .stream = true, .bytes = &text, .next = 5000 },
        .{ .session = own.slice(), .owner = message, .part = 0, .start = 5000, .bytes = "", .next = 5000 },
        .{ .session = own.slice(), .owner = message, .part = 0, .start = 5001, .refusal = "RangeOutOfBounds" },
        .{ .session = own.slice(), .owner = message, .part = 1, .start = 0, .bytes = png, .next = png.len },
        .{ .session = own.slice(), .owner = message, .part = 1, .start = 0, .stream = true, .bytes = png, .next = png.len },
        .{ .session = own.slice(), .owner = message, .part = 2, .start = 0, .refusal = "ContentNotFound" },
        .{ .session = own.slice(), .owner = text_message, .part = 0, .start = 0, .refusal = "ContentIsText" },
        .{ .session = foreign.slice(), .owner = message, .part = 0, .start = 0, .refusal = "ContentNotFound" },
        .{ .session = own.slice(), .owner = "{\"action\":\"1\"}", .part = 0, .start = 0, .refusal = "ContentNotFound" },
    };
    for (reads) |read| {
        const answer = try exchange(&host, arena, "public-part-content", try std.fmt.allocPrint(arena, head ++ "public_part_content\",\"store\":\"s\",\"session\":\"{s}\",\"owner\":{s},\"part\":\"{d}\",\"start\":\"{d}\"{s}}}", .{ read.session, read.owner, read.part, read.start, if (read.stream) ",\"stream\":true" else "" }));
        if (read.bytes) |bytes| {
            const total: u64 = if (read.part == 0) text.len else png.len;
            const headers = try std.fmt.allocPrint(arena, "Content-Length: {d}\r\nX-Rui-Content-Bytes: {d}\r\nX-Rui-Next-Offset: {d}\r\n", .{ bytes.len, total, read.next });
            try std.testing.expect(std.mem.startsWith(u8, answer.header, "HTTP/1.1 200 "));
            try std.testing.expect(std.mem.indexOf(u8, answer.header, headers) != null);
            try std.testing.expectEqualSlices(u8, bytes, answer.body);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, answer.header, "HTTP/1.1 409 "));
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"parts_unavailable\",\"code\":\"{s}\"}}", .{read.refusal}), answer.body);
        }
    }
    for ([_][2][]const u8{ .{ own.slice(), text_message }, .{ foreign.slice(), message } }, [_][]const u8{ "ContentIsText", "ContentNotFound" }) |pair, code| {
        const answer = try exchange(&host, arena, "public-parts", try std.fmt.allocPrint(arena, head ++ "public_parts\",\"store\":\"s\",\"session\":\"{s}\",\"owner\":{s}}}", .{ pair[0], pair[1] }));
        try std.testing.expect(std.mem.indexOf(u8, answer.body, code) != null and std.mem.startsWith(u8, answer.header, "HTTP/1.1 409 "));
    }
    try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
}

test "SH-53 a dispatch fence records its reason in the Host diagnostics file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = try HostDiagnostics.open(io, tmp.dir, HostDiagnostics.default_cap_bytes);
    defer writer.close();

    var unattached = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined };
    var unattached_parts: TestParts = undefined;
    unattached_parts.attach(&unattached, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &unattached_parts.lifecycle, &unattached.scratch_used, null);
    unattached.lifecycle.fenceDispatch("before readiness", error.Unattached);
    try std.testing.expect(unattached.lifecycle.stopping());

    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    writer.record("ready", "serving");
    host.lifecycle.attachDiagnostics(&writer);
    host.lifecycle.retainDispatchFence("retained cleanup", error.Retained);
    host.lifecycle.retainDispatchFence("retained again", error.RetainedAgain);
    host.lifecycle.fenceDispatch("Action status observation", error.InputPartsNotSupported);
    host.lifecycle.fenceDispatch("second fence", error.Later);
    try std.testing.expect(host.lifecycle.stopping());

    var buffer: [4096]u8 = undefined;
    const bytes = try tmp.dir.readFile(io, "diagnostics/host-1.jsonl", &buffer);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    const expected = [_][]const u8{
        "\"classification\":\"startup\",\"phase\":\"ready\",\"detail\":\"serving\"}",
        "\"classification\":\"fenced\",\"phase\":\"retained cleanup\",\"detail\":\"Retained\"}",
        "\"classification\":\"stopping\",\"phase\":\"Action status observation\",\"detail\":\"InputPartsNotSupported\"}",
    };
    for (expected) |suffix| try std.testing.expect(std.mem.endsWith(u8, lines.next() orelse "", suffix));
    try std.testing.expectEqual(null, lines.next());
}

test "Host startup offers a clashing MCP tool under its prefix and keeps a large MCP catalog" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const listed_count = 1300;
    const built_ins = tools.built_in_tool_set.records.len;
    for ([_]bool{ false, true }) |large| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
        defer storage.close() catch unreachable;
        var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer json.deinit();
        try json.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[");
        if (large) {
            for (0..listed_count) |i| {
                if (i != 0) try json.writer.writeByte(',');
                try json.writer.print("{{\"name\":\"tool_{d}\",\"inputSchema\":{{\"type\":\"object\"}}}}", .{i});
            }
        } else try json.writer.writeAll("{\"name\":\"bash\",\"inputSchema\":{\"type\":\"object\"}}");
        try json.writer.writeAll("]}}");
        const reply = try std.fmt.allocPrint(std.testing.allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ json.written().len, json.written() });
        defer std.testing.allocator.free(reply);
        var script: Script = .{ .reply = reply };
        try script.start();
        defer script.stop();
        var server: server_mcp_settings.Server = .{ .background_after_ms = null };
        try server.label.set("docs");
        @memcpy(server.transport.http.token.bytes[0..6], "secret");
        server.transport.http.token.len = 6;
        var url: [128]u8 = undefined;
        try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
        try server.attach(&mcp_client);
        var servers = [_]server_mcp_settings.Server{server};
        var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
        defer owner.deinit();
        try offerMcpTools(std.testing.io, std.testing.allocator, &storage, &owner, null);
        var snapshot_tools = (try storage.readHostToolSet(std.testing.allocator)).?;
        defer snapshot_tools.deinit(std.testing.allocator);
        const offered = snapshot_tools.toolSet();
        if (large) {
            try std.testing.expectEqual(built_ins + listed_count, offered.records.len);
            try std.testing.expectEqual(@as(u64, 0), owner.status(0).left_out);
            try std.testing.expectEqual(@as(u64, listed_count), owner.status(0).tools);
        } else {
            try std.testing.expectEqual(tools.Owner.rui, offered.records[offered.find("bash").?].owner);
            try std.testing.expectEqualStrings("bash", offered.records[offered.find("docs__bash").?].remote_name);
            try std.testing.expectEqual(@as(u64, 0), owner.status(0).left_out);
        }
    }
}

test "Host startup recovers the last full MCP catalog when a later page fails after restart" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const Script = @import("mcp/test_server.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var transport: @import("mcp/Transport.zig") = undefined;
    try transport.init(allocator, io, .{});
    defer transport.deinit();
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"saved\",\"description\":\"");
    try body.writer.splatByteAll('s', 524289);
    try body.writer.writeAll("\",\"inputSchema\":{}}]}}");
    const full = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.written().len, body.written() });
    defer allocator.free(full);
    const partial = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"partial\",\"inputSchema\":{}}],\"nextCursor\":\"more\"}}");
    const down = "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var used: std.atomic.Value(u64) = .init(0);
    for ([_]bool{ false, true }) |restart| {
        try std.testing.expectEqual(0, used.load(.acquire));
        var script: Script = if (restart) .{ .reply = partial, .more = &.{down} } else .{ .reply = full };
        try script.start();
        defer script.stop();
        var server: server_mcp_settings.Server = .{ .background_after_ms = null };
        try server.label.set("docs");
        var url: [128]u8 = undefined;
        try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
        try server.attach(&transport);
        var servers = [_]server_mcp_settings.Server{server};
        var owner = try server_mcp_relist.Relist.init(allocator, &servers, 1);
        defer owner.deinit();
        owner.catalog_storage.budget.used = &used;
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStoreToolSet(&storage, &tmp, io, null);
        defer storage.close() catch unreachable;
        try offerMcpTools(io, allocator, &storage, &owner, null);
        var snapshot_tools = (try storage.readHostToolSet(std.testing.allocator)).?;
        defer snapshot_tools.deinit(std.testing.allocator);
        const set = snapshot_tools.toolSet();
        try std.testing.expect(set.valid());
        try std.testing.expect(set.find("partial") == null);
        const text = set.records[set.find("saved") orelse return error.MissingSavedTool].description;
        try std.testing.expectEqual(524289, text.len);
        try std.testing.expect(std.mem.allEqual(u8, text, 's'));
        try std.testing.expectEqual(@as(usize, if (restart) 2 else 1), script.requests.load(.acquire));
    }
    try std.testing.expectEqual(0, used.load(.acquire));
}

test "Host startup projects MCP offers after a changed listing and restart" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const testing = store_module.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session: protocol.Bounded(protocol.max_session_bytes) = .{};
    const replies = [_][]const u8{
        Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"fetch_page\",\"description\":\"old page\",\"inputSchema\":{\"type\":\"object\"}}]}}"),
        Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"fetch_page\",\"description\":\"new page\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"readOnlyHint\":true}}]}}"),
    };
    for (replies, 0..) |reply, round| {
        var script: Script = .{ .reply = reply };
        try script.start();
        defer script.stop();
        var storage: store_module.Store = undefined;
        try testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
        defer storage.close() catch unreachable;
        var server: server_mcp_settings.Server = .{ .background_after_ms = null };
        try server.label.set("docs");
        @memcpy(server.transport.http.token.bytes[0..6], "secret");
        server.transport.http.token.len = 6;
        var url: [128]u8 = undefined;
        try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
        try server.attach(&mcp_client);
        var servers = [_]server_mcp_settings.Server{server};
        var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
        defer owner.deinit();
        try offerMcpTools(std.testing.io, std.testing.allocator, &storage, &owner, null);
        if (round == 0) {
            var cwd: [protocol.max_workspace_bytes]u8 = undefined;
            var configure = try testing.completeConfiguration("restart-mcp-config", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
            configure.configuration.tools = try .of(&.{"fetch_page"});
            session = (try storage.configure(&configure, .{})).accepted.session;
        }
        const key = if (round == 0) "restart-mcp-first" else "restart-mcp-next";
        try testing.submitTestMessage(&storage, &tmp, key, key, session.slice(), "read page");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT settings_revision FROM model_call WHERE operation_id=?1", .{binding.operation_id}));
        const description = protocol.contentDigest(if (round == 0) "old page" else "new page");
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_call m JOIN session_revision r ON r.session_ref=m.session_ref AND r.revision=m.settings_revision JOIN tool_set_member tm ON tm.tool_set_id=m.tool_set_id JOIN tool_record t ON t.tool_record_id=tm.tool_record_id JOIN content c ON c.content_id=t.description_content_id WHERE m.operation_id=?1 AND c.digest=?2", .{ binding.operation_id, testing.Blob{ .bytes = &description } }));
        try testing.settleItemsForTesting(&storage, &tmp, binding, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
        try std.testing.expect(script.request_received.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, script.seen[0..script.seen_len], "tools/list") != null);
        try std.testing.expect(!storage.isFenced());
    }
}

test "startup publishes every first list in one merge, so a tool moving between servers does not collide with its saved copy" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const reply = struct {
        fn of(comptime name: []const u8) []const u8 {
            return Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"" ++ name ++ "\",\"inputSchema\":{\"type\":\"object\"}}]}}");
        }
    }.of;
    const rounds = [_][2][]const u8{ .{ reply("search"), reply("other") }, .{ reply("find"), reply("search") } };
    for (rounds, [_][]const u8{ "a", "b" }) |round, search_owner| {
        var a: Script = .{ .reply = round[0] };
        try a.start();
        defer a.stop();
        var b: Script = .{ .reply = round[1] };
        try b.start();
        defer b.stop();
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
        defer storage.close() catch unreachable;
        var servers = [_]server_mcp_settings.Server{ .{ .background_after_ms = null }, .{ .background_after_ms = null } };
        var urls: [2][128]u8 = undefined;
        for (&servers, &urls, [_][]const u8{ "a", "b" }, [_]u16{ a.port, b.port }) |*server, *url, name, port| {
            try server.label.set(name);
            @memcpy(server.transport.http.token.bytes[0..6], "secret");
            server.transport.http.token.len = 6;
            try server.transport.http.url.set(try std.fmt.bufPrint(url, "http://127.0.0.1:{d}/mcp", .{port}));
            try server.attach(&mcp_client);
        }
        var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
        defer owner.deinit();
        try offerMcpTools(std.testing.io, std.testing.allocator, &storage, &owner, null);
        var snapshot_tools = (try storage.readHostToolSet(std.testing.allocator)).?;
        defer snapshot_tools.deinit(std.testing.allocator);
        const set = snapshot_tools.toolSet();
        try std.testing.expectEqualStrings(search_owner, set.records[set.find("search").?].server);
    }
}

test "a server that was down at startup is listed by a backoff retry and the next Operation is offered its tools" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const testing = store_module.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    var down: Script = .{ .reply = "" };
    try down.start();
    down.stop();
    var servers = [_]server_mcp_settings.Server{.{ .background_after_ms = null }};
    try servers[0].label.set("docs");
    @memcpy(servers[0].transport.http.token.bytes[0..6], "secret");
    servers[0].transport.http.token.len = 6;
    var url: [128]u8 = undefined;
    try servers[0].transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{down.port}));
    try servers[0].attach(&mcp_client);
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    try offerMcpTools(std.testing.io, std.testing.allocator, &storage, &owner, null);
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "remote_lookup")));
    try std.testing.expectEqual(relist.Last.failed, owner.rows[0].slot.last);

    const description = "remote page";
    var up: Script = .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"remote_lookup\",\"description\":\"" ++ description ++ "\",\"inputSchema\":{\"type\":\"object\"}}]}}") };
    try up.start();
    defer up.stop();
    try servers[0].transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{up.port}));
    try servers[0].attach(&mcp_client);

    const retry_at = owner.rows[0].slot.retry_at_ms;
    var publish_failure: ?anyerror = null;
    try std.testing.expect(!owner.service(&storage, retry_at - 1, &publish_failure));
    try std.testing.expectEqual(@as(?anyerror, null), publish_failure);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(std.testing.io, &storage, retry_at));
    try std.testing.expectEqual(relist.Last.listed, owner.rows[0].slot.last);
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "remote_lookup")));

    var session: protocol.Bounded(protocol.max_session_bytes) = .{};
    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try testing.completeConfiguration("retry-mcp-config", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
    configure.configuration.tools = try .of(&.{"remote_lookup"});
    session = (try storage.configure(&configure, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "retry-mcp-next", "retry-mcp-next", session.slice(), "read page");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const offered_digest = protocol.contentDigest(description);
    try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_call m JOIN tool_set_member tm ON tm.tool_set_id=m.tool_set_id JOIN tool_record t ON t.tool_record_id=tm.tool_record_id JOIN content c ON c.content_id=t.description_content_id WHERE m.operation_id=?1 AND c.digest=?2", .{ binding.operation_id, testing.Blob{ .bytes = &offered_digest } }));
    try std.testing.expect(!storage.isFenced());
}

test "SIGINT, SIGTERM and SIGHUP ask the Host to stop once through intake's loop, in every phase" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store", .{root});
    var wake: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &wake));
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    for (wake) |fd| try setNonblocking(fd);
    StopSignals.attach(wake[1]);
    defer StopSignals.detach();
    inline for (StopSignals.signals) |signal| for (std.enums.values(server_host.Phase)) |before| {
        errdefer std.debug.print("signal {t}, phase before it: {t}\n", .{ signal, before });
        StopSignals.asked.store(false, .release);
        var lease = try platform.StoreLease.acquire(io, path);
        defer lease.release();
        try lease.prepareForServing(false);
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = undefined };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
        _ = host.lifecycle.advance(before);
        applyStop(host.lifecycle);
        try std.testing.expectEqual(before, host.lifecycle.phase.load(.acquire));
        try std.testing.expectEqual(platform.StoreLease.LastStop.unasked, platform.StoreLease.lastStop(io, path));
        StopSignals.handle(signal);
        var bytes: [8]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 1), std.c.read(wake[0], &bytes, bytes.len));
        try std.testing.expectEqual(before, host.lifecycle.phase.load(.acquire));
        applyStop(host.lifecycle);
        try std.testing.expect(host.lifecycle.stopping());
        const recorded: platform.StoreLease.LastStop = if (before != .stopping) .asked else .unasked;
        try std.testing.expectEqual(recorded, platform.StoreLease.lastStop(io, path));
        StopSignals.handle(signal);
        applyStop(host.lifecycle);
        try std.testing.expect(host.lifecycle.stopping());
        try std.testing.expectEqual(recorded, platform.StoreLease.lastStop(io, path));
        while (std.c.read(wake[0], &bytes, bytes.len) > 0) {}
    };
}

test "the Host's stop signals reach its handler until serve restores the previous ones" {
    const ignored: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var original: [StopSignals.signals.len]std.posix.Sigaction = undefined;
    inline for (StopSignals.signals, 0..) |signal, i| std.posix.sigaction(signal, &ignored, &original[i]);
    defer inline for (StopSignals.signals, 0..) |signal, i| std.posix.sigaction(signal, &original[i], null);
    var unblocked = std.posix.sigemptyset();
    inline for (StopSignals.signals) |signal| std.posix.sigaddset(&unblocked, signal);
    var previous_mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblocked, &previous_mask);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);
    StopSignals.install();
    inline for (StopSignals.signals) |signal| {
        try std.testing.expect(!StopSignals.asked.load(.acquire));
        try std.posix.raise(signal);
        try std.testing.expect(StopSignals.asked.swap(false, .acq_rel));
    }
    StopSignals.restore();
    inline for (StopSignals.signals) |signal| {
        try std.posix.raise(signal);
        try std.testing.expect(!StopSignals.asked.load(.acquire));
    }
}

test "a stop signal handler racing detach never writes to the closed or a reused wake socket" {
    const Hammer = struct {
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                StopSignals.handle(std.posix.SIG.INT);
                std.Thread.yield() catch {};
            }
        }
    };
    var hammers: [3]Hammer = @splat(.{});
    var threads: [hammers.len]std.Thread = undefined;
    for (&hammers, &threads) |*hammer, *thread| thread.* = try std.Thread.spawn(.{}, Hammer.run, .{hammer});
    defer {
        for (&hammers) |*hammer| hammer.stop.store(true, .release);
        for (threads) |thread| thread.join();
        StopSignals.asked.store(false, .seq_cst);
    }
    var bytes: [256]u8 = undefined;
    for (0..20000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var wake: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &wake));
        for (wake) |fd| try setNonblocking(fd);
        StopSignals.attach(wake[1]);
        StopSignals.detach();
        _ = std.c.close(wake[0]);
        _ = std.c.close(wake[1]);
        var reused: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &reused));
        defer for (reused) |fd| {
            _ = std.c.close(fd);
        };
        for (reused) |fd| try setNonblocking(fd);
        for (reused) |fd| try std.testing.expect(std.c.read(fd, &bytes, bytes.len) < 0);
    }
}

const MutationWitness = server_replies.MutationWitness;

test "a Message to a Session with missing state reports SessionDamaged to the client" {
    const result: store_module.MessageReply = .session_damaged;
    var response: protocol.ResponseBuffer = .{};
    try response.render(host_reply.renderMessageReply, .{ MutationWitness.session, result });
    const decoded = MutationWitness.reply.decodeMutationReply(.{ .status = host_reply.httpStatus(result), .body = response.slice() }, MutationWitness.session, MutationWitness.target(.message, false));
    try std.testing.expectEqual(500, decoded.status);
    try std.testing.expectError(error.HostInvocationFailed, decoded.answer);
    try std.testing.expect(decoded.diagnostic.?.type.eql("observation_error"));
    try std.testing.expect(decoded.diagnostic.?.code.eql("SessionDamaged"));
}

test "mutation decoder preserves base bytes and the entire command domain" {
    var version_probe = MutationWitness.Hash.init(.{});
    try std.testing.expectError(error.TestUnexpectedResult, MutationWitness.hashResponse(&version_probe, "{\"version\":\"" ++ protocol.other_wire_version ++ "\",\"type\":\"configuration_reply\"}"));
    try MutationWitness.hashResponse(&version_probe, "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"configuration_reply\"}");
    var frozen_probe = MutationWitness.Hash.init(.{});
    frozen_probe.update("{\"version\":\"" ++ MutationWitness.frozen_wire_version ++ "\",\"type\":\"configuration_reply\"}");
    try std.testing.expectEqualSlices(u8, &frozen_probe.finalResult(), &version_probe.finalResult());
    var covered: u16 = 0;
    inline for (comptime std.meta.tags(command_spec.CommandKind)) |kind| {
        if (comptime kind == .action_stop or kind == .session_retry) continue;
        covered |= @as(u16, 1) << @backingInt(kind);
        const render = host_reply.renderMutationReply(kind);
        const Result = @typeInfo(@TypeOf(render)).@"fn".param_types[2].?;
        const accepted = MutationWitness.accepted(kind);
        const rejected: Result = if (kind == .message)
            .{ .rejected = .{ .replayed = false, .code = .unknown_session, .content = MutationWitness.content } }
        else
            .{ .rejected = .{ .replayed = false, .code = .invalid_session_reference } };
        var hash = MutationWitness.Hash.init(.{});
        for ([_]Result{ accepted, rejected, .conflict, .infrastructure_failure }) |initial| {
            for ([_]bool{ false, true }) |replayed| {
                var result = initial;
                switch (result) {
                    .accepted => |*value| value.replayed = replayed,
                    .rejected => |*value| value.replayed = replayed,
                    else => {},
                }
                var response: protocol.ResponseBuffer = .{};
                try response.render(render, .{ MutationWitness.subject(kind), result });
                const status: u16 = switch (result) {
                    .accepted, .rejected => 200,
                    .conflict => 409,
                    .session_damaged, .infrastructure_failure => 500,
                };
                try MutationWitness.hashResponse(&hash, response.slice());
                hash.update("\x00");
                for ([_]bool{ false, true }) |wrong_session| {
                    for ([_]bool{ false, true }) |wrong_target| {
                        try MutationWitness.observe(&hash, response.slice(), status, if (wrong_session) "p9q8rs" else MutationWitness.session, MutationWitness.target(kind, wrong_target));
                    }
                }
            }
        }
        var alternate = accepted;
        switch (kind) {
            .configure => alternate.accepted.skills = .unchanged,
            .session_stop => {
                alternate.accepted.selection.selected_turn_id = null;
                alternate.accepted.completion = .completed;
            },
            .session_archive => alternate.accepted.archived = false,
            .session_pin => alternate.accepted.pinned = true,
            .action_background => alternate.accepted.selection.kind = .final,
            .action_stop => alternate.accepted.resolution = null,
            else => {},
        }
        var response: protocol.ResponseBuffer = .{};
        try response.render(render, .{ MutationWitness.subject(kind), alternate });
        try MutationWitness.hashResponse(&hash, response.slice());
        var binding = MutationWitness.target(kind, false);
        if (kind == .session_archive) binding.session_archive.archived = false;
        if (kind == .session_pin) binding.session_pin.pinned = true;
        try MutationWitness.observe(&hash, response.slice(), 200, MutationWitness.session, binding);
        if (kind == .configure or kind == .message) {
            var initial = accepted;
            if (kind == .configure) initial.accepted.created = true;
            if (kind == .message) binding.message.creates_session = true;
            response = .{};
            try response.render(render, .{ @as([]const u8, ""), initial });
            try std.testing.expectError(error.InvalidResponse, MutationWitness.reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "", binding).answer);
            try MutationWitness.hashResponse(&hash, response.slice());
            try MutationWitness.observe(&hash, response.slice(), 200, "", binding);
            var configuration: @import("creation_receipt.zig").Configuration = .{
                .connection = @import("connection.zig").Name.parse("openai").?,
                .model = .{},
                .reasoning_effort = .low,
                .workspace = .{},
                .tools = .{},
                .loaded_tools = .{},
                .permission_mode = .ask,
                .compaction_trigger = 115200,
            };
            try configuration.model.set("gpt-6.1-sol");
            try configuration.workspace.set("/workspace");
            try configuration.tools.set("bash");
            try configuration.loaded_tools.set("bash");
            initial.accepted.configuration = &configuration;
            response = .{};
            try response.render(render, .{ @as([]const u8, ""), initial });
            const config_json = ",\"configuration\":{\"connection\":\"openai\",\"model\":\"gpt-6.1-sol\",\"reasoning_effort\":\"low\",\"workspace\":\"/workspace\",\"tools\":[\"bash\"],\"loaded_tools\":[\"bash\"],\"permission_mode\":\"ask\",\"compaction_trigger\":\"115200\"}";
            const expected_creation = if (kind == .configure)
                "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"configuration_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"revision\":\"13\",\"created\":true" ++ config_json ++ "},\"execution\":{\"status\":\"unavailable\",\"reason\":\"direct_reply_does_not_wait_for_model_processing\"}}"
            else
                "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"message_reply\",\"answer\":{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"admission\":\"17\"" ++ config_json ++ "},\"input\":{\"type\":\"text\",\"bytes\":\"9\",\"sha256\":\"c884929eddc94502b8377e333dcd728064dcb2c457e10c4a3cc982dedefdcbcd\"},\"queue\":{\"status\":\"queued\",\"admission\":\"17\"},\"execution\":{\"status\":\"queued\"}}";
            try std.testing.expectEqualStrings(expected_creation, response.slice());
            const creation = try MutationWitness.reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "", binding).answer;
            const resolved = if (kind == .configure) creation.result.accepted.configure.configuration.? else creation.result.accepted.message.configuration.?;
            try std.testing.expectEqualStrings("gpt-6.1-sol", resolved.model.slice());
            try std.testing.expectEqualStrings("/workspace", resolved.workspace.slice());
            try std.testing.expectEqual(protocol.ReasoningEffort.low, resolved.reasoning_effort.?);
            try MutationWitness.hashResponse(&hash, response.slice());
            try MutationWitness.observe(&hash, response.slice(), 200, "", binding);
        }
        const expected = switch (kind) {
            .action_stop, .session_retry => continue,
            .configure => "8da0e11a8f7ba497ce790c1d875353fa426913b507bdfaf3168f1b928519b3fb",
            .message => "28e8bdbb373d38e429aac2b7d3b92ff519585f7f3fcb0ed0df1706197fa38c2b",
            .session_stop => "a98107ee7efe29d5c2480097568daa514649c76e9c7c1cc740ed5fbc697cbc90",
            .session_archive => "91da63974ced68e1596b479409b543ae90ec8161c1612840b3e26a0eca02acb3",
            .model_interruption => "54ed6236f058bb77a9b8039bb9a2bc144a5066bf742084c9ceb7ff7e73f890e1",
            .permission_decision => "f66bb4623f2b0d67ae3ddafb8ead166b83daf53877ab965918108eceac49a3e8",
            .session_pin => "aa74b927c4314f8576e070e3c2cff253fa4c6aeb1de6a93410f535fd255d1230",
            .action_background => "36da16c3d5ecd7bb88bdb3612c921f3dfc3eb2114fa974f9274e957356061b7f",
        };
        const actual = std.fmt.bytesToHex(hash.finalResult(), .lower);
        std.testing.expectEqualStrings(expected, &actual) catch |err| {
            std.debug.print("base mutation witness changed for {s}\n", .{@tagName(kind)});
            return err;
        };
    }
    try std.testing.expectEqual(@as(u16, 0xff), covered);
}

const ReplyDomainWitness = struct {
    const reply = @import("protocol_reply.zig");
    const fixture = @embedFile("fixtures/command-reply-domain.txt");
    const Field = MutationWitness.Field;
    const observation_fields = [_]Field{
        .{ .path = &.{"version"}, .value = "\"" ++ protocol.wire_version ++ "\"" },
        .{ .path = &.{"type"}, .value = "\"command_observation\"" },
        .{ .path = &.{"key"}, .value = "\"k\"" },
        .{ .path = &.{"delta"}, .value = "\"full\"" },
        .{ .path = &.{"since"}, .value = "null" },
        .{ .path = &.{"observation"}, .value = "{\"status\":\"absent\"}" },
        .{ .path = &.{ "observation", "status" }, .value = "\"accepted\"" },
        .{ .path = &.{ "observation", "kind" }, .value = "\"configure\"" },
        .{ .path = &.{ "observation", "target" }, .value = "\"k7m2qx\"" },
        .{ .path = &.{ "observation", "code" }, .value = "\"unknown_session\"" },
        .{ .path = &.{ "observation", "revision" }, .value = "\"31\"" },
        .{ .path = &.{ "observation", "created" }, .value = "true" },
        .{ .path = &.{ "observation", "input" }, .value = "{\"type\":\"text\",\"bytes\":\"11\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"}" },
        .{ .path = &.{ "observation", "state" }, .value = "\"queued\"" },
        .{ .path = &.{ "observation", "queue" }, .value = "{\"admission\":\"23\",\"admitted_at\":\"1762329000\"}" },
        .{ .path = &.{ "observation", "binding" }, .value = "{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"}" },
        .{ .path = &.{ "observation", "result" }, .value = "{\"status\":\"cancelled\",\"code\":\"cancelled\"}" },
        .{ .path = &.{ "observation", "work" }, .value = "{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null}" },
        .{ .path = &.{ "observation", "recovery" }, .value = "{\"unknown_outcomes\":[],\"more\":false}" },
        .{ .path = &.{ "observation", "selection" }, .value = "{\"turn\":null,\"admission_cutoff\":\"0\"}" },
        .{ .path = &.{ "observation", "archived" }, .value = "false" },
        .{ .path = &.{ "observation", "pinned" }, .value = "false" },
        .{ .path = &.{ "observation", "completion" }, .value = "{\"status\":\"completed\"}" },
        .{ .path = &.{ "observation", "interruption_target" }, .value = "{\"session\":\"k7m2qx\",\"turn\":\"3\",\"operation\":\"7\"}" },
        .{ .path = &.{ "observation", "permission_target" }, .value = "{\"action\":\"29\",\"decision\":\"allow_once\"}" },
        .{ .path = &.{ "observation", "action_target" }, .value = "{\"action\":\"29\"}" },
        .{ .path = &.{ "observation", "action_selection" }, .value = "{\"kind\":\"background\",\"position\":\"31\"}" },
    };

    const message_fields = observation_fields ++ [_]Field{
        .{ .path = &.{ "observation", "work", "state" }, .value = "{\"kind\":\"approval\",\"since\":\"1762329010\"}" },
        .{ .path = &.{ "observation", "work", "state", "kind" }, .value = "\"approval\"" },
        .{ .path = &.{ "observation", "work", "state", "since" }, .value = "\"1762329010\"" },
        .{ .path = &.{ "observation", "work", "state", "call" }, .value = "\"0\"" },
        .{ .path = &.{ "observation", "work", "state", "description" }, .value = "\"Run tests\"" },
        .{ .path = &.{ "observation", "work", "state", "running" }, .value = "\"1\"" },
        .{ .path = &.{ "observation", "work", "state", "approvals" }, .value = "\"1\"" },
        .{ .path = &.{ "observation", "work", "state", "future" }, .value = "{\"items\":[true,null,17]}" },
        .{ .path = &.{ "observation", "work", "first_action" }, .value = "\"57\"" },
        .{ .path = &.{ "observation", "work", "future" }, .value = "{\"items\":[true,null,17]}" },
        .{ .path = &.{ "observation", "recovery", "unknown_outcomes" }, .value = "[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}]" },
        .{ .path = &.{ "observation", "recovery", "more" }, .value = "true" },
        .{ .path = &.{ "observation", "binding", "turn" }, .value = "\"37\"" },
        .{ .path = &.{ "observation", "binding", "operation" }, .value = "\"41\"" },
        .{ .path = &.{ "observation", "binding", "attempt" }, .value = "\"0\"" },
        .{ .path = &.{ "observation", "result", "status" }, .value = "\"cancelled\"" },
        .{ .path = &.{ "observation", "result", "code" }, .value = "\"cancelled\"" },
        .{ .path = &.{ "observation", "result", "text" }, .value = "{\"type\":\"text\",\"bytes\":\"11\",\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}" },
    };
    const message_edges = [_]struct { name: []const u8, fields: []const u8 }{
        .{ .name = "waiting-bound", .fields = ",\"state\":\"waiting_for_permission\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"1762329010\"},\"first_action\":\"57\"}" },
        .{ .name = "waiting-unbound", .fields = ",\"state\":\"waiting_for_permission\",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"1762329010\"},\"first_action\":\"57\"}" },
        .{ .name = "waiting-wrong-work", .fields = ",\"state\":\"waiting_for_permission\",\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":\"57\"}" },
        .{ .name = "waiting-no-action", .fields = ",\"state\":\"waiting_for_permission\",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"1762329010\"},\"first_action\":null}" },
        .{ .name = "queued-approval", .fields = ",\"state\":\"queued\",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"1762329010\"},\"first_action\":\"57\"}" },
        .{ .name = "processing-approval", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"1762329010\"},\"first_action\":\"57\"}" },
        .{ .name = "processing-bash", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"bash\",\"since\":\"1762329010\",\"call\":\"0\",\"description\":\"Run tests\",\"running\":\"1\",\"approvals\":\"1\"},\"first_action\":\"57\"}" },
        .{ .name = "queued-bash", .fields = ",\"state\":\"queued\",\"work\":{\"state\":{\"kind\":\"bash\",\"since\":\"1762329010\",\"call\":\"0\",\"description\":\"Run tests\",\"running\":\"1\",\"approvals\":\"0\"},\"first_action\":null}" },
        .{ .name = "processing-working", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null}" },
        .{ .name = "queued-pending", .fields = ",\"state\":\"queued\",\"work\":{\"state\":{\"kind\":\"pending\",\"since\":\"1762329010\"},\"first_action\":null}" },
        .{ .name = "processing-unknown-state-field", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\",\"future\":{\"numbers\":[true,null,17]}},\"first_action\":null}" },
        .{ .name = "processing-unknown-work-field", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null,\"future\":{\"values\":[1,null,false]}}" },
        .{ .name = "processing-bad-bash", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"bash\",\"since\":\"1762329010\",\"call\":\"0\",\"description\":\"Run tests\",\"running\":\"0\",\"approvals\":\"1\"},\"first_action\":null}" },
        .{ .name = "processing-recovery", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null},\"recovery\":{\"unknown_outcomes\":[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}],\"more\":false}" },
        .{ .name = "completed-recovery", .fields = ",\"state\":\"completed\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"result\":{\"status\":\"completed\",\"text\":{\"type\":\"text\",\"bytes\":\"11\",\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}},\"recovery\":{\"unknown_outcomes\":[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}],\"more\":false}" },
        .{ .name = "failed", .fields = ",\"state\":\"failed\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"result\":{\"status\":\"failed\",\"code\":\"provider_http_422\"}" },
        .{ .name = "cancelled-unbound", .fields = ",\"state\":\"cancelled\",\"result\":{\"status\":\"cancelled\",\"code\":\"cancelled\"}" },
        .{ .name = "empty-recovery", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null},\"recovery\":{\"unknown_outcomes\":[],\"more\":false}" },
        .{ .name = "short-more-recovery", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null},\"recovery\":{\"unknown_outcomes\":[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}],\"more\":true}" },
        .{ .name = "duplicate-recovery", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null},\"recovery\":{\"unknown_outcomes\":[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"},{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}],\"more\":false}" },
        .{ .name = "unbound-recovery", .fields = ",\"state\":\"queued\",\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null},\"recovery\":{\"unknown_outcomes\":[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}],\"more\":false}" },
        .{ .name = "full-recovery", .fields = ",\"state\":\"processing\",\"binding\":{\"turn\":\"37\",\"operation\":\"41\",\"attempt\":\"0\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null},\"recovery\":{\"unknown_outcomes\":[{\"action\":\"57\",\"operation\":\"39\",\"call\":\"0\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"},{\"action\":\"56\",\"operation\":\"39\",\"call\":\"1\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"},{\"action\":\"55\",\"operation\":\"39\",\"call\":\"2\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"},{\"action\":\"54\",\"operation\":\"39\",\"call\":\"3\",\"description\":\"Run \\\"tests\\\"\",\"at\":\"1762329020\"}],\"more\":true}" },
    };

    fn failure(err: anyerror) u8 {
        return switch (err) {
            error.InvalidResponse => 'i',
            error.InvalidObservation => 'o',
            error.RequestBindingMismatch => 'b',
            error.CanonicalStoreFailure => 'f',
            error.HostInvocationFailed => 'h',
            else => std.debug.panic("unrecorded domain error: {s}", .{@errorName(err)}),
        };
    }

    fn mutation(body: []const u8, status: u16, binding: reply.MutationTarget) u8 {
        const decoded = reply.decodeMutationReply(.{ .status = status, .body = body }, MutationWitness.session, binding);
        const answer = decoded.answer catch |err| return failure(err);
        return switch (answer.result) {
            .accepted => if (answer.replayed) 'A' else 'a',
            .rejected => if (answer.replayed) 'R' else 'r',
            .conflict => 'c',
        };
    }

    fn observation(body: []const u8) u8 {
        const observed = reply.CommandObservation.parse(.{ .status = 200, .body = body }, "k") catch |err| return failure(err);
        return switch (observed.status) {
            .accepted => 'a',
            .rejected => 'r',
            .absent => 'x',
        };
    }

    fn editField(parsed: *std.json.Parsed(std.json.Value), field: Field, edit: usize) ![]const u8 {
        const allocator = parsed.arena.allocator();
        var object = &parsed.value;
        for (field.path[0 .. field.path.len - 1]) |part| {
            if (object.object.getPtr(part) == null) try object.object.put(allocator, part, .{ .object = .empty });
            object = object.object.getPtr(part).?;
            if (object.* != .object) object.* = .{ .object = .empty };
        }
        const name = field.path[field.path.len - 1];
        switch (edit) {
            0 => {
                const value = try std.json.parseFromSlice(std.json.Value, allocator, field.value, .{ .allocate = .alloc_always });
                try object.object.put(allocator, name, value.value);
            },
            1 => _ = object.object.orderedRemove(name),
            2 => try object.object.put(allocator, name, .null),
            else => unreachable,
        }
        return std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
    }

    fn legacyWork(body: []const u8) !bool {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const observed = parsed.value.object.get("observation") orelse return false;
        if (observed != .object) return false;
        const work = observed.object.get("work") orelse return false;
        if (work != .object) return false;
        return !work.object.contains("actions");
    }

    noinline fn check(lines: *std.mem.SplitIterator(u8, .scalar), label: []const u8, actual: []const u8, fields: []const Field, tighten_pinned: bool, legacy_work: ?[]const bool) !void {
        const line = lines.next() orelse return error.MissingDomainBaseline;
        const split = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidDomainBaseline;
        try std.testing.expectEqualStrings(label, line[0..split]);
        const expected = line[split + 1 ..];
        try std.testing.expectEqual(expected.len, actual.len);
        for (expected, actual, 0..) |base, got, index| {
            const field = if (index == 0) null else fields[(index - 1) / 3];
            const edit = if (index == 0) 0 else (index - 1) % 3;
            const missing_work = if (legacy_work) |missing| missing[index] else false;
            const rejected_message_input = std.mem.eql(u8, label, "observation/message/rejected") and edit == 0 and
                field != null and field.?.path.len == 2 and std.mem.eql(u8, field.?.path[0], "observation") and
                std.mem.eql(u8, field.?.path[1], "input");
            if (rejected_message_input) try std.testing.expectEqual(@as(u8, 'r'), base);
            const want: u8 = if (tighten_pinned and field != null and edit == 0 and
                std.mem.eql(u8, field.?.path[field.?.path.len - 1], "pinned")) 'i' else if (rejected_message_input or (missing_work and (base == 'a' or base == 'b'))) 'o' else base;
            if (want != got) {
                std.debug.print("domain {s}: field {any}, edit {s}: base={c}, expected={c}, actual={c}\n", .{
                    label, if (field) |value| value.path else @as([]const []const u8, &.{"<unedited>"}),
                    @as([]const u8, switch (edit) {
                        0 => "set",
                        1 => "remove",
                        2 => "null",
                        else => unreachable,
                    }),
                    base,  want,
                    got,
                });
                return error.ReplyDomainChanged;
            }
        }
    }

    noinline fn checkMutation(
        lines: *std.mem.SplitIterator(u8, .scalar),
        body: []const u8,
        status: u16,
        binding: reply.MutationTarget,
        command_name: []const u8,
        result_name: []const u8,
        replayed: bool,
        tighten_pinned: bool,
    ) !void {
        var actual: [1 + MutationWitness.fields.len * 3]u8 = undefined;
        actual[0] = mutation(body, status, binding);
        for (MutationWitness.fields, 0..) |field, index| {
            for (0..3) |edit| {
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
                defer parsed.deinit();
                actual[1 + index * 3 + edit] = mutation(try editField(&parsed, field, edit), status, binding);
            }
        }
        var label_buffer: [128]u8 = undefined;
        const label = try std.fmt.bufPrint(&label_buffer, "mutation/{s}/{s}/{d}", .{ command_name, result_name, @intFromBool(replayed) });
        try check(lines, label, &actual, &MutationWitness.fields, tighten_pinned, null);
    }

    noinline fn collectObservationEdits(body: []const u8, fields: []const Field, actual: []u8, legacy: []bool) !void {
        actual[0] = observation(body);
        legacy[0] = try legacyWork(body);
        for (fields, 0..) |field, index| {
            for (0..3) |edit| {
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
                defer parsed.deinit();
                const edited = try editField(&parsed, field, edit);
                actual[1 + index * 3 + edit] = observation(edited);
                legacy[1 + index * 3 + edit] = try legacyWork(edited);
            }
        }
    }

    fn run() !void {
        @setEvalBranchQuota(20_000);
        var lines = std.mem.splitScalar(u8, fixture, '\n');
        inline for (comptime std.meta.tags(command_spec.CommandKind)) |kind| {
            if (comptime kind == .action_stop or kind == .session_retry) continue;
            const render = host_reply.renderMutationReply(kind);
            const Result = @typeInfo(@TypeOf(render)).@"fn".param_types[2].?;
            const rejected: Result = if (kind == .message)
                .{ .rejected = .{ .replayed = false, .code = .unknown_session, .content = MutationWitness.content } }
            else
                .{ .rejected = .{ .replayed = false, .code = .invalid_session_reference } };
            for ([_]Result{ MutationWitness.accepted(kind), rejected, .conflict, .infrastructure_failure }) |initial| {
                for ([_]bool{ false, true }) |replayed| {
                    var result = initial;
                    switch (result) {
                        .accepted => |*value| value.replayed = replayed,
                        .rejected => |*value| value.replayed = replayed,
                        else => {},
                    }
                    var response: protocol.ResponseBuffer = .{};
                    try response.render(render, .{ MutationWitness.subject(kind), result });
                    const status: u16 = switch (result) {
                        .accepted, .rejected => 200,
                        .conflict => 409,
                        .session_damaged, .infrastructure_failure => 500,
                    };
                    try checkMutation(
                        &lines,
                        response.slice(),
                        status,
                        MutationWitness.target(kind, false),
                        @tagName(kind),
                        @tagName(result),
                        replayed,
                        kind == .session_pin and (result == .rejected or result == .conflict),
                    );
                }
            }
            inline for (.{ false, true }) |accepted| {
                const fields = if (accepted) switch (kind) {
                    .configure => ",\"revision\":\"31\",\"created\":true",
                    .message => ",\"state\":\"queued\",\"input\":{\"type\":\"text\",\"bytes\":\"11\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"},\"queue\":{\"admission\":\"23\",\"admitted_at\":\"1762329000\"},\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"1762329010\"},\"first_action\":null}",
                    .session_stop => ",\"selection\":{\"turn\":null,\"admission_cutoff\":\"0\"},\"completion\":{\"status\":\"completed\"}",
                    .session_archive => ",\"archived\":false,\"completion\":{\"status\":\"completed\"}",
                    .session_pin => ",\"pinned\":false",
                    .model_interruption => ",\"interruption_target\":{\"session\":\"k7m2qx\",\"turn\":\"3\",\"operation\":\"7\"}",
                    .permission_decision => ",\"permission_target\":{\"action\":\"29\",\"decision\":\"allow_once\"}",
                    .action_background => ",\"action_target\":{\"action\":\"29\"},\"action_selection\":{\"kind\":\"background\",\"position\":\"31\"}",
                    .action_stop, .session_retry => unreachable,
                } else switch (kind) {
                    .message => ",\"state\":\"rejected\"",
                    .model_interruption => ",\"interruption_target\":{\"session\":\"k7m2qx\",\"turn\":\"0\",\"operation\":\"0\"}",
                    .permission_decision => ",\"permission_target\":{\"action\":\"0\",\"decision\":\"deny\"}",
                    .action_background, .action_stop => ",\"action_target\":{\"action\":\"29\"}",
                    else => "",
                };
                const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\",\"delta\":\"full\",\"since\":null,\"observation\":{\"kind\":\"" ++ @tagName(kind) ++ "\",\"target\":\"k7m2qx\",\"status\":\"" ++ (if (accepted) "accepted\"" else "rejected\",\"code\":\"unknown_session\"") ++ fields ++ "}}";
                var actual: [1 + observation_fields.len * 3]u8 = undefined;
                var legacy: [actual.len]bool = undefined;
                try collectObservationEdits(body, &observation_fields, &actual, &legacy);
                try check(&lines, "observation/" ++ @tagName(kind) ++ "/" ++ (if (accepted) "accepted" else "rejected"), &actual, &observation_fields, false, &legacy);
            }
        }
        for (message_edges) |edge| {
            const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\",\"delta\":\"full\",\"since\":null,\"observation\":{\"status\":\"accepted\",\"kind\":\"message\",\"target\":\"k7m2qx\",\"input\":{\"type\":\"text\",\"bytes\":\"11\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"},\"queue\":{\"admission\":\"23\",\"admitted_at\":\"1762329000\"}";
            const body = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, edge.fields, "}}" });
            defer std.testing.allocator.free(body);
            var actual: [1 + message_fields.len * 3]u8 = undefined;
            var legacy: [actual.len]bool = undefined;
            try collectObservationEdits(body, &message_fields, &actual, &legacy);
            const label = try std.mem.concat(std.testing.allocator, u8, &.{ "message/", edge.name });
            defer std.testing.allocator.free(label);
            try check(&lines, label, &actual, &message_fields, false, &legacy);
        }
        try std.testing.expectEqualStrings("", lines.rest());
    }
};

test "reply decoder frozen field domain from 5472ccf5" {
    try ReplyDomainWitness.run();
}

test "reply decoder requires the served work fields and closed enums" {
    const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\",\"delta\":\"full\",\"since\":null,\"observation\":{\"status\":\"accepted\",\"kind\":\"message\",\"target\":\"k7m2qx\",\"state\":\"queued\",\"input\":{\"type\":\"text\",\"bytes\":\"1\",\"sha256\":\"" ++ @as([64]u8, @splat('a')) ++ "\"},\"queue\":{\"admission\":\"1\",\"admitted_at\":\"2\"},\"work\":{\"state\":{\"kind\":\"pending\",\"since\":\"2\"},\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null}}}}";
    try std.testing.expectEqual(@as(u8, 'a'), ReplyDomainWitness.observation(body));
    const edits = [_]struct { before: []const u8, after: []const u8 }{
        .{ .before = ",\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null}", .after = "" },
        .{ .before = "\"stop\":false,", .after = "" },
        .{ .before = "\"interrupt\":null,", .after = "" },
        .{ .before = ",\"decide\":null", .after = "" },
    };
    for (edits) |edit| {
        const changed = try std.mem.replaceOwned(u8, std.testing.allocator, body, edit.before, edit.after);
        defer std.testing.allocator.free(changed);
        try std.testing.expect(ReplyDomainWitness.observation(changed) != 'a');
    }
}

test "Session retry receipt confirms the offered failure and distinguishes replay" {
    const reply = @import("protocol_reply.zig");
    const offer: u64 = 9007199254740993;
    const target: reply.MutationTarget = .{ .session_retry = .{ .retry_offer = offer } };
    const session = MutationWitness.session;
    for ([_]bool{ false, true }) |replayed| {
        const results = [_]host_reply.MutationResult(.session_retry){
            .{ .accepted = .{ .replayed = replayed, .retry_offer = offer } },
            .{ .rejected = .{ .replayed = replayed, .code = .retry_unavailable } },
        };
        for (results) |result| {
            var bytes: protocol.ResponseBuffer = .{};
            try bytes.render(host_reply.renderMutationReply(.session_retry), .{ @as([]const u8, session), result });
            const wire: reply.CommandReply = .{ .status = 200, .body = bytes.slice() };
            const answer = try reply.decodeMutationReply(wire, session, target).answer;
            try std.testing.expectEqual(replayed, answer.replayed);
            if (result == .accepted) {
                try std.testing.expectEqual(offer, answer.result.accepted.session_retry.retry_offer);
                const other: reply.MutationTarget = .{ .session_retry = .{ .retry_offer = offer + 1 } };
                try std.testing.expectError(error.RequestBindingMismatch, reply.decodeMutationReply(wire, session, other).answer);
            } else try std.testing.expectEqualStrings("retry_unavailable", answer.result.rejected.slice());
            try std.testing.expectError(error.RequestBindingMismatch, reply.decodeMutationReply(wire, "p9q8rs", target).answer);
        }
    }
}

test "Action stop mutation and observation preserve the selected Resolution" {
    const command_reply = @import("command_reply.zig");
    const reply = @import("protocol_reply.zig");
    const subject = MutationWitness.subject(.action_stop);
    for ([_]?u64{ null, 29, 9007199254740993 }) |position| {
        var response: protocol.ResponseBuffer = .{};
        try response.render(host_reply.renderMutationReply(.action_stop), .{ subject, @as(host_reply.MutationResult(.action_stop), .{ .accepted = .{ .replayed = true, .action_id = 7, .resolution = position } }) });
        const decoded = reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, MutationWitness.session, .{ .action_stop = 7 });
        try std.testing.expectEqual(position, (try decoded.answer).result.accepted.action_stop);
        try std.testing.expect((try decoded.answer).replayed);
        const foreign = reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, MutationWitness.session, .{ .action_stop = 8 });
        try std.testing.expectError(error.RequestBindingMismatch, foreign.answer);
        const another_session = reply.decodeMutationReply(.{ .status = 200, .body = response.slice() }, "p9q8rs", .{ .action_stop = 7 });
        try std.testing.expectError(error.RequestBindingMismatch, another_session.answer);
        var observed = command_reply.CommandObservation{ .status = .accepted, .target = subject.session, .kind = .{ .action_stop = .{ .action_id = 7, .resolution = position } } };
        response = .{};
        try response.render(host_reply.renderFullCommandObservation, .{ "stop", &observed, @as(?[]const u8, null) });
        const parsed = try reply.CommandObservation.parse(.{ .status = 200, .body = response.slice() }, "stop");
        try std.testing.expectEqual(position, parsed.resolution_position);
        try std.testing.expectEqual(@as(u64, 7), parsed.action_target.?);
    }
    for ([_][]const u8{ "0", "-1", "1.0", "nullx" }) |invalid| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"version\":\"{s}\",\"type\":\"action_stop_reply\",\"answer\":{{\"status\":\"accepted\",\"replayed\":false,\"session\":\"k7m2qx\",\"action\":\"7\",\"resolution_position\":{s}}}}}", .{ protocol.wire_version, invalid });
        defer std.testing.allocator.free(body);
        const decoded = reply.decodeMutationReply(.{ .status = 200, .body = body }, MutationWitness.session, .{ .action_stop = 7 });
        try std.testing.expect(std.meta.isError(decoded.answer));
    }
}

test "SH-65 Host wire admits image bytes in order and preserves refusal identity" {
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    var encoded: [std.base64.standard.Encoder.calcSize(jpeg.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, jpeg);
    const other_jpeg = @embedFile("testing/fixtures/input-progressive.jpg");
    var other_encoded: [std.base64.standard.Encoder.calcSize(other_jpeg.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&other_encoded, other_jpeg);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root}), root);
    defer storage.close() catch unreachable;
    const configure = try store_module.testingCompleteConfiguration("wire-parts-config", "", root, "model-a");
    const configured = try storage.configure(&configure, .{});
    try std.testing.expect(configured == .accepted);
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    try lease.paths.store_identity.set("s");
    var host: Fixture = .{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    const Exercise = struct {
        fn run(owner: *Fixture, body: []const u8, expected: []const u8) !void {
            var retained: ?named_scratch.Owner = null;
            var ingress: wire_request.Ingress = undefined;
            ingress.init(std.testing.allocator, .{ .io = std.testing.io, .content_length = body.len, .scratch_path = owner.lease.paths.scratch.slice(), .request_number = 991, .retained_scratch = &retained, .scratch_budget = .{ .used = &owner.scratch_used, .limit = 100000 }, .expected_kind = .message });
            defer ingress.deinit();
            try ingress.feed(body);
            const request = try ingress.finish();
            defer request.removeTemporaryContent(std.testing.io) catch unreachable;
            var offer = try SessionEnvironments.Offer.init(std.testing.allocator, 0);
            defer offer.deinit(std.testing.allocator);
            var helper_execution: execution_owner.Execution = undefined;
            helper_execution.init(&.{}, null, owner.lifecycle, &owner.scratch_used, null);
            var replies = Replies.init(server_replies.testing_parts.sharedOf(owner), server_replies.testing_parts.factsOf(owner), &helper_execution);
            var reply: Reply = undefined;
            reply.init(std.testing.io, std.testing.allocator, null);
            defer reply.deinit();
            try replies.prepare(&reply, .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 991, .accepted_at_ns = 0, .request = request, .environment = &offer, .parts = ingress.parts_loan, .retained_scratch = &retained });
            const sent = try sentBody(std.testing.allocator, &reply);
            defer std.testing.allocator.free(sent);
            try std.testing.expect(std.mem.indexOf(u8, sent, expected) != null);
        }
        fn refuseInvalid(owner: *Fixture, body: []const u8) !void {
            var retained: ?named_scratch.Owner = null;
            var ingress: wire_request.Ingress = undefined;
            ingress.init(std.testing.allocator, .{ .io = std.testing.io, .content_length = body.len, .scratch_path = owner.lease.paths.scratch.slice(), .request_number = 992, .retained_scratch = &retained, .scratch_budget = .{ .used = &owner.scratch_used, .limit = 100000 }, .expected_kind = .message });
            defer ingress.deinit();
            try std.testing.expectError(error.InvalidBase64, ingress.feed(body));
            try std.testing.expect(ingress.parts_loan == null);
            try std.testing.expect(!try owner.store.commandExists("wire-invalid"));
        }
    };
    const Template = struct {
        fn body(allocator: std.mem.Allocator, key: []const u8, session: []const u8, image: []const u8, text: []const u8, reversed: bool) ![]const u8 {
            const parts = if (reversed)
                try std.fmt.allocPrint(allocator, "{{\"type\":\"image\",\"mime\":\"image/jpeg\",\"data\":\"{s}\"}},{{\"type\":\"text\",\"text\":\"{s}\"}}", .{ image, text })
            else
                try std.fmt.allocPrint(allocator, "{{\"type\":\"text\",\"text\":\"{s}\"}},{{\"type\":\"image\",\"mime\":\"image/jpeg\",\"data\":\"{s}\"}}", .{ text, image });
            defer allocator.free(parts);
            return std.fmt.allocPrint(allocator, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"{s}\",\"session\":\"{s}\",\"parts\":[{s}]}}", .{ key, session, parts });
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try Exercise.refuseInvalid(&host, try Template.body(a, "wire-invalid", configured.accepted.session.slice(), "!!!!", "before", false));
    const good = try Template.body(a, "wire-parts", configured.accepted.session.slice(), &encoded, "before", false);
    try Exercise.run(&host, good, "\"status\":\"accepted\"");
    try Exercise.run(&host, good, "\"replayed\":true");
    try Exercise.run(&host, try Template.body(a, "wire-parts", configured.accepted.session.slice(), &encoded, "changed", false), "idempotency_key_conflict");
    try Exercise.run(&host, try Template.body(a, "wire-parts", configured.accepted.session.slice(), &other_encoded, "before", false), "idempotency_key_conflict");
    try Exercise.run(&host, try Template.body(a, "wire-parts", configured.accepted.session.slice(), &encoded, "before", true), "idempotency_key_conflict");
    const refused = try Template.body(a, "wire-refused", "000000", &encoded, "before", false);
    try Exercise.run(&host, refused, "\"status\":\"rejected\"");
    try Exercise.run(&host, refused, "\"replayed\":true");
    try Exercise.run(&host, try Template.body(a, "wire-refused", "000000", &encoded, "changed", false), "idempotency_key_conflict");
    for ([_][]const u8{ "wire-parts", "wire-refused" }) |key| {
        const id = try store_module.testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key=?1", .{key});
        for ([_][]const u8{ "before", jpeg }, 0..) |bytes, ordinal| {
            try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&storage, "SELECT count(*) FROM content_part p JOIN content c ON c.content_id=p.part_content_id WHERE p.content_id=?1 AND p.ordinal=?2 AND c.byte_length=?3 AND c.digest=?4", .{ id, ordinal, bytes.len, store_module.testing.Blob{ .bytes = &protocol.contentDigest(bytes) } }));
        }
    }
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
}

test "MCP management runs on the control worker" {
    const route = try HeaderReader.parseRoute("POST /v1/control/mcp-manage HTTP/1.1");
    try std.testing.expectEqual(protocol.Kind.mcp_manage, route.kind());
    try std.testing.expect(route.isControl());
    try std.testing.expect(!Route.atomicOnly(route));
}

test "dispatch wake and intake use independent directions of the Host socket pair" {
    const pair = try Intake.openIntakeWake();
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    const Wake = @import("DispatchWake.zig");
    var dispatch: Wake = .fromIntake(pair);
    var interest = dispatch.waitUntil(Wake.nowNs());
    try std.testing.expectEqual(@as(isize, 1), std.c.write(pair[1], "x", 1));
    try std.testing.expect(!try interest.poll());
    dispatch.signal();
    try std.testing.expect(try interest.poll());
    dispatch.reset();
    try std.testing.expect(!try interest.poll());
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(pair[0], &byte, 1));
    try std.testing.expectEqual(@as(u8, 'x'), byte[0]);
}

const LaneMessageTest = struct {
    const Wake = @import("DispatchWake.zig");
    const Session = protocol.Bounded(protocol.max_session_bytes);
    const Race = enum { none, reserve, shutdown };
    const Window = enum { preflight, submission };

    replies: *Replies,
    wake: *Wake,
    request: *wire_request.Request,
    reply: Reply = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = undefined,

    fn worker(self: *LaneMessageTest, offer: *SessionEnvironments.Offer) void {
        self.result = prepareTest(self.replies, &self.reply, .{ .route = .message, .content_length = 0 }, self.request, offer, null);
        self.done.store(true, .release);
        self.wake.signal();
    }

    fn intervene(unit: *store_module.LaneUnit, id: change_ring.Id, race: Race) !void {
        switch (race) {
            .reserve => {
                try std.testing.expect(try unit.lane.beginAdmission(1));
                defer unit.lane.endAdmission();
                unit.lane.selectSession(id);
            },
            .shutdown => unit.stop(),
            .none => {},
        }
    }

    fn send(self: *LaneMessageTest, unit: *store_module.LaneUnit, session: Session, key: []const u8, text: []const u8, race: Race, window: Window, status: []const u8, code: []const u8) !void {
        const id = session.slice()[0..change_ring.id_bytes].*;
        try std.testing.expect(self.replies.store.bindTo(&id) == unit.lane);
        self.request.* = .{ .message = .{ .session = session, .text = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) } } };
        try self.request.message.key.set(key);
        try self.request.message.store.set(self.replies.lease.paths.store_identity.slice());
        var offer = try SessionEnvironments.Offer.init(std.testing.allocator, 0);
        defer offer.deinit(std.testing.allocator);
        self.reply.init(std.testing.io, std.testing.allocator, null);
        defer self.reply.deinit();
        self.done.store(false, .release);
        if (window == .preflight) try intervene(unit, id, race);
        var preflight = false;
        {
            const thread = try std.Thread.spawn(.{}, worker, .{ self, &offer });
            defer thread.join();
            errdefer unit.stop();
            while (true) {
                self.wake.reset();
                if (self.done.load(.acquire)) break;
                if (!unit.receive()) {
                    var wait = self.wake.waitUntil(Wake.afterMs(10_000));
                    try std.testing.expect(try wait.poll());
                    continue;
                }
                if (unit.phase == .preflight) {
                    preflight = true;
                    if (window == .submission) try intervene(unit, id, race);
                }
                while (!unit.idle() and !unit.advance()) unit.awaitForTesting();
            }
        }
        try self.result;
        try std.testing.expectEqual(window == .submission or race == .reserve, preflight);
        const wire = try server_reply.sentWire(std.testing.io, std.testing.allocator, &self.reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, status));
        try std.testing.expect(std.mem.indexOf(u8, wire, code) != null);
        if (std.mem.eql(u8, status, "HTTP/1.1 200 ")) try std.testing.expect(std.mem.indexOf(u8, wire, session.slice()) != null);
        try std.testing.expect(!self.replies.store.isFenced() and self.replies.lifecycle.launchAllowed());
    }

    fn refuseClaim(self: *LaneMessageTest, session: Session) !void {
        self.request.* = .{ .app_call_claim = .{ .line = 1, .claim = 1, .served_len = 1 } };
        try self.request.app_call_claim.lane.set(session.slice());
        try self.request.app_call_claim.store.set(self.replies.lease.paths.store_identity.slice());
        var offer = try SessionEnvironments.Offer.init(std.testing.allocator, 0);
        defer offer.deinit(std.testing.allocator);
        self.reply.init(std.testing.io, std.testing.allocator, null);
        defer self.reply.deinit();
        try prepareTest(self.replies, &self.reply, .{ .route = .app_call_claim, .content_length = 0 }, self.request, &offer, null);
        const wire = try server_reply.sentWire(std.testing.io, std.testing.allocator, &self.reply);
        defer std.testing.allocator.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 503 "));
        try std.testing.expect(std.mem.indexOf(u8, wire, "multi_lane_dispatch_unavailable") != null);
    }

    fn run() !void {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        (try tmp.dir.createFile(io, ".git", .{})).close(io);
        var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try store_module.testing.hostSchedule.open(&storage, &tmp);
        var is_open = true;
        defer if (is_open) store_module.testing.hostSchedule.close(&storage);
        var sessions: [2]?Session = .{ null, null };
        for (0..store_module.testing.homeDraws(store_module.compiled_lanes)) |draw| {
            var buffer: [64]u8 = undefined;
            const key = try std.fmt.bufPrint(&buffer, "message-home-{d}", .{draw});
            const configuration = try store_module.testingCompleteConfiguration(key, "", root, "model-a");
            const configured = try storage.configure(&configuration, .{});
            const session = configured.accepted.session;
            const home = storage.homeOf(session.slice()[0..change_ring.id_bytes]);
            if (home < sessions.len) sessions[home] = session;
            if (sessions[0] != null and sessions[1] != null) break;
        } else return error.TestUnexpectedResult;
        const a = sessions[0].?;
        const b = sessions[1].?;
        var lease: platform.StoreLease = undefined;
        lease.paths = .{};
        try lease.paths.store_identity.set(root);
        try lease.paths.scratch.set(root);
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
        var parts: TestParts = undefined;
        parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&.{}, null, &parts.lifecycle, &host.scratch_used, null);
        var replies = Replies.init(server_replies.testing_parts.sharedOf(&host), server_replies.testing_parts.factsOf(&host), &execution_state);
        try std.testing.expect(!replies.supportsGeneralRequests());
        var wake = try Wake.init();
        defer wake.deinit();
        var client: LaneMessageTest = .{ .replies = &replies, .wake = &wake, .request = try std.testing.allocator.create(wire_request.Request) };
        defer std.testing.allocator.destroy(client.request);
        const units = try std.testing.allocator.alloc(store_module.LaneUnit, 2);
        defer std.testing.allocator.free(units);
        {
            for (units, 0..) |*unit, index| {
                unit.* = .{ .lane = &storage.lanes()[index] };
                unit.attach(wake.sender());
            }
            defer for (units) |*unit| {
                unit.stop();
                unit.detach();
            };
            parts.lifecycle.finishHomeStartup();
            if (storage.lanes().len == units.len) try parts.lifecycle.awaitHomes(&storage);
            try client.send(&units[0], a, "skill", "use /demo", .none, .submission, "HTTP/1.1 200 ", "\"status\":\"accepted\"");
            try client.refuseClaim(a);
            (try tmp.dir.createFile(io, "AGENTS.md", .{})).close(io);
            try client.send(&units[0], a, "governing", "plain", .none, .submission, "HTTP/1.1 200 ", "\"status\":\"accepted\"");
            try tmp.dir.deleteFile(io, "AGENTS.md");
            for ([_]Window{ .submission, .preflight }, [_][]const u8{ "late-reserve", "early-reserve" }, [_][]const u8{ "first", "second" }) |window, key, sibling| {
                try client.send(&units[0], a, key, "hello", .reserve, window, "HTTP/1.1 200 ", "\"status\":\"accepted\"");
                try client.send(&units[1], b, sibling, "hello", .none, .submission, "HTTP/1.1 200 ", "\"status\":\"accepted\"");
                units[0].lane.releaseSession(a.slice()[0..change_ring.id_bytes].*);
            }
            try client.send(&units[0], a, "late-stop", "hello", .shutdown, .submission, "HTTP/1.1 503 ", "multi_lane_dispatch_unavailable");
            try client.send(&units[1], b, "third", "hello", .none, .submission, "HTTP/1.1 200 ", "\"status\":\"accepted\"");
            try client.send(&units[0], a, "early-stop", "hello", .shutdown, .preflight, "HTTP/1.1 503 ", "multi_lane_dispatch_unavailable");
            try client.send(&units[1], b, "fourth", "hello", .none, .submission, "HTTP/1.1 200 ", "\"status\":\"accepted\"");
        }
        try std.testing.expectError(error.MultiLaneDispatchUnavailable, parts.lifecycle.awaitHomes(&storage));
        try client.send(&units[0], a, "detached", "hello", .none, .preflight, "HTTP/1.1 503 ", "multi_lane_dispatch_unavailable");
        store_module.testing.hostSchedule.close(&storage);
        is_open = false;
        try store_module.testing.hostSchedule.open(&storage, &tmp);
        is_open = true;
        try std.testing.expect(try storage.commandExistsFor("fourth", b.slice()));
        for ([_][]const u8{ "skill", "governing" }) |key| try std.testing.expect(try storage.commandExistsFor(key, a.slice()));
        for ([_][]const u8{ "late-stop", "early-stop", "detached" }) |key| try std.testing.expect(!try storage.commandExistsFor(key, a.slice()));
    }
};

test "store.mysql Host Message refusals at both enqueues keep sibling service available" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    try LaneMessageTest.run();
}

fn awaitIntakeState(intake: *Intake, exchanges: []const *Intake.Exchange, state: Intake.Exchange.State) !void {
    for (0..5000) |_| {
        intake.serviceWorkers();
        for (exchanges) |exchange| {
            if (exchange.state != state) break;
        } else return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.IntakeTimeout;
}

test "store.mysql intake finishes a committed Configure and a queued refusal once during shutdown" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.hostSchedule.open(&storage, &tmp);
    defer store_module.testing.hostSchedule.close(&storage);
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    var path: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    try lease.paths.store_identity.set(root);
    try lease.paths.scratch.set(root);
    const initial = try store_module.testingCompleteConfiguration("initial", "", root, "model-a");
    const session = (try storage.configure(&initial, .{})).accepted.session;
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, &lease);
    var state: execution_owner.Execution = undefined;
    state.init(&.{}, null, &parts.lifecycle, &host.scratch_used, null);
    const shared = server_replies.testing_parts.sharedOf(&host);
    const facts = server_replies.testing_parts.factsOf(&host);
    var replies = Replies.init(shared, facts, &state);
    var wake = try LaneMessageTest.Wake.init();
    defer wake.deinit();
    var unit: store_module.LaneUnit = .{ .lane = storage.bindToRef(session.slice()) };
    unit.attach(wake.sender());
    defer unit.detach();
    var intake: Intake = undefined;
    try intake.init(shared, facts, null, &replies, try Intake.openIntakeWake());
    defer intake.deinit(.intake);
    errdefer unit.stop();
    for ([_][]const u8{ "committed", "refused" }, 1..) |key, number| {
        const exchange = try host.allocator.create(Intake.Exchange);
        exchange.* = .{ .owner = &intake, .fd = -1, .route = .configure, .number = number, .state = .ready, .accepted_at_ns = nowNs(host.io), .deadline = 0, .header = .{ .route = .configure, .content_length = 0 } };
        try intake.exchanges.append(host.allocator, exchange);
        var command = try store_module.testingCompleteConfiguration(key, session.slice(), root, "model-b");
        try command.store.set(root);
        try adoptRequestForTest(exchange, host.io, host.allocator, .{ .configure = command });
    }
    const exchanges = intake.exchanges.items;
    try awaitIntakeState(&intake, exchanges, .parked);
    try std.testing.expect(unit.receive());
    _ = parts.lifecycle.advance(.stopping);
    unit.stop();
    while (!unit.advance()) unit.awaitForTesting();
    for (exchanges) |exchange| exchange.retireUnhanded();
    try awaitIntakeState(&intake, exchanges, .reply);
    intake.serviceWorkers();
    for (exchanges, [_][]const u8{ "\"status\":\"accepted\"", "multi_lane_dispatch_unavailable" }) |exchange, code| {
        try std.testing.expect(exchange.state == .reply and exchange.client == null and exchange.request == null);
        const wire = try server_reply.sentWire(host.io, host.allocator, exchange.reply.?);
        defer host.allocator.free(wire);
        try std.testing.expectEqual(1, std.mem.count(u8, wire, code));
    }
    try std.testing.expect(!unit.receive());
}
