const DispatchWake = @import("DispatchWake.zig");
const action_attempt = @import("action_attempt.zig");
const shell = @import("shell_context.zig");
const bash = @import("bash.zig");
const bash_group_scan = @import("bash_group_scan.zig");
const bash_lanes = @import("bash_lanes.zig");
const diagnostics = @import("diagnostic.zig");
const pages = @import("os/pages.zig");
const process = @import("os/process.zig");
const result_fault = @import("result_fault.zig");
const signal_stack = @import("signal_stack.zig");
const std = @import("std");
const stderr = @import("stderr.zig");
const store_module = @import("store.zig");
const test_pause = @import("testing/pause.zig");
const tool_record = @import("tool_record.zig");
const tool_result = @import("tool_result.zig");
const tools = @import("tools.zig");

pub fn Bind(comptime Host: type) type {
    return struct {
        pub const Runtime = struct {
            ready: ?bash.ReadySet = null,
            groups: ?*bash_group_scan.Scanner = null,
            thread: ?std.Thread = null,
            contexts: shell.Owner = undefined,
            pad: bash.LaunchPad = .unopened,

            pub fn open(self: *Runtime, run: *Host.Run, wake: DispatchWake.Sender) void {
                const allocator = run.shared.allocator;
                const io = run.shared.io;
                self.contexts = .{ .allocator = allocator, .io = io, .facts = run.settings.bash_facts, .runtime_dir = run.shared.lease.paths.runtimeHint(), .wake = wake };
                self.pad = .init();
                self.ready = bash.ReadySet.open() catch null;
                self.monitor(allocator, io, wake);
            }

            pub fn close(self: *Runtime, allocator: std.mem.Allocator, lanes: *BashLaneMemory) void {
                self.stopMonitor(allocator);
                lanes.releaseAll();
                if (self.ready) |set| set.close();
                self.pad.deinit();
                self.contexts.deinit();
            }

            fn monitor(self: *Runtime, allocator: std.mem.Allocator, io: std.Io, wake: DispatchWake.Sender) void {
                const scanner = allocator.create(bash_group_scan.Scanner) catch return;
                scanner.* = .{ .io = io, .wake = wake };
                self.thread = signal_stack.spawn(.{}, bash_group_scan.Scanner.run, .{scanner}) catch {
                    allocator.destroy(scanner);
                    return;
                };
                self.groups = scanner;
            }

            fn stopMonitor(self: *Runtime, allocator: std.mem.Allocator) void {
                const thread = self.thread orelse return;
                self.groups.?.stop(thread);
                allocator.destroy(self.groups.?);
                self.groups = null;
                self.thread = null;
            }
        };

        pub const BashLane = struct {
            preparation: bash.Preparation,
            input: store_module.ActionExecutionInput,
            prepared: bash.Prepared,
        };

        const MappedBashLane = struct {
            lane: BashLane,
            arguments_head: store_module.ArgumentsHead,
        };

        comptime {
            const page = std.heap.page_size_min;
            const launch = @sizeOf(store_module.ActionExecutionInput) + @sizeOf(bash.Prepared);
            const budget = std.mem.alignForward(usize, launch, page) + std.mem.alignForward(usize, @sizeOf(bash.Preparation), page);
            if (@sizeOf(MappedBashLane) > budget)
                @compileError("a Bash arguments head must fit in the slack of the launch and preparation pages");
        }

        pub const BashLaneMemory = struct {
            base: BashLane,
            base_head: ?*store_module.ArgumentsHead,
            mapped: [store_module.cohort_max - 1]?*MappedBashLane,

            pub fn at(memory: *BashLaneMemory, lane: u8) *BashLane {
                return if (lane == 0) &memory.base else &memory.mapped[lane - 1].?.lane;
            }

            fn indexOf(memory: *BashLaneMemory, input: *store_module.ActionExecutionInput) u8 {
                if (input == &memory.base.input) return 0;
                for (memory.mapped, 1..) |mapped, i| {
                    const held = mapped orelse continue;
                    if (input == &held.lane.input) return @intCast(i);
                }
                unreachable;
            }

            pub fn head(memory: *BashLaneMemory, lane: u8) ?*store_module.ArgumentsHead {
                return if (lane == 0) memory.base_head else &memory.mapped[lane - 1].?.arguments_head;
            }

            pub fn reserve(memory: *BashLaneMemory, lane: u8) bool {
                if (lane == 0) {
                    if (memory.base_head == null) memory.base_head = if (pages.Mapped(store_module.ArgumentsHead).map()) |fresh| fresh.value else |_| null;
                    return true;
                }
                if (memory.mapped[lane - 1] != null) return true;
                const fresh = pages.Mapped(MappedBashLane).map() catch return false;
                memory.mapped[lane - 1] = fresh.value;
                return true;
            }

            pub fn release(memory: *BashLaneMemory, lanes: []const u8) void {
                for (lanes) |lane| {
                    if (lane == 0) {
                        const held = memory.base_head orelse continue;
                        (pages.Mapped(store_module.ArgumentsHead){ .value = held }).unmap();
                        memory.base_head = null;
                        continue;
                    }
                    const held = memory.mapped[lane - 1] orelse continue;
                    (pages.Mapped(MappedBashLane){ .value = held }).unmap();
                    memory.mapped[lane - 1] = null;
                }
            }

            pub fn releaseAll(memory: *BashLaneMemory) void {
                var every: [store_module.cohort_max]u8 = undefined;
                for (&every, 0..) |*lane, i| lane.* = @intCast(i);
                memory.release(&every);
            }
        };

        pub fn takeBashPreparing(slot: *const Host.ExecutionSlot, workspace: *Host.Workspace) bash.PreparedCleanup {
            const active = &slot.bash_preparing;
            return switch (active.stage) {
                .queued => .{},
                .preparing => workspace.bash_lanes.at(active.lane).preparation.cancel(),
                .parked, .accepted => workspace.bash_lanes.at(active.lane).prepared.takeCleanup(),
            };
        }

        pub const BashLanes = bash_lanes.Lanes(store_module.cohort_max);

        const BashLaneUses = struct {
            uses: [store_module.cohort_max]bash_lanes.Use = undefined,
            slots: [store_module.cohort_max]*Host.ExecutionSlot = undefined,
            len: usize = 0,

            fn append(found: *BashLaneUses, use: bash_lanes.Use) void {
                found.uses[found.len] = use;
                found.len += 1;
            }

            fn of(run: *Host.Run) BashLaneUses {
                var found: BashLaneUses = .{};
                var walk = run.slots.each(.bash_preparing);
                while (walk.next()) |slot| {
                    found.slots[found.len] = slot;
                    found.append(.{ .lane = slot.bash_preparing.lane, .stage = slot.bash_preparing.stage });
                }
                return found;
            }
        };

        pub fn freeBashLanes(run: *Host.Run, memory: *BashLaneMemory, into: *[store_module.cohort_max]u8) []u8 {
            var found = BashLaneUses.of(run);
            for (run.homes) |home| {
                if (!home.unit.idle()) for (home.unit.retained.unresolved()) |*member| {
                    if (member.* != .model) continue;
                    const offer = member.model.input.bash orelse continue;
                    found.append(.{ .lane = memory.indexOf(offer.out), .stage = .parked });
                };
                const buffer = (home.bash orelse continue).buffer;
                found.append(.{ .lane = buffer, .stage = .parked });
            }
            return BashLanes.free(found.uses[0..found.len], into);
        }

        pub fn reservedBashLanes(run: *Host.Run, workspace: *Host.Workspace, wanted: usize, into: *[store_module.cohort_max]u8) []u8 {
            return reserveLanes(&workspace.bash_lanes, freeBashLanes(run, &workspace.bash_lanes, into), wanted);
        }

        pub fn reserveLanes(memory: anytype, free: []u8, wanted: usize) []u8 {
            var usable: usize = 0;
            for (free) |lane| {
                if (usable == wanted) break;
                if (!memory.reserve(lane)) continue;
                free[usable] = lane;
                usable += 1;
            }
            return free[0..usable];
        }

        pub const bash_labels: action_attempt.Labels = .{
            .admission = "Bash Attempt admission",
            .custody = "Bash custody attachment",
            .stop = "Bash stop reconciliation",
            .result = "Bash result settlement",
            .failure = "Bash failure settlement",
        };

        pub fn bashScratch(run: *Host.Run) bash.Scratch {
            return .{
                .io = run.shared.io,
                .path = run.shared.lease.paths.scratch.slice(),
                .budget = run.shared.retention.sharedBudget().narrowed(run.settings.limits.bash_scratch_limit_bytes),
            };
        }

        pub fn advanceBash(run: *Host.Run, workspace: *Host.Workspace, now: std.Io.Clock.Timestamp) bool {
            var made_progress = takeBashGroupAnswers(run);
            var checks: BashGroupChecks = .{};
            var walk = run.slots.each(.bash);
            while (walk.next()) |slot| made_progress = serviceBashGathering(run, slot, workspace, &checks) or made_progress;
            made_progress = serviceDueBash(run, workspace, now, &checks) or made_progress;
            var buffer: [256]u32 = undefined;
            const ready: ?[]u32 = if (run.shell.ready) |set| set.take(&buffer) else &.{};
            if (ready) |tokens| {
                std.mem.sortUnstable(u32, tokens, {}, std.sort.asc(u32));
                var last: ?u32 = null;
                for (tokens) |token| {
                    if (last == token) continue;
                    last = token;
                    const slot = run.slots.find(.{ .quiet = token }) orelse continue;
                    if (slot.bash.execution.due(now)) continue;
                    made_progress = serviceBashGathering(run, slot, workspace, &checks) or made_progress;
                }
            } else {
                var quiet_walk = run.slots.each(.bash_quiet);
                while (quiet_walk.next()) |slot| {
                    if (slot.bash.execution.due(now)) continue;
                    made_progress = serviceBashGathering(run, slot, workspace, &checks) or made_progress;
                }
            }
            return checks.submit(run, workspace) or made_progress;
        }

        fn serviceDueBash(run: *Host.Run, workspace: *Host.Workspace, now: std.Io.Clock.Timestamp, checks: *BashGroupChecks) bool {
            var walk = run.slots.dueBash(now) orelse return false;
            var made_progress = false;
            while (walk.next()) |slot| made_progress = serviceBashGathering(run, slot, workspace, checks) or made_progress;
            return made_progress;
        }

        pub fn takeBashGroupAnswers(run: *Host.Run) bool {
            const scanner = run.shell.groups orelse return false;
            var into: [bash_group_scan.capacity]bash_group_scan.Answer = undefined;
            var made_progress = false;
            for (scanner.take(&into)) |answer| {
                const slot = run.slots.at(answer.token);
                if (slot.* != .bash) continue;
                const awaited = slot.bash.execution.awaitedGroupCheck() orelse continue;
                if (!std.meta.eql(awaited, answer.check)) continue;
                made_progress = run.slots.changeBash(slot, bash.Execution.answerGroupCheck, .{ answer.alone, std.Io.Clock.Timestamp.now(run.shared.io, .awake) }) or made_progress;
            }
            return made_progress;
        }

        fn serviceBashGathering(run: *Host.Run, slot: *Host.ExecutionSlot, workspace: *Host.Workspace, checks: *BashGroupChecks) bool {
            const made_progress = serviceBash(run, slot, workspace);
            if (slot.* != .bash) return made_progress;
            const check = slot.bash.execution.owedGroupCheck() orelse return made_progress;
            checks.add(@intCast(run.slots.indexOf(slot)), check);
            return (checks.len == checks.checks.len and checks.submit(run, workspace)) or made_progress;
        }

        const BashGroupChecks = struct {
            checks: [bash.group_check_batch]bash.GroupCheck = undefined,
            tokens: [bash.group_check_batch]u32 = undefined,
            len: usize = 0,

            fn add(self: *BashGroupChecks, token: u32, check: bash.GroupCheck) void {
                self.checks[self.len] = check;
                self.tokens[self.len] = token;
                self.len += 1;
            }

            fn submit(self: *BashGroupChecks, run: *Host.Run, workspace: *Host.Workspace) bool {
                defer self.len = 0;
                if (self.len == 0) return false;
                const checks = self.checks[0..self.len];
                const tokens = self.tokens[0..self.len];
                const accepted = if (run.shell.groups) |scanner| scanner.ask(tokens, checks) else 0;
                for (tokens[0..accepted]) |token| run.slots.changeBash(run.slots.at(token), bash.Execution.askedGroupCheck, .{});
                if (accepted == self.len) return false;

                var alone: [bash.group_check_batch]bool = undefined;
                const remaining = alone[0 .. self.len - accepted];
                bash.groupsAlone(checks[accepted..], remaining);
                const answered = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
                var made_progress = false;
                for (tokens[accepted..], remaining) |token, is_alone| {
                    const slot = run.slots.at(token);
                    made_progress = run.slots.changeBash(slot, bash.Execution.answerGroupCheck, .{ is_alone, answered }) or made_progress;
                    if (is_alone) made_progress = serviceBash(run, slot, workspace) or made_progress;
                }
                return made_progress;
            }
        };

        fn serviceBash(run: *Host.Run, slot: *Host.ExecutionSlot, workspace: *Host.Workspace) bool {
            var made_progress = false;
            switch (slot.*) {
                .bash => |*active| {
                    if (active.completed != null) return false;
                    if (comptime test_pause.enabled) {
                        if (active.gate == .holding_exit) {
                            if (Host.actionHeld(run, .action_bash_exit_observed, active.attempt.binding)) return false;
                            active.gate = .unpassed;
                        }
                    }
                    const service = run.slots.changeBash(slot, bash.Execution.service, .{ bashScratch(run), @as([]u8, &workspace.bash_window) });
                    made_progress = made_progress or service.made_progress;
                    if (service.cleanup) |cutoff| {
                        @import("stderr.zig").diagnostic("rui: Bash cleanup unconfirmed action={d} original_pid={d} original_pgid={d} reason={t} phase={t} signal_failed={}\n", .{
                            active.attempt.binding.action_id, cutoff.spawn_pgid, cutoff.spawn_pgid, cutoff.reason, cutoff.phase, cutoff.signal_failed,
                        });
                    }
                    if (service.timeout_action) |action| {
                        run.shared.probes.traceActionDeadline("bash_deadline_serviced", action.deadline_ns, action.signal_failed, active.attempt.binding);
                    }
                    run.shared.probes.traceBashExit(service.leader_observed, active.attempt.binding);
                    if (comptime test_pause.enabled) {
                        if (service.leader_observed == .open_pipes and Host.actionHeld(run, .action_bash_exit_observed, active.attempt.binding)) {
                            active.gate = .holding_exit;
                            return true;
                        }
                    }
                    if (service.fault) |err| {
                        made_progress = failBash(run, slot, "Bash process service", err) or made_progress;
                    }
                    if (service.retired) if (active.context) |id| {
                        run.shell.contexts.retire(.{ .id = id, .binding = active.attempt.binding }) catch unreachable;
                        active.context = null;
                    };
                    if (active.delivery == .open and service.retired) {
                        if (run.homes.len != 0) {
                            if (comptime test_pause.enabled) {
                                if (holdBashResult(run, active)) return made_progress;
                            }
                            const binding = active.attempt.binding;
                            const home = run.homeOf(&binding.session);
                            active.completed = .{ .slot = active.attempt.token.index };
                            home.ready.append(&active.completed.?.node);
                        } else completeBash(run, slot);
                        made_progress = true;
                    }
                    if (active.delivery == .closed and service.retired) {
                        if (comptime test_pause.enabled) {
                            if (active.gate == .holding_result) {
                                if (Host.actionHeld(run, .action_result_committed, active.attempt.binding)) return made_progress;
                                active.gate = .result_passed;
                            }
                        }
                        const closed = &active.delivery.closed;
                        const now = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
                        if (now.raw.nanoseconds >= closed.reclaim_at.raw.nanoseconds) {
                            made_progress = reclaimBash(run, slot, now) or made_progress;
                        }
                    }
                },
                else => {},
            }
            return made_progress;
        }

        pub fn queueBashAttempt(run: *Host.Run, lane: u8, attempt: action_attempt.Attempt) void {
            const slot = run.slots.at(attempt.token.index);
            std.debug.assert(slot.* == .free);
            run.slots.moveSlot(run.shared.lifecycle, slot, .bash_preparing, .{ .attempt = attempt, .lane = lane });
        }

        pub fn startOldestBash(run: *Host.Run, workspace: *Host.Workspace) bool {
            const found = BashLaneUses.of(run);
            if (run.homes.len == 0) for (found.uses[0..found.len]) |use| {
                if (use.stage == .preparing) return false;
            };
            var eligible = found.uses;
            for (eligible[0..found.len], found.slots[0..found.len]) |*use, slot| {
                use.available = run.canPrepareBash(slot.bash_preparing.attempt.binding);
                if (comptime test_pause.enabled) {
                    if (Host.actionHeld(run, .action_attempt_committed, slot.bash_preparing.attempt.binding)) use.available = false;
                }
            }
            const next = BashLanes.nextToPrepare(eligible[0..found.len]) orelse return false;
            prepareBashAttempt(run, workspace, found.slots[next]);
            return true;
        }

        fn prepareBashAttempt(run: *Host.Run, workspace: *Host.Workspace, slot: *Host.ExecutionSlot) void {
            const active = &slot.bash_preparing;
            active.stage = .preparing;
            const buffer = workspace.bash_lanes.at(active.lane);
            const input = &buffer.input;
            const head = workspace.bash_lanes.head(active.lane);
            const action_binding = active.attempt.binding;
            run.shared.probes.traceAction("bash_prepare_start", action_binding);
            const arguments = run.shared.store.locate(run.shared.store.bindToRef(input.session.slice()), input.runner.bash.arguments);
            const known = if (head) |kept| kept.of(input.runner.bash.arguments) else &.{};
            const seed = if (run.homes.len == 0) known else bash.Preparation.completeHead(known, input.arguments.length);
            if (buffer.preparation.start(
                bashScratch(run),
                run.shared.allocator,
                arguments,
                seed,
                input,
                run.shared.lease.paths.selector(),
                run.settings.bash_path,
                action_binding.action_id,
                run.shared.probes.bashFaults(),
            )) |failure| {
                var owned = failure;
                finishBashPreparationFailure(run, slot, &owned);
            }
        }

        pub fn advanceBashPreparation(run: *Host.Run, workspace: *Host.Workspace) bool {
            run.shell.contexts.reap();
            var progressed = false;
            var walk = run.slots.each(.bash_preparing);
            while (walk.next()) |slot| progressed = advanceBashLane(run, workspace, slot) or progressed;
            if (run.shared.lifecycle.launchAllowed()) progressed = startOldestBash(run, workspace) or progressed;
            var free: [store_module.cohort_max]u8 = undefined;
            workspace.bash_lanes.release(freeBashLanes(run, &workspace.bash_lanes, &free));
            return progressed;
        }

        fn advanceBashLane(run: *Host.Run, workspace: *Host.Workspace, slot: *Host.ExecutionSlot) bool {
            const active = &slot.bash_preparing;
            if (active.stage != .accepted and !run.canPrepareBash(active.attempt.binding)) return false;
            const buffer = workspace.bash_lanes.at(active.lane);
            const prepared = &buffer.prepared;
            if (!run.mayPrepare()) {
                discardBashResources(run, slot, takeBashPreparing(slot, workspace));
                return true;
            }
            switch (active.stage) {
                .queued => return false,
                .accepted => return advanceAccepted(run, slot, prepared),
                .parked => {
                    const ticket = active.awaiting_sync orelse unreachable;
                    switch (bashLaunchStep(run, slot, ticket)) {
                        .wait => return false,
                        .launch => startDurableBash(run, slot, prepared, ticket),
                        .discard => discardBashResources(run, slot, takeBashPreparing(slot, workspace)),
                    }
                },
                .preparing => {
                    if (run.homes.len != 0) if (buffer.preparation.windowRequest()) |request| {
                        const home = run.homeOf(&active.attempt.binding.session);
                        _ = home.unit.submit(request) catch |err| {
                            run.shared.lifecycle.fenceDispatch("Bash argument window", err);
                            return true;
                        };
                        return true;
                    };
                    var progress = buffer.preparation.advance(prepared, &workspace.bash_window);
                    switch (progress) {
                        .pending => {},
                        .failed => |*failure| finishBashPreparationFailure(run, slot, failure),
                        .prepared => launchPreparedBash(run, slot, prepared),
                    }
                },
            }
            return true;
        }

        pub fn finishBashPreparationFailure(run: *Host.Run, slot: *Host.ExecutionSlot, failure: *bash.PreparationFailure) void {
            const canonical_failure = failure.cause == error.InvalidCanonicalBashDescriptor or
                failure.cause == error.ShortCanonicalRead;
            if (failure.cause == error.BashCommandTooLong) {
                settleActionFailure(run, slot, .prepare, std.fmt.comptimePrint(
                    "Bash was not started: the decoded command exceeds {d} bytes. Split long content across several smaller commands.",
                    .{tools.bash_max_command_bytes},
                ));
            } else if (failure.cause == error.BashStdinTooLong) {
                settleActionFailure(run, slot, .prepare, std.fmt.comptimePrint(
                    "Bash was not started: decoded stdin exceeds {d} bytes. Split the input across smaller calls or read an existing file.",
                    .{tools.bash_max_stdin_bytes},
                ));
            } else if (!canonical_failure) {
                settleActionFailure(run, slot, .storage_failed, "Bash preparation failed.");
            }
            if (failure.cleanup.reclaim(bashScratch(run))) |failed| {
                retainBashPreparedCleanup(run, slot, failure.cleanup, failed);
                return;
            }
            if (canonical_failure or run.shared.store.isFenced()) {
                run.shared.lifecycle.fenceDispatch("Bash canonical preparation", failure.cause);
            }
            run.release(slot);
        }

        pub fn discardBashResources(
            run: *Host.Run,
            slot: *Host.ExecutionSlot,
            resources: bash.PreparedCleanup,
        ) void {
            const active = &slot.bash_preparing;
            if (active.context) |id| {
                const stopped = run.shell.contexts.stop(.{ .id = id, .binding = active.attempt.binding }) catch unreachable;
                std.debug.assert(stopped == .cancelled);
                active.context = null;
            }
            var cleanup = resources;
            if (cleanup.reclaim(bashScratch(run))) |failed| {
                retainBashPreparedCleanup(run, slot, cleanup, failed);
                return;
            }
            run.release(slot);
        }

        pub fn launchPreparedBash(run: *Host.Run, slot: *Host.ExecutionSlot, prepared: *bash.Prepared) void {
            const action_binding = slot.bash_preparing.attempt.binding;
            run.shared.probes.traceAction("bash_prepared", action_binding);
            run.shared.probes.holdAt(.{ .action_launch = action_binding });
            if (!run.mayPrepare()) {
                discardBashResources(run, slot, prepared.takeCleanup());
                return;
            }
            const ticket = Host.launchTicket(run, &action_binding.session, "Bash dispatch handoff", run.shared.probes.hooks.observation_plan == .mixed_timing) orelse {
                discardBashResources(run, slot, prepared.takeCleanup());
                return;
            };
            switch (bashLaunchStep(run, slot, ticket)) {
                .wait => {
                    slot.bash_preparing.awaiting_sync = ticket;
                    slot.bash_preparing.stage = .parked;
                    run.shared.probes.traceAction("bash_parked", action_binding);
                },
                .launch => startDurableBash(run, slot, prepared, ticket),
                .discard => discardBashResources(run, slot, prepared.takeCleanup()),
            }
        }

        fn bashLaunchStep(run: *Host.Run, slot: *Host.ExecutionSlot, ticket: store_module.Ticket) Host.ParkedStep {
            var ready: ?store_module.TicketTiming = null;
            const probes = run.shared.probes;
            const step = gatedBashLaunch(run, slot, Host.parkedLaunch(run, ticket, "Bash dispatch handoff", if (probes.hooks.observation_plan == .mixed_timing) &ready else null));
            if (ready) |at| {
                if (slot.bash_preparing.awaiting_sync != null) probes.traceTicketReady(slot.bash_preparing.attempt.binding, at);
            }
            return step;
        }

        pub fn startDurableBash(run: *Host.Run, slot: *Host.ExecutionSlot, prepared: *bash.Prepared, ticket: store_module.Ticket) void {
            const action_binding = slot.bash_preparing.attempt.binding;
            run.shared.probes.traceAction("bash_durable", action_binding);
            const active = &slot.bash_preparing;
            switch (active.attempt.launchDurable(.effect, .now(run.shared.io, .awake), ticket, .{
                .owner = &run.shell.contexts,
                .binding = action_binding,
                .operation = prepared.operation,
                .id = &active.context,
            }, accept)) {
                .started => {
                    active.stage = .accepted;
                    const unit = if (run.homes.len == 0) null else &run.homeOf(&action_binding.session).unit;
                    active.attempt.acknowledge(unit) catch |err| run.storeFailure("shell handoff", err);
                    run.shared.probes.traceAction("bash_handoff_committed", action_binding);
                    return;
                },
                .authority => |err| run.shared.lifecycle.fenceDispatch("shell launch authority", err),
                .handoff => |err| {
                    if (run.shared.lifecycle.retryLaunch(err)) {
                        active.awaiting_sync = ticket;
                        active.stage = .parked;
                        return;
                    }
                    switch (err) {
                        error.ShellLost, error.ShellClosing => settleActionFailure(run, slot, .spawn, "Shell unavailable. Open a new shell."),
                        error.ShellLimit => settleActionFailure(run, slot, .prepare, "Shell limit reached. Close an unused shell."),
                        error.ShellQueueFull => settleActionFailure(run, slot, .prepare, "Shell queue full. Wait for a command to finish."),
                        error.OutOfMemory, error.ShellIdCollision, error.InvalidDirectory => settleActionFailure(run, slot, .prepare, "Shell setup failed."),
                        else => handoffFailure(run, slot, err),
                    }
                },
            }
            discardBashResources(run, slot, prepared.takeCleanup());
        }

        fn accept(c: anytype) !void {
            c.id.* = (try c.owner.accept(c.binding, c.operation)).id;
        }

        fn handoffFailure(run: *Host.Run, slot: *Host.ExecutionSlot, err: anyerror) void {
            switch (result_fault.storeFailure(run.shared.store.isFenced(), err)) {
                .fence, .unproven => run.storeFailure("shell dispatch handoff", err),
                .unsettled => {},
                .stopped => settleActionFailure(run, slot, .cancelled, "Bash was stopped before launch."),
            }
        }

        const Launch = struct {
            allocator: std.mem.Allocator,
            owner: *shell.Owner,
            ticket: shell.Ticket,
            prepared: *bash.Prepared,
            pad: *const bash.LaunchPad,
            outcome: union(enum) { preparing, running: *bash.Execution, setup: shell.Completion, closed } = .preparing,
            refused: bash.ArgumentSizes = .{},

            fn start(self: *Launch) !void {
                switch (self.prepared.operation) {
                    .open, .configure => {
                        const completed = self.owner.setup(self.ticket) catch return error.ShellSetupFailed;
                        if (completed) |done| self.outcome = .{ .setup = done };
                    },
                    .close => {
                        self.owner.close(self.ticket) catch unreachable;
                        self.outcome = .closed;
                    },
                    .run => {
                        const created = try self.allocator.create(bash.Execution);
                        errdefer self.allocator.destroy(created);
                        try self.owner.run(self.ticket, self.prepared, created, &self.refused, self.pad);
                        self.outcome = .{ .running = created };
                    },
                }
            }
        };

        fn advanceAccepted(run: *Host.Run, slot: *Host.ExecutionSlot, prepared: *bash.Prepared) bool {
            const active = &slot.bash_preparing;
            const binding = active.attempt.binding;
            const ticket: shell.Ticket = .{ .id = active.context.?, .binding = binding };
            if (!(run.shell.contexts.ready(ticket) catch unreachable)) return false;
            if (run.homes.len != 0 and !run.shared.store.bindTo(&binding.session).available()) return false;
            var launch: Launch = .{ .allocator = run.shared.allocator, .owner = &run.shell.contexts, .ticket = ticket, .prepared = prepared, .pad = &run.shell.pad };
            active.attempt.resumeEffect(&launch, Launch.start) catch |err| {
                if (run.shared.lifecycle.retryLaunch(err)) return false;
                switch (err) {
                    error.BashSpawnFailed, error.BashArgumentsTooLarge => {
                        active.context = null;
                        if (err == error.BashArgumentsTooLarge) settleArgumentsTooLarge(run, slot, launch.refused) else settleActionFailure(run, slot, .spawn, "Bash process creation failed.");
                    },
                    error.ShellSetupFailed => settleActionFailure(run, slot, .prepare, "Shell setup failed."),
                    error.OutOfMemory => settleActionFailure(run, slot, .spawn, "Bash process creation failed."),
                    else => handoffFailure(run, slot, err),
                }
                discardBashResources(run, slot, prepared.takeCleanup());
                return true;
            };
            switch (launch.outcome) {
                .preparing => return true,
                .running => |created| {
                    run.slots.startBash(run.shared.lifecycle, slot, created, run.shell.ready);
                    run.shared.probes.traceActionDeadline("bash_deadline_established", created.deadlineNs(), false, binding);
                    return true;
                },
                .closed => settleText(run, slot, .succeeded, "Shell closed.", null),
                .setup => |done| {
                    defer done.deinit();
                    if (done.result) |state| {
                        settleText(run, slot, .succeeded, state.reply, null);
                    } else |_| settleActionFailure(run, slot, .prepare, "Shell setup failed. Check the absolute directory and access to its AGENTS.md files.");
                },
            }
            active.context = null;
            discardBashResources(run, slot, prepared.takeCleanup());
            return true;
        }

        pub const BashCompletion = struct {
            slot: *Host.ExecutionSlot,
            result: *tool_result.Result,

            pub fn submit(self: *BashCompletion, run: *Host.Run, slot: *Host.ExecutionSlot, unit: *store_module.LaneUnit, more: bool) !void {
                const output = try self.prepare(run, slot) orelse return;
                if (!self.claim(run)) return error.DuplicateTerminalDelivery;
                unit.settleAction(output, more) catch |err| {
                    self.finish(run, err);
                    return err;
                };
            }

            noinline fn prepare(self: *BashCompletion, run: *Host.Run, slot: *Host.ExecutionSlot) !?store_module.Store.ActionSettleItem {
                const active = &slot.bash;
                const binding = active.attempt.binding;
                run.shared.probes.traceAction("bash_retired", binding);
                const result = Host.toolResults(run).create(binding.action_id, tool_record.Runner.bash.resultProfile(true)) catch |err| {
                    _ = failBash(run, slot, "Bash result allocation", err);
                    return err;
                };
                const code = active.execution.writeResult(bashScratch(run), run.shared.retention, result) catch |err| {
                    defer result.destroy();
                    _ = failBash(run, slot, "Bash outcome materialization", err);
                    return null;
                };
                const value = switch (result.finish()) {
                    .value => |value| value,
                    .failed => |failure| {
                        defer result.destroy();
                        _ = active.attempt.fence("Bash result finalization", failure.failure);
                        closeBashDelivery(run, slot);
                        return null;
                    },
                };
                self.* = .{ .slot = slot, .result = result };
                return .{
                    .binding = binding,
                    .code = code,
                    .faults = run.shared.probes.storeFaults(.bash_result),
                    .result = .{ .value = value, .evidence = bashResultEvidence(code) },
                };
            }

            fn claim(self: *BashCompletion, run: *Host.Run) bool {
                if (run.slots.claimTerminalDelivery(self.slot.bash.attempt.token)) return true;
                self.finish(run, error.DuplicateTerminalDelivery);
                return false;
            }

            pub fn finish(self: *BashCompletion, run: *Host.Run, settled: anyerror!store_module.ActionSettlement) void {
                defer self.result.destroy();
                self.result.settleRetention(if (settled) |answer| answer.kept else |_| false);
                run.shared.probes.traceAction("bash_result_returned", self.slot.bash.attempt.binding);
                closeBashDelivery(run, self.slot);
            }
        };

        pub noinline fn completeBash(run: *Host.Run, slot: *Host.ExecutionSlot) void {
            var completion: BashCompletion = undefined;
            const item = (completion.prepare(run, slot) catch return) orelse return;
            run.shared.probes.holdAt(.{ .action_result = item.binding });
            if (comptime test_pause.enabled) Host.reachAction(run, .action_result_ready, item.binding);
            if (!completion.claim(run)) return;
            const settled = run.shared.store.settleActionAttemptResult(item.binding, item.code, item.result, item.faults);
            completion.finish(run, settled);
            _ = settled catch |err| return run.storeFailure(bash_labels.result, err);
            if (comptime test_pause.enabled) Host.reachAction(run, .action_result_committed, item.binding);
        }

        fn failBash(run: *Host.Run, slot: *Host.ExecutionSlot, phase: []const u8, err: anyerror) bool {
            _ = slot.bash.attempt.fence(phase, .{ .capture = err });
            if (slot.bash.delivery != .open) return false;
            closeBashDelivery(run, slot);
            return true;
        }

        pub fn closeBashDelivery(run: *Host.Run, slot: *Host.ExecutionSlot) void {
            var closed = slot.bash;
            std.debug.assert(closed.delivery == .open);
            closed.completed = null;
            closed.delivery = .{ .closed = .{ .closing = closed.attempt.close(), .reclaim_at = .now(run.shared.io, .awake) } };
            run.slots.moveSlot(run.shared.lifecycle, slot, .bash, closed);
            run.shared.probes.traceAction("cleanup_started", closed.attempt.binding);
        }

        pub fn reclaimBash(run: *Host.Run, slot: *Host.ExecutionSlot, now: std.Io.Clock.Timestamp) bool {
            const active = &slot.bash;
            const closed = &active.delivery.closed;
            const retry_at = now.addDuration(.{ .raw = .fromMilliseconds(100), .clock = .awake });
            if (run.shared.probes.bashReclaimHeld(active.attempt.binding, closed.reclaim_failed)) {
                closed.reclaim_at = retry_at;
                return false;
            }
            if (active.execution.reclaimCaptures(bashScratch(run))) |failed| {
                const first_failure = !closed.reclaim_failed;
                closed.reclaim_failed = true;
                closed.reclaim_at = retry_at;
                if (first_failure) retainBashFailure(run, "Bash resource reclamation", failed);
                return first_failure;
            }
            const binding = active.attempt.binding;
            const closing = closed.closing;
            const bash_execution = active.execution;
            run.slots.moveSlot(run.shared.lifecycle, slot, .free, {});
            run.shared.allocator.destroy(bash_execution);
            closing.finish();
            run.shared.probes.traceAction("cleanup_completed", binding);
            return true;
        }

        fn retainBashFailure(run: *Host.Run, phase: []const u8, failure: bash.CleanupFailure) void {
            var buffer: [144]u8 = undefined;
            run.shared.lifecycle.retainFailure(phase, failure.err, failure.describe(&buffer));
        }

        fn retainBashPreparedCleanup(
            run: *Host.Run,
            slot: *Host.ExecutionSlot,
            cleanup: bash.PreparedCleanup,
            failure: bash.CleanupFailure,
        ) void {
            retainBashFailure(run, "Bash preparation cleanup", failure);
            const closing = slot.bash_preparing.attempt.close();
            run.slots.moveSlot(run.shared.lifecycle, slot, .bash_prepared_cleanup, .{
                .binding = slot.bash_preparing.attempt.binding,
                .closing = closing,
                .cleanup = cleanup,
            });
        }

        noinline fn settleArgumentsTooLarge(run: *Host.Run, slot: *Host.ExecutionSlot, sizes: bash.ArgumentSizes) void {
            var message: [bash.arguments_message_bytes]u8 = undefined;
            settleActionFailure(run, slot, .prepare, bash.argumentsTooLargeMessage(&message, sizes));
        }

        fn settleActionFailure(run: *Host.Run, slot: *Host.ExecutionSlot, failure: BashBeforeLaunch, result: []const u8) void {
            const code: store_module.ActionResolutionCode = switch (failure) {
                .prepare, .spawn => .spawn_failed,
                .storage_failed => .storage_failed,
                .cancelled => .cancelled,
            };
            settleText(run, slot, code, result, bashBeforeLaunch(failure));
        }

        fn settleText(run: *Host.Run, slot: *Host.ExecutionSlot, code: store_module.ActionResolutionCode, result: []const u8, evidence: ?diagnostics.Evidence) void {
            if (run.homes.len != 0) {
                const attempt = &slot.bash_preparing.attempt;
                if (!run.slots.claimTerminalDelivery(attempt.token)) return;
                const unit = &run.homeOf(&attempt.binding.session).unit;
                unit.queueTerminal(run.shared.allocator, .{ .action = .{
                    .binding = attempt.binding,
                    .code = code,
                    .result = .{ .value = .{ .text = result }, .evidence = evidence },
                    .faults = run.shared.probes.storeFaults(.action_result),
                } }) catch |err| run.storeFailure("Bash failure delivery", err);
                return;
            }
            _ = slot.bash_preparing.attempt.settleText(.{ .code = code, .text = result, .evidence = evidence });
        }

        pub fn bashReservationOf(run: *Host.Run, workspace: *Host.Workspace, entry: *Host.SettleEntry) @FieldType(store_module.Store.SettleItem, "bash") {
            const probes = run.shared.probes;
            const binding = entry.owner.binding;
            const decision = run.settlementBashCapacity(entry.output.call_count);
            const capacity = switch (decision) {
                .offer => |value| value,
                else => {
                    probes.traceOperation(@tagName(decision), binding);
                    return null;
                },
            };
            var free: [store_module.cohort_max]u8 = undefined;
            const lanes = reservedBashLanes(run, workspace, 1, &free);
            if (lanes.len == 0) {
                probes.traceOperation("bash_lane_unavailable", binding);
                return null;
            }
            if (!Host.coverNextCall(run)) {
                probes.traceOperation("bash_cover_failed", binding);
                return null;
            }
            const lane = lanes[0];
            entry.bash = run.slots.take() orelse {
                probes.traceOperation("bash_offer_declined", binding);
                return null;
            };
            entry.bash_lane = lane;
            return .{
                .capacity = capacity,
                .timeout_ms = run.settings.bash_timeout_ms,
                .out = &workspace.bash_lanes.at(lane).input,
                .head = workspace.bash_lanes.head(lane),
            };
        }

        fn gatedBashLaunch(run: *Host.Run, slot: *Host.ExecutionSlot, step: Host.ParkedStep) Host.ParkedStep {
            if (comptime test_pause.enabled) {
                const preparing = &slot.bash_preparing;
                if (step != .discard and preparing.gate != .handoff_passed) {
                    if (Host.actionHeld(run, .action_before_handoff, preparing.attempt.binding)) {
                        preparing.gate = .holding_handoff;
                        return .wait;
                    }
                    preparing.gate = .handoff_passed;
                }
            }
            return step;
        }

        fn holdBashResult(run: *Host.Run, active: anytype) bool {
            const held = Host.actionHeld(run, .action_result_ready, active.attempt.binding);
            active.gate = if (held) .holding_result else .result_passed;
            return held;
        }

        pub fn admitted(run: *Host.Run, reservation: *?Host.ShellReservation, attempts: action_attempt.Parts, answer: store_module.BashAnswer, draining: bool) !void {
            const held = reservation.*.?;
            reservation.* = null;
            if (draining) {
                run.slots.giveBack(&.{held.token});
                _ = try answer;
                return;
            }
            if (try action_attempt.attachSettled(attempts, held.token, bash_labels, answer)) |attempt| queueBashAttempt(run, held.buffer, attempt);
        }
    };
}

const BashBeforeLaunch = enum { prepare, spawn, storage_failed, cancelled };

fn bashBeforeLaunch(failure: BashBeforeLaunch) @import("diagnostic.zig").Evidence {
    return .{ .primary = .{ .effect = .excluded, .cause = switch (failure) {
        .prepare, .storage_failed => .{ .tool = .prepare },
        .spawn => .{ .tool = .spawn },
        .cancelled => .interrupted,
    } }, .capture = .inapplicable };
}

fn bashResultEvidence(code: store_module.ActionResolutionCode) ?@import("diagnostic.zig").Evidence {
    return switch (code) {
        .storage_failed => .{ .primary = .{ .cause = .{ .tool = .capture }, .effect = .possible }, .capture = .failed },
        .failed => .{ .primary = .{ .effect = .answered } },
        else => null,
    };
}

test "Action diagnostics distinguish Bash preparation from lost output after launch" {
    try std.testing.expectEqual(.spawn, bashBeforeLaunch(.spawn).primary.cause.tool);
    const before = bashBeforeLaunch(.storage_failed);
    try std.testing.expectEqual(.excluded, before.primary.effect);
    try std.testing.expectEqual(.prepare, before.primary.cause.tool);
    const after = bashResultEvidence(.storage_failed).?;
    try std.testing.expectEqual(.possible, after.primary.effect);
    try std.testing.expectEqual(.capture, after.primary.cause.tool);
    try std.testing.expectEqual(.failed, after.capture);
}
