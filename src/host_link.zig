const std = @import("std");
const host_restart = @import("host_restart.zig");
const line = @import("line.zig");
const line_wire = @import("line_wire.zig");
const request_wait = @import("request_wait.zig");
const ticket_ledger = @import("ticket_ledger.zig");

const max_chats = 4;
const max_commands = 4;
const max_targets = 1 + max_chats + max_commands;
const max_session_ids = max_chats + max_commands;
const max_effects = max_targets + 6;

const silence_grace_ms = 10_000;
const capacity_retry_ms = 30_000;
const store_retry_ms = 30_000;
const redial_min_ms = 250;
const redial_max_ms = 4_000;
const list_poll_ms = 1_000;
const chat_poll_ms = 250;

pub const Slot = enum { line, host_read, refresh, target0, target1, target2, target3, target4, target5, target6, target7, target8 };
const target_slots = [max_targets]Slot{ .target0, .target1, .target2, .target3, .target4, .target5, .target6, .target7, .target8 };
const Ledger = ticket_ledger.LedgerOf(Slot);
pub const Ticket = Ledger.Ticket;

pub fn Ids(comptime capacity: usize) type {
    return struct {
        items: [capacity]line_wire.Id = undefined,
        len: usize = 0,

        pub fn add(self: *@This(), id: line_wire.Id) void {
            std.debug.assert(self.len < capacity);
            self.items[self.len] = id;
            self.len += 1;
        }

        pub fn slice(self: *const @This()) []const line_wire.Id {
            return self.items[0..self.len];
        }
    };
}

const SessionIds = Ids(max_session_ids);

pub const Target = union(enum) {
    list,
    chat: line_wire.Id,
    command: line_wire.Id,
};

pub const Interest = struct {
    list: bool = false,
    chats: Ids(max_chats) = .{},
    commands: Ids(max_commands) = .{},

    pub fn addChat(self: *Interest, session: line_wire.Id) void {
        self.chats.add(session);
    }

    pub fn command(session: line_wire.Id) Interest {
        var interest: Interest = .{};
        interest.commands.add(session);
        return interest;
    }
};

pub const Watch = union(enum) {
    all,
    sessions: SessionIds,
};

pub const Refusal = enum { instance_changed, capacity, no_line_route, other };
pub const DialOutcome = union(enum) { open, refused: Refusal, unreachable_host };

pub const Dialed = struct { ticket: Ticket, outcome: DialOutcome };
pub const Arrived = struct { ticket: Ticket, frame: line_wire.ServerFrame };
pub const HostRead = struct {
    ticket: Ticket,
    seen: host_restart.Seen,
    instance: ?[16]u8,
    start_available: bool,
};

pub const Event = union(enum) {
    interest: Interest,
    frame: Arrived,
    dialed: Dialed,
    closed: Ticket,
    lost,
    read_done: Ticket,
    read_failed: Ticket,
    host_read: HostRead,
    refreshed: [16]u8,
    changed: Target,
    upgrade: enum { holds, released },
    tick,
};

pub const Dial = struct { ticket: Ticket, instance: ?[16]u8, retry: bool };

pub const Effect = union(enum) {
    dial: Dial,
    send_watch: Watch,
    close_line: Ticket,
    reread: struct { target: Target, ticket: Ticket, instance: [16]u8 },
    read_host: Ticket,
    start_host,
};

pub const Effects = struct {
    items: [max_effects]Effect = undefined,
    len: usize = 0,

    fn push(self: *Effects, effect: Effect) void {
        std.debug.assert(self.len < max_effects);
        self.items[self.len] = effect;
        self.len += 1;
    }

    pub fn slice(self: *const Effects) []const Effect {
        return self.items[0..self.len];
    }
};

pub const View = enum { live, polling, reconnecting, host_lost, store_failed, idle };

const Phase = enum { clean, dirty, reading, reading_dirty, failed };

const TargetEvent = union(enum) {
    changed,
    poll_tick,
    entered_polling,
    sent,
    read_done,
    read_failed,
    retry_due,
    reset,
};

const Watched = struct {
    target: Target,
    phase: Phase = .dirty,
    polls: u8 = 0,
    poll_due_ms: u64 = 0,
    failures: u8 = 0,
    retry_ms: u64 = 0,

    fn new(target: Target, now_ms: u64) Watched {
        return .{ .target = target, .poll_due_ms = now_ms + pollIntervalMs(target, 0) };
    }

    fn on(watched: *Watched, event: TargetEvent, now_ms: u64) void {
        switch (event) {
            .changed => watched.phase = owedPhase(watched.phase),
            .poll_tick => if (watched.poll_due_ms <= now_ms) {
                watched.phase = owedPhase(watched.phase);
                watched.polls +|= 1;
                watched.poll_due_ms = now_ms + pollIntervalMs(watched.target, watched.polls);
            },
            .entered_polling => {
                watched.phase = owedPhase(watched.phase);
                watched.polls = 0;
                watched.poll_due_ms = now_ms + pollIntervalMs(watched.target, 0);
            },
            .sent => watched.phase = .reading,
            .read_done => {
                watched.failures = 0;
                watched.phase = switch (watched.phase) {
                    .reading => .clean,
                    .reading_dirty => .dirty,
                    .clean, .dirty, .failed => watched.phase,
                };
            },
            .read_failed => {
                watched.retry_ms = now_ms + redialDelayMs(watched.failures);
                watched.failures +|= 1;
                watched.phase = .failed;
            },
            .retry_due => if (watched.phase == .failed and watched.retry_ms <= now_ms) {
                watched.phase = .dirty;
            },
            .reset => {
                watched.phase = .dirty;
                watched.failures = 0;
            },
        }
    }
};

fn owedPhase(phase: Phase) Phase {
    return switch (phase) {
        .clean, .dirty => .dirty,
        .reading, .reading_dirty => .reading_dirty,
        .failed => .failed,
    };
}

const Link = union(enum) {
    idle,
    dialing: struct { failures: u8 },
    open: struct { last_frame_ms: u64, sent: ?Watch = null },
    probing: struct { failures: u8 },
    backoff: struct { until_ms: u64, failures: u8 },
    polling: struct { retry_line_ms: ?u64 },
    held,
    store_failed: struct { probe_at_ms: ?u64 = null },
};

const LinkEvent = union(enum) {
    wanted,
    no_targets,
    frame,
    watch_sent: Watch,
    watch_reset,
    frame_store_failed,
    frame_host_stopping,
    dialed_open,
    dialed_capacity,
    dialed_no_route,
    dialed_instance_changed,
    dialed_other,
    dialed_unreachable,
    closed,
    lost,
    holds,
    silenced,
    store_retry_due,
    backoff_due,
    retry_line_due,
    released,
    read_failed,
    read_answered: ProbeAnswer,
};

const ProbeAnswer = struct {
    lost: bool,
    moved: bool,
};

const LineExit = enum { keep, close_line, line_gone };

fn lineExit(link: Link, event: LinkEvent) LineExit {
    return switch (event) {
        .no_targets, .holds, .lost => switch (link) {
            .open, .dialing => .close_line,
            else => .keep,
        },
        .frame_store_failed, .frame_host_stopping, .silenced => switch (link) {
            .open => .close_line,
            else => .keep,
        },
        .closed => switch (link) {
            .open, .dialing => .line_gone,
            else => .keep,
        },
        .dialed_instance_changed => switch (link) {
            .dialing => .line_gone,
            else => .keep,
        },
        else => .keep,
    };
}

fn backoffFrom(now_ms: u64, failures: u8) Link {
    return .{ .backoff = .{ .until_ms = now_ms + redialDelayMs(failures), .failures = failures } };
}

fn linkAfter(link: Link, event: LinkEvent, now_ms: u64) Link {
    return switch (event) {
        .wanted => switch (link) {
            .idle => .{ .dialing = .{ .failures = 0 } },
            else => link,
        },
        .no_targets => switch (link) {
            .open, .dialing, .probing, .backoff, .polling, .store_failed => .idle,
            .idle, .held => link,
        },
        .frame => switch (link) {
            .open => |open| .{ .open = .{ .last_frame_ms = now_ms, .sent = open.sent } },
            else => link,
        },
        .watch_sent => |watch| switch (link) {
            .open => |open| .{ .open = .{ .last_frame_ms = open.last_frame_ms, .sent = watch } },
            else => link,
        },
        .watch_reset => switch (link) {
            .open => |open| .{ .open = .{ .last_frame_ms = open.last_frame_ms, .sent = null } },
            else => link,
        },
        .frame_store_failed => switch (link) {
            .open => .{ .store_failed = .{} },
            else => link,
        },
        .frame_host_stopping, .silenced => switch (link) {
            .open => .{ .probing = .{ .failures = 0 } },
            else => link,
        },
        .dialed_open => switch (link) {
            .dialing => .{ .open = .{ .last_frame_ms = now_ms } },
            else => link,
        },
        .dialed_capacity => switch (link) {
            .dialing => .{ .polling = .{ .retry_line_ms = now_ms + capacity_retry_ms } },
            else => link,
        },
        .dialed_no_route => switch (link) {
            .dialing => .{ .polling = .{ .retry_line_ms = null } },
            else => link,
        },
        .dialed_instance_changed => switch (link) {
            .dialing => .{ .probing = .{ .failures = 0 } },
            else => link,
        },
        .dialed_other => switch (link) {
            .dialing => |dialing| backoffFrom(now_ms, dialing.failures +| 1),
            else => link,
        },
        .dialed_unreachable => switch (link) {
            .dialing => |dialing| .{ .probing = .{ .failures = dialing.failures +| 1 } },
            else => link,
        },
        .closed => switch (link) {
            .open => .{ .probing = .{ .failures = 0 } },
            .dialing => |dialing| .{ .probing = .{ .failures = dialing.failures +| 1 } },
            else => link,
        },
        .lost => switch (link) {
            .open, .polling => .{ .probing = .{ .failures = 0 } },
            .dialing => |dialing| .{ .probing = .{ .failures = dialing.failures +| 1 } },
            .idle, .probing, .backoff, .held, .store_failed => link,
        },
        .holds => .held,
        .store_retry_due => switch (link) {
            .store_failed => .{ .store_failed = .{} },
            else => link,
        },
        .backoff_due => switch (link) {
            .backoff => |retry| .{ .dialing = .{ .failures = retry.failures } },
            else => link,
        },
        .retry_line_due => switch (link) {
            .polling => .{ .dialing = .{ .failures = 0 } },
            else => link,
        },
        .released => switch (link) {
            .held => .{ .probing = .{ .failures = 0 } },
            else => link,
        },
        .read_failed => switch (link) {
            .polling => .{ .probing = .{ .failures = 0 } },
            else => link,
        },
        .read_answered => |answer| switch (link) {
            .probing => |probing| backoffFrom(now_ms, probing.failures),
            .store_failed => if (answer.moved)
                .{ .dialing = .{ .failures = 0 } }
            else
                .{ .store_failed = .{ .probe_at_ms = now_ms + store_retry_ms } },
            .polling => if (answer.lost) backoffFrom(now_ms, 0) else link,
            .idle, .dialing, .open, .backoff, .held => link,
        },
    };
}

pub const State = struct {
    link: Link = .idle,
    instance: ?[16]u8 = null,
    watched: [max_targets]?Watched = @splat(null),
    seen: host_restart.Seen = .up,
    allowance: host_restart.Allowance = .unspent,
    tickets: Ledger = .{},
    probe: ?Ticket = null,
};

pub fn update(state: *State, event: Event, now_ms: u64, active_read: ?Ticket, out: *Effects) void {
    switch (event) {
        .interest => |interest| reconcile(state, interest, now_ms),
        .frame => |arrived| if (admits(state, arrived.ticket)) onFrame(state, arrived.frame, now_ms, out),
        .dialed => |dialed| if (admits(state, dialed.ticket)) onDialed(state, dialed.outcome, now_ms, out),
        .closed => |ticket| if (admits(state, ticket)) move(state, .closed, now_ms, out),
        .lost => move(state, .lost, now_ms, out),
        .read_done => |ticket| if (admits(state, ticket)) readDone(state, ticket, now_ms),
        .read_failed => |ticket| if (admits(state, ticket)) readFailed(state, ticket, now_ms, out),
        .host_read => |read| if (admits(state, read.ticket)) onHostRead(state, read.seen, read.instance, read.start_available, now_ms, out),
        .refreshed => |instance| if (instanceChanged(state, instance)) {
            move(state, .lost, now_ms, out);
            onHostRead(state, .up, instance, false, now_ms, out);
        },
        .changed => |target| if (indexOf(state, target)) |index| state.watched[index].?.on(.changed, now_ms),
        .upgrade => |upgrade| switch (upgrade) {
            .holds => onHolds(state, now_ms, out),
            .released => move(state, .released, now_ms, out),
        },
        .tick => onTick(state, now_ms, out),
    }
    settle(state, now_ms, if (active_read) |ticket| ticket.slot else null, out);
}

pub fn deadline(state: *const State) ?u64 {
    const failed_due = if (reads(state)) retryDue(state) else null;
    return earliest(failed_due, switch (state.link) {
        .open => |open| open.last_frame_ms + line.ping_interval_ms + silence_grace_ms,
        .backoff => |retry| retry.until_ms,
        .polling => |polling| earliest(polling.retry_line_ms, polledDue(state)),
        .store_failed => |failed| failed.probe_at_ms,
        .idle, .dialing, .probing, .held => null,
    });
}

pub fn view(state: *const State) View {
    return switch (state.link) {
        .idle => .idle,
        .open => .live,
        .polling => .polling,
        .dialing, .held => .reconnecting,
        .probing, .backoff => if (std.meta.activeTag(state.seen) == .stopped) .host_lost else .reconnecting,
        .store_failed => .store_failed,
    };
}

pub fn admits(state: *const State, ticket: Ticket) bool {
    return state.tickets.admit(ticket, .read) == .apply;
}

pub fn refreshTicket(state: *State) Ticket {
    state.tickets.supersede(.refresh);
    return state.tickets.issue(.refresh);
}

pub fn takeHostRead(state: *State, ticket: Ticket) enum { stale, refresh, probe } {
    if (!admits(state, ticket)) return .stale;
    if (ticket.slot == .host_read) return .probe;
    std.debug.assert(ticket.slot == .refresh);
    state.tickets.supersede(.refresh);
    return .refresh;
}

pub fn reads(state: *const State) bool {
    return switch (state.link) {
        .open, .polling => true,
        else => false,
    };
}

fn settle(state: *State, now_ms: u64, occupied: ?Slot, out: *Effects) void {
    if (targetCount(state) == 0) {
        move(state, .no_targets, now_ms, out);
    } else if (std.meta.activeTag(state.link) == .idle) {
        move(state, .wanted, now_ms, out);
    }
    settleProbe(state, out);
    flushDirty(state, now_ms, occupied, out);
    if (std.meta.activeTag(state.link) == .open) {
        const want = watchOf(state);
        const sent = state.link.open.sent;
        if (sent == null or !watchEql(sent.?, want)) {
            move(state, .{ .watch_sent = want }, now_ms, out);
            out.push(.{ .send_watch = want });
        }
    }
}

fn wantsProbe(state: *const State) bool {
    if (targetCount(state) == 0) return false;
    return switch (state.link) {
        .probing => true,
        .polling => state.instance == null,
        .store_failed => |failed| failed.probe_at_ms == null,
        .idle, .dialing, .open, .backoff, .held => false,
    };
}

pub fn testProbe(state: *const State) ?Ticket {
    return state.probe;
}

fn settleProbe(state: *State, out: *Effects) void {
    const wanted = wantsProbe(state);
    if (wanted and state.probe == null) {
        const ticket = state.tickets.issue(.host_read);
        state.probe = ticket;
        out.push(.{ .read_host = ticket });
    } else if (!wanted and state.probe != null) {
        state.tickets.supersede(.host_read);
        state.probe = null;
    }
}

fn flushDirty(state: *State, now_ms: u64, occupied: ?Slot, out: *Effects) void {
    if (!reads(state)) return;
    const instance = state.instance orelse return;
    for (target_slots, 0..) |slot, index| {
        if (state.watched[index]) |*watched| {
            if (watched.phase != .dirty or slot == occupied) continue;
            watched.on(.sent, now_ms);
            const ticket = state.tickets.issue(slot);
            out.push(.{ .reread = .{ .target = watched.target, .ticket = ticket, .instance = instance } });
        }
    }
}

fn reconcile(state: *State, interest: Interest, now_ms: u64) void {
    var wanted: [max_targets]Target = undefined;
    var count: usize = 0;
    if (interest.list) {
        wanted[count] = .list;
        count += 1;
    }
    for (interest.chats.slice()) |id| {
        wanted[count] = .{ .chat = id };
        count += 1;
    }
    for (interest.commands.slice()) |id| {
        wanted[count] = .{ .command = id };
        count += 1;
    }
    const targets = wanted[0..count];
    for (target_slots, 0..) |slot, index| {
        if (state.watched[index]) |watched| {
            if (!containsTarget(targets, watched.target)) {
                state.watched[index] = null;
                state.tickets.supersede(slot);
            }
        }
    }
    for (targets) |target| {
        if (indexOf(state, target) != null) continue;
        state.watched[firstFree(state)] = Watched.new(target, now_ms);
    }
}

fn onFrame(state: *State, frame: line_wire.ServerFrame, now_ms: u64, out: *Effects) void {
    if (std.meta.activeTag(state.link) != .open) return;
    move(state, .frame, now_ms, out);
    switch (frame) {
        .hello => |hello| {
            state.seen = .up;
            if (instanceChanged(state, hello.instance)) {
                changedInstance(state, hello.instance, now_ms, out);
            } else {
                if (state.instance == null) state.tickets.supersede(.refresh);
                state.instance = hello.instance;
            }
        },
        .changed => |session| {
            for (&state.watched) |*slot| {
                if (slot.*) |*watched| {
                    if (targetNames(watched.target, session)) watched.on(.changed, now_ms);
                }
            }
        },
        .resync => eachWatched(state, .changed, now_ms),
        .failed => |why| switch (why) {
            .store_failed => move(state, .frame_store_failed, now_ms, out),
            .host_stopping => move(state, .frame_host_stopping, now_ms, out),
        },
        .ping => {},
    }
}

fn onDialed(state: *State, outcome: DialOutcome, now_ms: u64, out: *Effects) void {
    if (std.meta.activeTag(state.link) != .dialing) return;
    const event: LinkEvent = switch (outcome) {
        .open => .dialed_open,
        .refused => |why| switch (why) {
            .capacity => .dialed_capacity,
            .no_line_route => .dialed_no_route,
            .instance_changed => .dialed_instance_changed,
            .other => .dialed_other,
        },
        .unreachable_host => .dialed_unreachable,
    };
    move(state, event, now_ms, out);
}

fn onHolds(state: *State, now_ms: u64, out: *Effects) void {
    state.seen = .held;
    move(state, .holds, now_ms, out);
}

fn onTick(state: *State, now_ms: u64, out: *Effects) void {
    if (reads(state)) {
        for (&state.watched) |*slot| {
            if (slot.*) |*watched| watched.on(.retry_due, now_ms);
        }
    }
    switch (state.link) {
        .store_failed => |failed| {
            if (failed.probe_at_ms != null and now_ms >= failed.probe_at_ms.?) move(state, .store_retry_due, now_ms, out);
        },
        .open => |open| {
            if (now_ms >= open.last_frame_ms + line.ping_interval_ms + silence_grace_ms) move(state, .silenced, now_ms, out);
        },
        .backoff => |retry| {
            if (now_ms >= retry.until_ms) move(state, .backoff_due, now_ms, out);
        },
        .polling => |polling| {
            for (&state.watched) |*slot| {
                if (slot.*) |*watched| watched.on(.poll_tick, now_ms);
            }
            if (polling.retry_line_ms) |at| {
                if (now_ms >= at) move(state, .retry_line_due, now_ms, out);
            }
        },
        else => {},
    }
}

fn onHostRead(state: *State, seen: host_restart.Seen, observed: ?[16]u8, start_available: bool, now_ms: u64, out: *Effects) void {
    state.tickets.supersede(.host_read);
    state.probe = null;
    const decision = host_restart.decide(.{
        .previous = state.seen,
        .next = seen,
        .allowance = state.allowance,
        .upgrade_holds = std.meta.activeTag(state.link) == .held,
        .start_available = start_available,
    });
    state.seen = seen;
    state.allowance = decision.allowance;
    if (decision.start) out.push(.start_host);
    var moved = false;
    if (observed) |instance| {
        moved = instanceChanged(state, instance);
        if (moved) {
            changedInstance(state, instance, now_ms, out);
        } else {
            state.instance = instance;
        }
    }
    move(state, .{ .read_answered = .{
        .lost = std.meta.activeTag(seen) != .up or observed == null,
        .moved = moved,
    } }, now_ms, out);
}

fn readDone(state: *State, ticket: Ticket, now_ms: u64) void {
    const index = targetIndex(ticket.slot) orelse return;
    if (state.watched[index]) |*watched| watched.on(.read_done, now_ms);
}

fn readFailed(state: *State, ticket: Ticket, now_ms: u64, out: *Effects) void {
    const index = targetIndex(ticket.slot) orelse return;
    if (state.watched[index]) |*watched| watched.on(.read_failed, now_ms);
    move(state, .read_failed, now_ms, out);
}

fn changedInstance(state: *State, instance: [16]u8, now_ms: u64, out: *Effects) void {
    state.instance = instance;
    state.tickets.supersede(.refresh);
    for (target_slots) |slot| state.tickets.supersede(slot);
    eachWatched(state, .reset, now_ms);
    move(state, .watch_reset, now_ms, out);
}

fn instanceChanged(state: *const State, instance: [16]u8) bool {
    const known = state.instance orelse return false;
    return !std.mem.eql(u8, &known, &instance);
}

fn dropLine(state: *State, out: *Effects, close: bool) void {
    const ticket = state.tickets.issue(.line);
    state.tickets.supersede(.line);
    if (close) out.push(.{ .close_line = ticket });
}

fn dialLine(state: *State, retry: bool, out: *Effects) void {
    state.tickets.supersede(.line);
    const ticket = state.tickets.issue(.line);
    out.push(.{ .dial = .{ .ticket = ticket, .instance = state.instance, .retry = retry } });
}

fn move(state: *State, event: LinkEvent, now_ms: u64, out: *Effects) void {
    const before = state.link;
    switch (lineExit(before, event)) {
        .keep => {},
        .close_line => dropLine(state, out, true),
        .line_gone => dropLine(state, out, false),
    }
    const after = linkAfter(before, event, now_ms);
    state.link = after;
    if (std.meta.activeTag(before) != std.meta.activeTag(after)) enter(state, before, now_ms, out);
}

fn enter(state: *State, before: Link, now_ms: u64, out: *Effects) void {
    switch (state.link) {
        .dialing => dialLine(state, before != .idle, out),
        .open => eachWatched(state, .changed, now_ms),
        .polling => eachWatched(state, .entered_polling, now_ms),
        .idle, .probing, .backoff, .held, .store_failed => {},
    }
}

fn eachWatched(state: *State, event: TargetEvent, now_ms: u64) void {
    for (&state.watched) |*slot| {
        if (slot.*) |*watched| watched.on(event, now_ms);
    }
}

fn targetNames(target: Target, session: line_wire.Id) bool {
    return switch (target) {
        .list => true,
        .chat, .command => |id| std.mem.eql(u8, &id, &session),
    };
}

fn watchOf(state: *const State) Watch {
    var ids: SessionIds = .{};
    for (state.watched) |slot| {
        const watched = slot orelse continue;
        switch (watched.target) {
            .list => return .all,
            .chat, .command => |id| {
                if (!containsId(ids.slice(), id)) ids.add(id);
            },
        }
    }
    sortIds(ids.items[0..ids.len]);
    return .{ .sessions = ids };
}

fn watchEql(a: Watch, b: Watch) bool {
    return switch (a) {
        .all => switch (b) {
            .all => true,
            .sessions => false,
        },
        .sessions => |ids| switch (b) {
            .all => false,
            .sessions => |other| std.mem.eql(u8, std.mem.sliceAsBytes(ids.slice()), std.mem.sliceAsBytes(other.slice())),
        },
    };
}

fn sortIds(ids: []line_wire.Id) void {
    for (1..ids.len) |i| {
        var j = i;
        while (j > 0 and std.mem.order(u8, &ids[j - 1], &ids[j]) == .gt) : (j -= 1) {
            std.mem.swap(line_wire.Id, &ids[j - 1], &ids[j]);
        }
    }
}

fn containsId(ids: []const line_wire.Id, id: line_wire.Id) bool {
    for (ids) |other| {
        if (std.mem.eql(u8, &other, &id)) return true;
    }
    return false;
}

fn containsTarget(targets: []const Target, target: Target) bool {
    for (targets) |other| {
        if (std.meta.eql(other, target)) return true;
    }
    return false;
}

fn indexOf(state: *const State, target: Target) ?usize {
    for (state.watched, 0..) |slot, index| {
        if (slot) |watched| {
            if (std.meta.eql(watched.target, target)) return index;
        }
    }
    return null;
}

fn firstFree(state: *const State) usize {
    for (state.watched, 0..) |slot, index| {
        if (slot == null) return index;
    }
    unreachable;
}

fn targetIndex(slot: Slot) ?usize {
    for (target_slots, 0..) |candidate, index| {
        if (candidate == slot) return index;
    }
    return null;
}

fn targetCount(state: *const State) usize {
    var count: usize = 0;
    for (state.watched) |slot| {
        if (slot != null) count += 1;
    }
    return count;
}

fn retryDue(state: *const State) ?u64 {
    var due: ?u64 = null;
    for (state.watched) |slot| {
        if (slot) |watched| {
            if (watched.phase == .failed) due = earliest(due, watched.retry_ms);
        }
    }
    return due;
}

fn polledDue(state: *const State) ?u64 {
    var due: ?u64 = null;
    for (state.watched) |slot| {
        if (slot) |watched| due = earliest(due, watched.poll_due_ms);
    }
    return due;
}

fn earliest(a: ?u64, b: ?u64) ?u64 {
    const x = a orelse return b;
    const y = b orelse return x;
    return @min(x, y);
}

fn pollIntervalMs(target: Target, polls: u8) u64 {
    return switch (target) {
        .list => list_poll_ms,
        .chat => chat_poll_ms,
        .command => request_wait.pollDelayMs(polls),
    };
}

fn redialDelayMs(failures: u8) u64 {
    return @min(redial_max_ms, @as(u64, redial_min_ms) << @min(failures, 4));
}

const alpha: line_wire.Id = "aaaaaa".*;
const beta: line_wire.Id = "bbbbbb".*;
const instance_a: [16]u8 = @splat('a');
const instance_b: [16]u8 = @splat('b');

fn step(state: *State, event: Event, now_ms: u64) Effects {
    var out: Effects = .{};
    update(state, event, now_ms, null, &out);
    return out;
}

fn countOf(effects: Effects, comptime tag: std.meta.Tag(Effect)) usize {
    var n: usize = 0;
    for (effects.slice()) |effect| {
        if (std.meta.activeTag(effect) == tag) n += 1;
    }
    return n;
}

fn dialTicket(effects: Effects) ?Ticket {
    for (effects.slice()) |effect| {
        if (effect == .dial) return effect.dial.ticket;
    }
    return null;
}

fn readHostTicket(effects: Effects) ?Ticket {
    for (effects.slice()) |effect| {
        if (effect == .read_host) return effect.read_host;
    }
    return null;
}

fn rereadTicket(effects: Effects) ?Ticket {
    for (effects.slice()) |effect| {
        if (effect == .reread) return effect.reread.ticket;
    }
    return null;
}

fn answerAll(state: *State, effects: Effects, now_ms: u64) void {
    for (effects.slice()) |effect| {
        if (effect == .reread) {
            _ = step(state, .{ .read_done = effect.reread.ticket }, now_ms);
        }
    }
}

fn chatInterest(id: line_wire.Id) Interest {
    var interest: Interest = .{};
    interest.chats.add(id);
    return interest;
}

fn expectInvariants(state: *const State, effects: Effects) !void {
    if (state.watched[0]) |watched| {
        if (watched.phase == .dirty) try std.testing.expect(!reads(state) or state.instance == null);
        if (watched.phase == .failed and reads(state)) {
            try std.testing.expect((deadline(state) orelse return error.TestUnexpectedResult) <= watched.retry_ms);
        }
    }
    var rereads: usize = 0;
    for (effects.slice()) |effect| {
        if (effect != .reread) continue;
        rereads += 1;
        try std.testing.expect(state.tickets.admit(effect.reread.ticket, .read) == .apply);
        try std.testing.expectEqualSlices(u8, &(state.instance orelse return error.TestUnexpectedResult), &effect.reread.instance);
        const watched = state.watched[0] orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(Phase.reading, watched.phase);
    }
    try std.testing.expect(rereads <= 1);
    const waits_on_answer = switch (state.link) {
        .dialing, .probing => true,
        .store_failed => |failed| failed.probe_at_ms == null,
        .idle, .held, .open, .backoff, .polling => false,
    };
    const settled = switch (state.link) {
        .idle, .held => true,
        else => false,
    };
    try std.testing.expect(settled or waits_on_answer or deadline(state) != null);
}

test "every event over every link and target phase keeps the invariants" {
    const links = [_]Link{
        .idle,
        .{ .dialing = .{ .failures = 0 } },
        .{ .open = .{ .last_frame_ms = 0 } },
        .{ .probing = .{ .failures = 0 } },
        .{ .backoff = .{ .until_ms = 5, .failures = 0 } },
        .{ .polling = .{ .retry_line_ms = null } },
        .{ .polling = .{ .retry_line_ms = 3 } },
        .held,
        .{ .store_failed = .{} },
        .{ .store_failed = .{ .probe_at_ms = 5 } },
    };
    for (links) |link| for (std.enums.values(Phase)) |phase| for ([_]u64{ 0, 40_000 }) |now_ms| {
        var base: State = .{ .link = link };
        base.watched[0] = .{ .target = .list, .phase = phase };
        const line_ticket = base.tickets.issue(.line);
        const stale_line: Ticket = .{ .slot = .line, .epoch = line_ticket.epoch +% 1 };
        const target = base.tickets.issue(.target0);
        const stale_target: Ticket = .{ .slot = .target0, .epoch = target.epoch +% 1 };
        const host = base.tickets.issue(.host_read);
        const events = [_]Event{
            .{ .interest = .{ .list = true } },
            .{ .interest = chatInterest(alpha) },
            .{ .interest = .{} },
            .{ .frame = .{ .ticket = line_ticket, .frame = .{ .hello = .{ .line = 1, .instance = instance_a } } } },
            .{ .frame = .{ .ticket = line_ticket, .frame = .{ .changed = alpha } } },
            .{ .frame = .{ .ticket = line_ticket, .frame = .resync } },
            .{ .frame = .{ .ticket = line_ticket, .frame = .{ .failed = .store_failed } } },
            .{ .frame = .{ .ticket = line_ticket, .frame = .{ .failed = .host_stopping } } },
            .{ .frame = .{ .ticket = line_ticket, .frame = .ping } },
            .{ .frame = .{ .ticket = stale_line, .frame = .ping } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .{ .refused = .capacity } } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .{ .refused = .no_line_route } } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .{ .refused = .instance_changed } } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .{ .refused = .other } } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .unreachable_host } },
            .{ .dialed = .{ .ticket = stale_line, .outcome = .open } },
            .{ .closed = line_ticket },
            .{ .closed = stale_line },
            .lost,
            .{ .read_done = target },
            .{ .read_done = stale_target },
            .{ .read_failed = target },
            .{ .read_failed = stale_target },
            .{ .host_read = .{ .ticket = host, .seen = .{ .stopped = .unasked }, .instance = instance_b, .start_available = true } },
            .{ .host_read = .{ .ticket = host, .seen = .held, .instance = null, .start_available = false } },
            .{ .host_read = .{ .ticket = host, .seen = .{ .stopped = .asked }, .instance = instance_a, .start_available = true } },
            .{ .refreshed = instance_b },
            .{ .upgrade = .holds },
            .{ .upgrade = .released },
            .tick,
        };
        for (events) |event| {
            var state = base;
            const effects = step(&state, event, now_ms);
            try expectInvariants(&state, effects);
        }
    };
}

test "with the Host's start unavailable, no event sequence starts it" {
    const links = [_]Link{
        .idle,
        .{ .dialing = .{ .failures = 0 } },
        .{ .probing = .{ .failures = 0 } },
        .{ .polling = .{ .retry_line_ms = null } },
        .held,
        .{ .store_failed = .{} },
    };
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    for (links) |link| for (std.enums.values(Phase)) |phase| for ([_]u64{ 0, 40_000 }) |now_ms| {
        var base: State = .{ .link = link, .instance = instance_a };
        base.watched[0] = .{ .target = .list, .phase = phase };
        const line_ticket = base.tickets.issue(.line);
        const target = base.tickets.issue(.target0);
        const earlier = base.tickets.issue(.host_read);
        const prefixes = [_]Event{
            .{ .interest = .{ .list = true } },
            .{ .interest = .{} },
            .{ .frame = .{ .ticket = line_ticket, .frame = .{ .hello = .{ .line = 1, .instance = instance_a } } } },
            .{ .frame = .{ .ticket = line_ticket, .frame = .resync } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .{ .refused = .capacity } } },
            .{ .dialed = .{ .ticket = line_ticket, .outcome = .unreachable_host } },
            .{ .closed = line_ticket },
            .lost,
            .{ .read_done = target },
            .{ .read_failed = target },
            .{ .host_read = .{ .ticket = earlier, .seen = stopped, .instance = null, .start_available = false } },
            .{ .upgrade = .holds },
            .{ .upgrade = .released },
            .tick,
        };
        for (prefixes) |prefix| {
            var state = base;
            const before = step(&state, prefix, now_ms);
            try std.testing.expectEqual(@as(usize, 0), countOf(before, .start_host));
            const host = state.tickets.issue(.host_read);
            const read = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = false } }, now_ms);
            try std.testing.expectEqual(@as(usize, 0), countOf(read, .start_host));
        }
    };
}

test "a changed during a read owes exactly one more read, and the read in flight stays admitted" {
    var state: State = .{ .instance = instance_a };
    const line_ticket = dialTicket(step(&state, .{ .interest = .{ .list = true } }, 0)) orelse return error.TestUnexpectedResult;
    const opened = step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } }, 0);
    const first = rereadTicket(opened) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), countOf(opened, .send_watch));

    const during = step(&state, .{ .frame = .{ .ticket = line_ticket, .frame = .{ .changed = alpha } } }, 1);
    try std.testing.expectEqual(@as(usize, 0), countOf(during, .reread));
    try std.testing.expect(state.tickets.admit(first, .read) == .apply);

    const second = rereadTicket(step(&state, .{ .read_done = first }, 2)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(state.tickets.admit(second, .read) == .apply);
    try std.testing.expectEqual(@as(usize, 0), countOf(step(&state, .{ .read_done = second }, 3), .reread));
}

test "an instance change drops every outstanding read and rereads the open chat once" {
    var state: State = .{ .instance = instance_a };
    const line_ticket = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
    const opened = step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } }, 0);
    const old = rereadTicket(opened) orelse return error.TestUnexpectedResult;
    _ = step(&state, .{ .frame = .{ .ticket = line_ticket, .frame = .{ .hello = .{ .line = 1, .instance = instance_a } } } }, 0);

    const moved = step(&state, .{ .frame = .{ .ticket = line_ticket, .frame = .{ .hello = .{ .line = 2, .instance = instance_b } } } }, 1);
    try std.testing.expectEqual(@as(usize, 1), countOf(moved, .reread));
    try std.testing.expectEqual(@as(usize, 1), countOf(moved, .send_watch));
    try std.testing.expect(state.tickets.admit(old, .read) == .drop);
    const fresh = rereadTicket(moved) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), countOf(step(&state, .{ .read_done = old }, 2), .reread));
    try std.testing.expect(state.tickets.admit(fresh, .read) == .apply);
}

test "Host refreshes yield to a newer hello and obsolete probes cannot spend a restart" {
    var state: State = .{ .instance = instance_a };
    const line_ticket = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)).?;
    _ = step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } }, 0);
    const old = refreshTicket(&state);
    _ = step(&state, .{ .frame = .{ .ticket = line_ticket, .frame = .{ .hello = .{ .line = 2, .instance = instance_b } } } }, 1);
    try std.testing.expect(takeHostRead(&state, old) == .stale);
    const current = refreshTicket(&state);
    try std.testing.expect(takeHostRead(&state, current) == .refresh);
    try std.testing.expect(takeHostRead(&state, current) == .stale);
    const probe = readHostTicket(step(&state, .lost, 2)).?;
    try std.testing.expect(takeHostRead(&state, probe) == .probe);
    _ = step(&state, .{ .refreshed = instance_a }, 3);
    try std.testing.expect(takeHostRead(&state, probe) == .stale);
    const stopped = step(&state, .{ .host_read = .{ .ticket = probe, .seen = .{ .stopped = .unasked }, .instance = instance_b, .start_available = true } }, 4);
    try std.testing.expectEqual(0, stopped.slice().len);
    try std.testing.expectEqual(host_restart.Allowance.unspent, state.allowance);
    try std.testing.expectEqual(instance_a, state.instance.?);
}

test "a periodic Host replacement closes the old line and ignores a late hello" {
    var state: State = .{ .instance = instance_a, .allowance = .spent };
    const line_ticket = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)).?;
    const old = rereadTicket(step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } }, 0)).?;
    const moved = step(&state, .{ .refreshed = instance_b }, 1);
    try std.testing.expectEqual(1, moved.slice().len);
    try std.testing.expectEqual(1, countOf(moved, .close_line));
    try std.testing.expect(!admits(&state, old));
    const late = step(&state, .{ .frame = .{ .ticket = line_ticket, .frame = .{ .hello = .{ .line = 1, .instance = instance_a } } } }, 2);
    try std.testing.expectEqual(0, late.slice().len);
    try std.testing.expectEqual(instance_b, state.instance.?);
    try std.testing.expectEqual(host_restart.Allowance.spent, state.allowance);
    const retry = step(&state, .tick, deadline(&state).?);
    try std.testing.expectEqual(1, retry.slice().len);
    try std.testing.expectEqual(instance_b, retry.slice()[0].dial.instance.?);
}

test "a removed target's answer is dropped, and the slot's next reader is judged by its own epoch" {
    var state: State = .{ .instance = instance_a };
    const line_ticket = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
    const answer = rereadTicket(step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } }, 0)) orelse return error.TestUnexpectedResult;

    const left = step(&state, .{ .interest = .{} }, 1);
    try std.testing.expectEqual(@as(usize, 1), countOf(left, .close_line));
    try std.testing.expectEqual(View.idle, view(&state));
    try std.testing.expect(state.tickets.admit(answer, .read) == .drop);

    const other_line = dialTicket(step(&state, .{ .interest = chatInterest(beta) }, 2)) orelse return error.TestUnexpectedResult;
    const next = rereadTicket(step(&state, .{ .dialed = .{ .ticket = other_line, .outcome = .open } }, 2)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(state.tickets.admit(answer, .read) == .drop);
    try std.testing.expect(state.tickets.admit(next, .read) == .apply);
}

test "polling reads each target at its own interval: list 1 s, chat 250 ms, command 250 ms doubling to 2 s" {
    try std.testing.expectEqual(@as(u64, 1_000), pollIntervalMs(.list, 0));
    try std.testing.expectEqual(@as(u64, 250), pollIntervalMs(.{ .chat = alpha }, 7));
    const command: Target = .{ .command = alpha };
    try std.testing.expectEqual(@as(u64, 250), pollIntervalMs(command, 0));
    try std.testing.expectEqual(@as(u64, 500), pollIntervalMs(command, 1));
    try std.testing.expectEqual(@as(u64, 1_000), pollIntervalMs(command, 2));
    try std.testing.expectEqual(@as(u64, 2_000), pollIntervalMs(command, 3));
    try std.testing.expectEqual(@as(u64, 2_000), pollIntervalMs(command, 200));

    var state: State = .{ .instance = instance_a };
    var interest: Interest = .{ .list = true };
    interest.chats.add(alpha);
    interest.commands.add(beta);
    const line_ticket = dialTicket(step(&state, .{ .interest = interest }, 0)) orelse return error.TestUnexpectedResult;
    const refused = step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .{ .refused = .capacity } } }, 0);
    try std.testing.expectEqual(@as(usize, 3), countOf(refused, .reread));
    answerAll(&state, refused, 0);
    try std.testing.expectEqual(@as(?u64, 250), deadline(&state));

    const at_250 = step(&state, .tick, 250);
    try std.testing.expectEqual(@as(usize, 2), countOf(at_250, .reread));
    answerAll(&state, at_250, 250);
    try std.testing.expectEqual(@as(?u64, 500), deadline(&state));

    const at_500 = step(&state, .tick, 500);
    try std.testing.expectEqual(@as(usize, 1), countOf(at_500, .reread));
    answerAll(&state, at_500, 500);
    try std.testing.expectEqual(@as(?u64, 750), deadline(&state));

    const at_750 = step(&state, .tick, 750);
    try std.testing.expectEqual(@as(usize, 2), countOf(at_750, .reread));
    answerAll(&state, at_750, 750);
    try std.testing.expectEqual(@as(?u64, 1_000), deadline(&state));
}

test "the ping timeout fires once: silence past the ping and its grace closes the line and probes the Host" {
    var state: State = .{};
    const line_ticket = dialTicket(step(&state, .{ .interest = .{ .list = true } }, 0)) orelse return error.TestUnexpectedResult;
    _ = step(&state, .{ .dialed = .{ .ticket = line_ticket, .outcome = .open } }, 0);
    try std.testing.expectEqual(@as(?u64, line.ping_interval_ms + silence_grace_ms), deadline(&state));

    _ = step(&state, .{ .frame = .{ .ticket = line_ticket, .frame = .ping } }, 20_000);
    try std.testing.expectEqual(@as(?u64, 20_000 + line.ping_interval_ms + silence_grace_ms), deadline(&state));
    try std.testing.expectEqual(@as(usize, 0), step(&state, .tick, 49_999).len);

    const fired = step(&state, .tick, 50_000);
    try std.testing.expectEqual(@as(usize, 1), countOf(fired, .close_line));
    try std.testing.expectEqual(@as(usize, 1), countOf(fired, .read_host));
    try std.testing.expectEqual(@as(?u64, null), deadline(&state));
    try std.testing.expectEqual(@as(usize, 0), step(&state, .tick, 50_000).len);
    try std.testing.expect(state.tickets.admit(line_ticket, .read) == .drop);
}

test "an unavailable Host backs off without starting, then watches and rereads the list" {
    var state: State = .{ .instance = instance_a };
    const first = dialTicket(step(&state, .{ .interest = .{ .list = true } }, 0)) orelse return error.TestUnexpectedResult;
    answerAll(&state, step(&state, .{ .dialed = .{ .ticket = first, .outcome = .open } }, 0), 0);
    var host = readHostTicket(step(&state, .{ .closed = first }, 0)) orelse return error.TestUnexpectedResult;
    var now: u64 = 0;
    for ([_]u64{ 250, 500, 1_000, 2_000, 4_000, 4_000 }) |delay| {
        const busy = step(&state, .{ .host_read = .{ .ticket = host, .seen = .held, .instance = null, .start_available = true } }, now);
        try std.testing.expectEqual(@as(usize, 0), busy.len);
        now += delay;
        try std.testing.expectEqual(@as(?u64, now), deadline(&state));
        try std.testing.expectEqual(@as(usize, 0), step(&state, .tick, now - 1).len);
        const retry = step(&state, .tick, now);
        try std.testing.expectEqual(@as(usize, 1), retry.len);
        const dial = dialTicket(retry) orelse return error.TestUnexpectedResult;
        const failed = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .unreachable_host } }, now);
        host = readHostTicket(failed) orelse return error.TestUnexpectedResult;
    }
    const ready = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_b, .start_available = true } }, now);
    try std.testing.expectEqual(@as(usize, 0), ready.len);
    now = deadline(&state) orelse return error.TestUnexpectedResult;
    const dial = dialTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;
    const opened = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .open } }, now);
    try std.testing.expectEqual(@as(usize, 1), countOf(opened, .send_watch));
    for (opened.slice()) |effect| if (effect == .send_watch) try std.testing.expect(effect.send_watch == .all);
    try std.testing.expectEqual(@as(?[16]u8, instance_b), rereadInstance(opened));
    answerAll(&state, opened, now);
    const changed = step(&state, .{ .frame = .{ .ticket = dial, .frame = .{ .changed = alpha } } }, now);
    try std.testing.expectEqual(@as(usize, 1), countOf(changed, .reread));
}

test "a probe that finds the Host stopped starts it once, then redials after the backoff" {
    var state: State = .{ .link = .{ .probing = .{ .failures = 0 } }, .instance = instance_a };
    state.watched[0] = .{ .target = .list, .phase = .clean };
    const host = state.tickets.issue(.host_read);
    const stopped: host_restart.Seen = .{ .stopped = .unasked };

    const first = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = instance_a, .start_available = true } }, 0);
    try std.testing.expectEqual(@as(usize, 1), countOf(first, .start_host));
    try std.testing.expectEqual(View.host_lost, view(&state));
    try std.testing.expectEqual(@as(?u64, redial_min_ms), deadline(&state));
    try std.testing.expectEqual(@as(usize, 1), countOf(step(&state, .tick, redial_min_ms), .dial));

    _ = step(&state, .{ .upgrade = .holds }, 300);
    try std.testing.expectEqual(View.reconnecting, view(&state));
    const released = step(&state, .{ .upgrade = .released }, 301);
    const again = readHostTicket(released) orelse return error.TestUnexpectedResult;
    const second = step(&state, .{ .host_read = .{ .ticket = again, .seen = stopped, .instance = instance_a, .start_available = true } }, 302);
    try std.testing.expectEqual(@as(usize, 0), countOf(second, .start_host));
}

test "Line dial distinguishes first interest from capacity and backoff retries" {
    for ([_]Refusal{ .capacity, .other }) |why| {
        var state: State = .{};
        const first = step(&state, .{ .interest = chatInterest(alpha) }, 0);
        const ticket = dialTicket(first) orelse return error.TestUnexpectedResult;
        for (first.slice()) |effect| if (effect == .dial) try std.testing.expect(!effect.dial.retry);
        _ = step(&state, .{ .dialed = .{ .ticket = ticket, .outcome = .{ .refused = why } } }, 0);
        const next = step(&state, .tick, capacity_retry_ms);
        try std.testing.expectEqual(@as(usize, 1), countOf(next, .dial));
        for (next.slice()) |effect| if (effect == .dial) try std.testing.expect(effect.dial.retry);
    }
}

test "every way a line fails to come up probes the Host, so a crash starts it once whichever path saw it" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    const Failure = enum { unreachable_first, unreachable_retry, closed_while_dialing };
    for (std.enums.values(Failure)) |failure| {
        var state: State = .{};
        var now: u64 = 0;
        var dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, now)) orelse return error.TestUnexpectedResult;
        if (failure == .unreachable_retry) {
            const refused = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .{ .refused = .other } } }, now);
            try std.testing.expectEqual(@as(usize, 0), countOf(refused, .read_host));
            now = deadline(&state) orelse return error.TestUnexpectedResult;
            dial = dialTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;
        }
        const lost = switch (failure) {
            .unreachable_first, .unreachable_retry => step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .unreachable_host } }, now),
            .closed_while_dialing => step(&state, .{ .closed = dial }, now),
        };
        const host = readHostTicket(lost) orelse return error.TestUnexpectedResult;
        const first = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, now);
        try std.testing.expectEqual(@as(usize, 1), countOf(first, .start_host));

        now = deadline(&state) orelse return error.TestUnexpectedResult;
        dial = dialTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;
        const again = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .unreachable_host } }, now);
        const second_host = readHostTicket(again) orelse return error.TestUnexpectedResult;
        const second = step(&state, .{ .host_read = .{ .ticket = second_host, .seen = stopped, .instance = null, .start_available = true } }, now);
        try std.testing.expectEqual(@as(usize, 0), countOf(second, .start_host));
    }
}

test "a probe's answer starts the Host only while something is still watched, and an unwatched answer keeps the allowance" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    const Then = enum { removed, retained, replaced };
    for (std.enums.values(Then)) |then| {
        var state: State = .{};
        const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
        const host = readHostTicket(step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .unreachable_host } }, 0)) orelse return error.TestUnexpectedResult;
        switch (then) {
            .removed => _ = step(&state, .{ .interest = .{} }, 1),
            .retained => _ = step(&state, .{ .interest = chatInterest(alpha) }, 1),
            .replaced => _ = step(&state, .{ .interest = chatInterest(beta) }, 1),
        }
        const answered = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, 2);
        const watched = then != .removed;
        try std.testing.expectEqual(@as(usize, if (watched) 1 else 0), countOf(answered, .start_host));
        try std.testing.expectEqual(if (watched) host_restart.Allowance.spent else host_restart.Allowance.unspent, state.allowance);
    }
}

test "after a Store failure, removing all interest stops every probe and start, before or after the probe answers" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    const Removed = enum { before_answer, after_answer };
    for (std.enums.values(Removed)) |removed| {
        var state: State = .{ .instance = instance_a };
        const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
        _ = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .open } }, 0);
        const host = readHostTicket(step(&state, .{ .frame = .{ .ticket = dial, .frame = .{ .failed = .store_failed } } }, 1)) orelse return error.TestUnexpectedResult;
        if (removed == .after_answer) {
            _ = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_a, .start_available = true } }, 2);
            try std.testing.expect(deadline(&state) != null);
        }
        _ = step(&state, .{ .interest = .{} }, 3);
        try std.testing.expectEqual(View.idle, view(&state));
        try std.testing.expectEqual(@as(?u64, null), deadline(&state));
        const answered = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, 4);
        try std.testing.expectEqual(@as(usize, 0), answered.len);
        try std.testing.expectEqual(@as(usize, 0), step(&state, .tick, 4 + store_retry_ms).len);
        try std.testing.expectEqual(host_restart.Allowance.unspent, state.allowance);
    }
}

test "Upgrade custody retires an outstanding probe, and after release a crash still starts the Host once" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    const Answer = enum { before_custody, during_custody, after_release };
    for (std.enums.values(Answer)) |answer| {
        var state: State = .{};
        const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
        var host = readHostTicket(step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .unreachable_host } }, 0)) orelse return error.TestUnexpectedResult;
        if (answer == .before_custody) {
            const started = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, 1);
            try std.testing.expectEqual(@as(usize, 1), countOf(started, .start_host));
            continue;
        }
        _ = step(&state, .{ .upgrade = .holds }, 1);
        const during = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, 2);
        try std.testing.expectEqual(@as(usize, 0), countOf(during, .start_host));
        try std.testing.expectEqual(host_restart.Allowance.unspent, state.allowance);
        try std.testing.expectEqual(@as(?u64, null), deadline(&state));
        try std.testing.expectEqual(@as(usize, 0), step(&state, .tick, 10_000).len);
        if (answer == .during_custody) continue;
        host = readHostTicket(step(&state, .{ .upgrade = .released }, 10_001)) orelse return error.TestUnexpectedResult;
        const after = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, 10_002);
        try std.testing.expectEqual(@as(usize, 1), countOf(after, .start_host));
        try std.testing.expectEqual(host_restart.Allowance.spent, state.allowance);
    }
}

test "a read that keeps failing on an open line retries after a doubling backoff, and a change does not hurry it" {
    var state: State = .{ .instance = instance_a };
    const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
    var read = rereadTicket(step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .open } }, 0)) orelse return error.TestUnexpectedResult;
    var now: u64 = 0;
    for ([_]u64{ 250, 500, 1_000, 2_000, 4_000, 4_000 }) |delay| {
        const failed = step(&state, .{ .read_failed = read }, now);
        try std.testing.expectEqual(@as(usize, 0), countOf(failed, .reread));
        try std.testing.expectEqual(@as(?u64, now + delay), deadline(&state));
        const changed = step(&state, .{ .frame = .{ .ticket = dial, .frame = .{ .changed = alpha } } }, now);
        try std.testing.expectEqual(@as(usize, 0), countOf(changed, .reread));
        try std.testing.expectEqual(@as(usize, 0), countOf(step(&state, .{ .frame = .{ .ticket = dial, .frame = .resync } }, now), .reread));
        try std.testing.expectEqual(@as(usize, 0), countOf(step(&state, .tick, now + delay - 1), .reread));
        now += delay;
        read = rereadTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;
    }
    _ = step(&state, .{ .read_done = read }, now);
    const reset = rereadTicket(step(&state, .{ .frame = .{ .ticket = dial, .frame = .{ .changed = alpha } } }, now)) orelse return error.TestUnexpectedResult;
    _ = step(&state, .{ .read_failed = reset }, now);
    try std.testing.expectEqual(@as(?u64, now + redial_min_ms), deadline(&state));
}

fn rereadInstance(effects: Effects) ?[16]u8 {
    for (effects.slice()) |effect| {
        if (effect == .reread) return effect.reread.instance;
    }
    return null;
}

test "no read is sent before the instance is known, and each read is bound to the instance that will answer it" {
    const Start = enum { capacity, no_line_route, open };
    for (std.enums.values(Start)) |start| {
        var state: State = .{};
        var interest: Interest = .{ .list = true };
        interest.chats.add(alpha);
        const dial = dialTicket(step(&state, .{ .interest = interest }, 0)) orelse return error.TestUnexpectedResult;
        const outcome: DialOutcome = switch (start) {
            .capacity => .{ .refused = .capacity },
            .no_line_route => .{ .refused = .no_line_route },
            .open => .open,
        };
        const first = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = outcome } }, 0);
        try std.testing.expectEqual(@as(usize, 0), countOf(first, .reread));
        const learned = switch (start) {
            .open => blk: {
                try std.testing.expectEqual(@as(usize, 0), countOf(first, .read_host));
                break :blk step(&state, .{ .frame = .{ .ticket = dial, .frame = .{ .hello = .{ .line = 1, .instance = instance_a } } } }, 1);
            },
            .capacity, .no_line_route => blk: {
                const host = readHostTicket(first) orelse return error.TestUnexpectedResult;
                break :blk step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_a, .start_available = true } }, 1);
            },
        };
        try std.testing.expectEqual(@as(usize, 2), countOf(learned, .reread));
        for (learned.slice()) |effect| {
            if (effect == .reread) try std.testing.expectEqualSlices(u8, &instance_a, &effect.reread.instance);
        }
        if (start == .open) continue;

        var rereads: [2]Ticket = undefined;
        var n: usize = 0;
        for (learned.slice()) |effect| {
            if (effect == .reread) {
                rereads[n] = effect.reread.ticket;
                n += 1;
            }
        }
        const host = readHostTicket(step(&state, .{ .read_failed = rereads[0] }, 2)) orelse return error.TestUnexpectedResult;
        _ = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_b, .start_available = true } }, 3);
        try std.testing.expect(!admits(&state, rereads[1]));
        const redial = deadline(&state) orelse return error.TestUnexpectedResult;
        const again = dialTicket(step(&state, .tick, redial)) orelse return error.TestUnexpectedResult;
        const polled = step(&state, .{ .dialed = .{ .ticket = again, .outcome = outcome } }, redial);
        try std.testing.expectEqualSlices(u8, &instance_b, &(rereadInstance(polled) orelse return error.TestUnexpectedResult));
    }
}

test "while polling for an unknown instance, an answer naming no running Host recovers like a probe" {
    const Refused = enum { capacity, no_line_route };
    const Answer = enum { up, stopped, held };
    for (std.enums.values(Refused)) |refused| for (std.enums.values(Answer)) |answer| {
        var state: State = .{};
        const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
        const why: Refusal = switch (refused) {
            .capacity => .capacity,
            .no_line_route => .no_line_route,
        };
        const host = readHostTicket(step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .{ .refused = why } } }, 0)) orelse return error.TestUnexpectedResult;
        const read: HostRead = switch (answer) {
            .up => .{ .ticket = host, .seen = .up, .instance = instance_a, .start_available = true },
            .stopped => .{ .ticket = host, .seen = .{ .stopped = .unasked }, .instance = null, .start_available = true },
            .held => .{ .ticket = host, .seen = .held, .instance = null, .start_available = false },
        };
        const answered = step(&state, .{ .host_read = read }, 1);
        try std.testing.expectEqual(@as(usize, 0), countOf(answered, .read_host));
        switch (answer) {
            .up => {
                try std.testing.expectEqual(View.polling, view(&state));
                try std.testing.expectEqual(@as(usize, 1), countOf(answered, .reread));
            },
            .stopped => {
                try std.testing.expectEqual(View.host_lost, view(&state));
                try std.testing.expectEqual(@as(usize, 1), countOf(answered, .start_host));
                try std.testing.expectEqual(host_restart.Allowance.spent, state.allowance);
                try std.testing.expectEqual(@as(?u64, 1 + redial_min_ms), deadline(&state));
            },
            .held => {
                try std.testing.expectEqual(View.reconnecting, view(&state));
                try std.testing.expectEqual(@as(usize, 0), countOf(answered, .start_host));
                try std.testing.expectEqual(host_restart.Allowance.unspent, state.allowance);
                try std.testing.expectEqual(@as(?u64, 1 + redial_min_ms), deadline(&state));
                const retry = step(&state, .tick, 1 + redial_min_ms);
                try std.testing.expectEqual(@as(usize, 1), countOf(retry, .dial));
            },
        }
    };
}

test "while polling, a failed read probes the Host, so a crash starts it once and a replacement drops old reads" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    const Refused = enum { capacity, no_line_route };
    const Then = enum { stopped_once, replaced };
    for (std.enums.values(Refused)) |refused| for (std.enums.values(Then)) |then| {
        var state: State = .{ .instance = instance_a };
        const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
        const why: Refusal = switch (refused) {
            .capacity => .capacity,
            .no_line_route => .no_line_route,
        };
        const read = rereadTicket(step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .{ .refused = why } } }, 0)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(View.polling, view(&state));
        const failed = step(&state, .{ .read_failed = read }, 1);
        const host = readHostTicket(failed) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 0), countOf(failed, .reread));
        switch (then) {
            .stopped_once => {
                const started = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = instance_a, .start_available = true } }, 2);
                try std.testing.expectEqual(@as(usize, 1), countOf(started, .start_host));
                try std.testing.expectEqual(host_restart.Allowance.spent, state.allowance);
            },
            .replaced => {
                const moved = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_b, .start_available = true } }, 2);
                try std.testing.expectEqual(@as(usize, 0), countOf(moved, .start_host));
                try std.testing.expectEqual(host_restart.Allowance.unspent, state.allowance);
                try std.testing.expect(!admits(&state, read));
            },
        }
    };
}

test "after a Store failure the Host is probed again until it is replaced, and a crash in between starts it once" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    var state: State = .{ .instance = instance_a };
    const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
    _ = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .open } }, 0);
    const failed = step(&state, .{ .frame = .{ .ticket = state.tickets.issue(.line), .frame = .{ .failed = .store_failed } } }, 1);
    var host = readHostTicket(failed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(View.store_failed, view(&state));

    _ = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_a, .start_available = true } }, 2);
    try std.testing.expectEqual(View.store_failed, view(&state));
    var now = deadline(&state) orelse return error.TestUnexpectedResult;
    host = readHostTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;

    const busy = step(&state, .{ .host_read = .{ .ticket = host, .seen = .held, .instance = null, .start_available = true } }, now);
    try std.testing.expectEqual(@as(usize, 0), busy.len);
    try std.testing.expectEqual(View.store_failed, view(&state));
    try std.testing.expectEqual(@as(?u64, now + store_retry_ms), deadline(&state));
    now += store_retry_ms;
    host = readHostTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;

    const crashed = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = instance_a, .start_available = true } }, now);
    try std.testing.expectEqual(@as(usize, 1), countOf(crashed, .start_host));
    now = deadline(&state) orelse return error.TestUnexpectedResult;
    host = readHostTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;

    const replaced = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_b, .start_available = true } }, now);
    try std.testing.expectEqual(@as(usize, 1), countOf(replaced, .dial));
    try std.testing.expectEqual(@as(usize, 0), countOf(replaced, .start_host));
}

test "a reported loss probes the Host at once from a line, a dial or polling, and leaves every other state as it was" {
    const Case = struct { link: Link, after: std.meta.Tag(Link), exit: LineExit };
    const cases = [_]Case{
        .{ .link = .idle, .after = .idle, .exit = .keep },
        .{ .link = .{ .dialing = .{ .failures = 2 } }, .after = .probing, .exit = .close_line },
        .{ .link = .{ .open = .{ .last_frame_ms = 0 } }, .after = .probing, .exit = .close_line },
        .{ .link = .{ .probing = .{ .failures = 1 } }, .after = .probing, .exit = .keep },
        .{ .link = .{ .backoff = .{ .until_ms = 50, .failures = 1 } }, .after = .backoff, .exit = .keep },
        .{ .link = .{ .polling = .{ .retry_line_ms = null } }, .after = .probing, .exit = .keep },
        .{ .link = .{ .polling = .{ .retry_line_ms = 30 } }, .after = .probing, .exit = .keep },
        .{ .link = .held, .after = .held, .exit = .keep },
        .{ .link = .{ .store_failed = .{} }, .after = .store_failed, .exit = .keep },
        .{ .link = .{ .store_failed = .{ .probe_at_ms = 50 } }, .after = .store_failed, .exit = .keep },
    };
    for (cases) |case| {
        errdefer std.debug.print("link {any}\n", .{case.link});
        try std.testing.expectEqual(case.exit, lineExit(case.link, .lost));
        try std.testing.expectEqual(case.after, std.meta.activeTag(linkAfter(case.link, .lost, 7)));
        if (case.link == .idle) continue;
        var state: State = .{ .link = case.link, .instance = instance_a };
        state.watched[0] = .{ .target = .list, .phase = .clean };
        const line_ticket = state.tickets.issue(.line);
        _ = step(&state, .{ .interest = .{ .list = true } }, 0);
        const probe_before = state.probe;
        const lost = step(&state, .lost, 7);
        try std.testing.expectEqual(case.after, std.meta.activeTag(state.link));
        const entered = case.after == .probing and std.meta.activeTag(case.link) != .probing;
        try std.testing.expectEqual(@as(usize, if (entered) 1 else 0), countOf(lost, .read_host));
        try std.testing.expectEqual(@as(usize, if (case.exit == .close_line) 1 else 0), countOf(lost, .close_line));
        try std.testing.expectEqual(@as(usize, 0), countOf(lost, .start_host));
        if (case.exit == .close_line) try std.testing.expect(state.tickets.admit(line_ticket, .read) == .drop);
        if (entered) {
            try std.testing.expectEqual(readHostTicket(lost), state.probe);
        } else {
            try std.testing.expectEqual(probe_before, state.probe);
        }
        if (case.link == .dialing) try std.testing.expectEqual(@as(u8, 3), state.link.probing.failures);
    }
}

test "a loss reported before the line closes probes once, the late close is dropped, and a crash starts the Host once" {
    const stopped: host_restart.Seen = .{ .stopped = .unasked };
    var state: State = .{};
    const dial = dialTicket(step(&state, .{ .interest = chatInterest(alpha) }, 0)) orelse return error.TestUnexpectedResult;
    _ = step(&state, .{ .dialed = .{ .ticket = dial, .outcome = .open } }, 0);
    _ = step(&state, .{ .frame = .{ .ticket = dial, .frame = .{ .hello = .{ .line = 1, .instance = instance_a } } } }, 0);

    const lost = step(&state, .lost, 1);
    try std.testing.expectEqual(@as(usize, 1), countOf(lost, .close_line));
    const host = readHostTicket(lost) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), step(&state, .{ .closed = dial }, 2).len);
    try std.testing.expectEqual(@as(usize, 0), step(&state, .lost, 2).len);

    const answered = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = instance_a, .start_available = true } }, 3);
    try std.testing.expectEqual(@as(usize, 1), countOf(answered, .start_host));
    try std.testing.expectEqual(host_restart.Allowance.spent, state.allowance);
}
