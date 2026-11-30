//! The client's one owner of its connection to the Host's live line: whether a line is held,
//! the Host instance it was last told, the restart allowance, and the watch set (the Sessions
//! surfaces want kept current). Pure: no allocator, no I/O, no clock. The shell runs the
//! Effects, posts their answers as Events and sleeps until `deadline`.
//!
//! A target is re-read at most once in flight. News that arrives during a read owes exactly
//! one more read (`reading_dirty`). Answers are judged by the ticket ledger: a read is dropped
//! only when its target left interest or the Host instance changed, never because news arrived.

const std = @import("std");
const host_restart = @import("host_restart.zig");
const line = @import("line.zig");
const line_wire = @import("line_wire.zig");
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
const command_poll_first_ms = 250;
const command_poll_max_ms = 2_000;

pub const Slot = enum { line, host_read, target0, target1, target2, target3, target4, target5, target6, target7, target8 };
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

/// What the viewer wants kept current, derived from surface state on every update.
pub const Interest = struct {
    list: bool = false,
    chats: Ids(max_chats) = .{},
    commands: Ids(max_commands) = .{},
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
    /// The socket of this line closed (the shell reports it once, with the line's ticket).
    closed: Ticket,
    /// A re-read this machine issued finished. Failure does not change the phase.
    read_done: Ticket,
    read_failed: Ticket,
    host_read: HostRead,
    upgrade: enum { holds, released },
    tick,
};

pub const Effect = union(enum) {
    dial: struct { ticket: Ticket, instance: ?[16]u8 },
    /// The whole watch set. A shell that cannot send it must close the line.
    send_watch: Watch,
    close_line: Ticket,
    /// A read bound to the Host instance it is meant for: the shell sends it as
    /// X-Rui-Host-Instance, so another instance refuses it and it comes back as `read_failed`.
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

// `failed` owes a read that waits for `retry_ms`, so a read that keeps failing is paced.
const Phase = enum { clean, dirty, reading, reading_dirty, failed };

const Watched = struct {
    target: Target,
    phase: Phase = .dirty,
    polls: u8 = 0,
    poll_due_ms: u64 = 0,
    failures: u8 = 0,
    retry_ms: u64 = 0,
};

const Link = union(enum) {
    idle,
    dialing: struct { failures: u8 },
    open: struct { last_frame_ms: u64, sent: ?Watch = null },
    probing: struct { failures: u8 },
    backoff: struct { until_ms: u64, failures: u8 },
    polling: struct { retry_line_ms: ?u64 },
    held,
    // Null while a probe is out; otherwise when the next one goes.
    store_failed: struct { probe_at_ms: ?u64 = null },
};

pub const State = struct {
    link: Link = .idle,
    instance: ?[16]u8 = null,
    watched: [max_targets]?Watched = @splat(null),
    seen: host_restart.Seen = .up,
    allowance: host_restart.Allowance = .unspent,
    tickets: Ledger = .{},
    // The Host read in flight; `settle` alone issues and retires it, from `wantsProbe`.
    probe: ?Ticket = null,
};

pub fn update(state: *State, event: Event, now_ms: u64, out: *Effects) void {
    switch (event) {
        .interest => |interest| reconcile(state, interest, now_ms),
        .frame => |arrived| if (admits(state, arrived.ticket)) onFrame(state, arrived.frame, now_ms, out),
        .dialed => |dialed| if (admits(state, dialed.ticket)) onDialed(state, dialed.outcome, now_ms, out),
        .closed => |ticket| if (admits(state, ticket)) onClosed(state, out),
        .read_done => |ticket| if (admits(state, ticket)) readDone(state, ticket),
        .read_failed => |ticket| if (admits(state, ticket)) readFailed(state, ticket, now_ms),
        .host_read => |read| if (admits(state, read.ticket)) onHostRead(state, read, now_ms, out),
        .upgrade => |upgrade| switch (upgrade) {
            .holds => onHolds(state, out),
            .released => if (std.meta.activeTag(state.link) == .held) probe(state, 0),
        },
        .tick => onTick(state, now_ms, out),
    }
    settle(state, out);
}

/// The next instant `update(.tick)` must run, or null when nothing is timed.
pub fn deadline(state: *const State) ?u64 {
    const failed_due = if (readable(state)) retryDue(state) else null;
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

fn admits(state: *const State, ticket: Ticket) bool {
    return state.tickets.admit(ticket, .read) == .apply;
}

fn readable(state: *const State) bool {
    return switch (state.link) {
        .open, .polling => true,
        else => false,
    };
}

/// The one place that turns the state into effects, after every event.
fn settle(state: *State, out: *Effects) void {
    if (targetCount(state) == 0) {
        switch (state.link) {
            .open, .dialing => {
                dropLine(state, out, true);
                state.link = .idle;
            },
            // Recovery exists for the watched targets, so with none left every probe and timer stops.
            .probing, .backoff, .polling, .store_failed => state.link = .idle,
            .idle, .held => {},
        }
    } else if (std.meta.activeTag(state.link) == .idle) {
        startDial(state, out, 0);
    }
    settleProbe(state, out);
    flushDirty(state, out);
    if (std.meta.activeTag(state.link) == .open) {
        const want = watchOf(state);
        const sent = state.link.open.sent;
        if (sent == null or !watchEql(sent.?, want)) {
            state.link.open.sent = want;
            out.push(.{ .send_watch = want });
        }
    }
}

/// The link wants the Host observed while probing, while polling without a known instance
/// (reads wait for it), or while a Store failure waits for a new instance and its next probe
/// is due. A probe the link no longer wants (interest left,
/// Upgrade took custody, the line came back) is retired before its answer reaches
/// `host_restart.decide`.
fn wantsProbe(state: *const State) bool {
    if (targetCount(state) == 0) return false;
    return switch (state.link) {
        .probing => true,
        .polling => state.instance == null,
        .store_failed => |failed| failed.probe_at_ms == null,
        .idle, .dialing, .open, .backoff, .held => false,
    };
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

// A read is sent only once the instance is known, so no answer can come from a Host the
// link has not identified.
fn flushDirty(state: *State, out: *Effects) void {
    if (!readable(state)) return;
    const instance = state.instance orelse return;
    for (target_slots, 0..) |slot, index| {
        if (state.watched[index]) |*watched| {
            if (watched.phase != .dirty) continue;
            watched.phase = .reading;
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
        state.watched[firstFree(state)] = .{
            .target = target,
            .phase = .dirty,
            .poll_due_ms = now_ms + pollIntervalMs(target, 0),
        };
    }
}

fn onFrame(state: *State, frame: line_wire.ServerFrame, now_ms: u64, out: *Effects) void {
    if (std.meta.activeTag(state.link) != .open) return;
    state.link.open.last_frame_ms = now_ms;
    switch (frame) {
        .hello => |hello| {
            state.seen = .up;
            if (instanceChanged(state, hello.instance)) {
                changedInstance(state, hello.instance);
            } else {
                state.instance = hello.instance;
            }
        },
        .changed => |session| {
            for (&state.watched) |*slot| {
                if (slot.*) |*watched| {
                    if (targetNames(watched.target, session)) owe(watched);
                }
            }
        },
        .resync => oweAll(state),
        .failed => |why| switch (why) {
            .store_failed => {
                dropLine(state, out, true);
                state.link = .{ .store_failed = .{} };
            },
            .host_stopping => {
                dropLine(state, out, true);
                probe(state, 0);
            },
        },
        .ping => {},
    }
}

fn onDialed(state: *State, outcome: DialOutcome, now_ms: u64, out: *Effects) void {
    if (std.meta.activeTag(state.link) != .dialing) return;
    const failures = state.link.dialing.failures;
    switch (outcome) {
        .open => {
            state.link = .{ .open = .{ .last_frame_ms = now_ms } };
            oweAll(state);
        },
        .refused => |why| switch (why) {
            .capacity => enterPolling(state, now_ms, now_ms + capacity_retry_ms),
            .no_line_route => enterPolling(state, now_ms, null),
            .instance_changed => {
                dropLine(state, out, false);
                probe(state, 0);
            },
            .other => backoff(state, now_ms, failures +| 1),
        },
        .unreachable_host => probe(state, failures +| 1),
    }
}

fn onClosed(state: *State, out: *Effects) void {
    switch (state.link) {
        .open => {
            dropLine(state, out, false);
            probe(state, 0);
        },
        .dialing => |dialing| {
            dropLine(state, out, false);
            probe(state, dialing.failures +| 1);
        },
        else => {},
    }
}

fn onHolds(state: *State, out: *Effects) void {
    switch (state.link) {
        .open, .dialing => dropLine(state, out, true),
        else => {},
    }
    // Custody is itself the Host's state: on release host_restart.decide must see a change
    // from held, not a stop recorded during custody. `settle` retires the probe sent before it.
    state.seen = .held;
    state.link = .held;
}

fn onTick(state: *State, now_ms: u64, out: *Effects) void {
    if (readable(state)) {
        for (&state.watched) |*slot| {
            if (slot.*) |*watched| {
                if (watched.phase == .failed and watched.retry_ms <= now_ms) watched.phase = .dirty;
            }
        }
    }
    switch (state.link) {
        .store_failed => |failed| {
            if (failed.probe_at_ms != null and now_ms >= failed.probe_at_ms.?) {
                state.link = .{ .store_failed = .{} };
            }
        },
        .open => |open| {
            if (now_ms >= open.last_frame_ms + line.ping_interval_ms + silence_grace_ms) {
                dropLine(state, out, true);
                probe(state, 0);
            }
        },
        .backoff => |retry| {
            if (now_ms >= retry.until_ms) startDial(state, out, retry.failures);
        },
        .polling => |polling| {
            for (&state.watched) |*slot| {
                if (slot.*) |*watched| {
                    if (watched.poll_due_ms <= now_ms) {
                        owe(watched);
                        watched.polls +|= 1;
                        watched.poll_due_ms = now_ms + pollIntervalMs(watched.target, watched.polls);
                    }
                }
            }
            if (polling.retry_line_ms) |at| {
                if (now_ms >= at) startDial(state, out, 0);
            }
        },
        else => {},
    }
}

fn onHostRead(state: *State, read: HostRead, now_ms: u64, out: *Effects) void {
    // One answer per probe.
    state.tickets.supersede(.host_read);
    state.probe = null;
    const decision = host_restart.decide(.{
        .previous = state.seen,
        .next = read.seen,
        .allowance = state.allowance,
        .upgrade_holds = std.meta.activeTag(state.link) == .held,
        .start_available = read.start_available,
    });
    state.seen = read.seen;
    state.allowance = decision.allowance;
    if (decision.start) out.push(.start_host);
    var moved = false;
    if (read.instance) |instance| {
        moved = instanceChanged(state, instance);
        if (moved) {
            changedInstance(state, instance);
        } else {
            state.instance = instance;
        }
    }
    switch (state.link) {
        .probing => |probing| {
            if (std.meta.activeTag(read.seen) == .held) {
                state.link = .held;
            } else {
                backoff(state, now_ms, probing.failures);
            }
        },
        .store_failed => {
            if (moved) {
                startDial(state, out, 0);
            } else {
                state.link = .{ .store_failed = .{ .probe_at_ms = now_ms + store_retry_ms } };
            }
        },
        // Polling asked only for the instance. An answer that names no running Host is a lost
        // Host, so it recovers exactly as a probe does.
        .polling => {
            if (std.meta.activeTag(read.seen) == .held) {
                state.link = .held;
            } else if (std.meta.activeTag(read.seen) != .up or read.instance == null) {
                backoff(state, now_ms, 0);
            }
        },
        .idle, .dialing, .open, .backoff, .held => {},
    }
}

fn readDone(state: *State, ticket: Ticket) void {
    const index = targetIndex(ticket.slot) orelse return;
    if (state.watched[index]) |*watched| {
        watched.failures = 0;
        watched.phase = switch (watched.phase) {
            .reading => .clean,
            .reading_dirty => .dirty,
            .clean, .dirty, .failed => watched.phase,
        };
    }
}

// The target owes a read after a backoff, so a read that keeps failing never retries at once.
// While polling, a failed read is the only sign the Host went away, so it is treated like a
// lost line. On an open line the line itself reports the loss.
fn readFailed(state: *State, ticket: Ticket, now_ms: u64) void {
    const index = targetIndex(ticket.slot) orelse return;
    if (state.watched[index]) |*watched| {
        watched.retry_ms = now_ms + redialDelayMs(watched.failures);
        watched.failures +|= 1;
        watched.phase = .failed;
    }
    if (std.meta.activeTag(state.link) == .polling) probe(state, 0);
}

/// A new Host instance: every outstanding read is about the old one, and every watch must be sent again.
fn changedInstance(state: *State, instance: [16]u8) void {
    state.instance = instance;
    for (target_slots) |slot| state.tickets.supersede(slot);
    for (&state.watched) |*slot| {
        if (slot.*) |*watched| {
            watched.phase = .dirty;
            watched.failures = 0;
        }
    }
    if (std.meta.activeTag(state.link) == .open) state.link.open.sent = null;
}

fn instanceChanged(state: *const State, instance: [16]u8) bool {
    const known = state.instance orelse return false;
    return !std.mem.eql(u8, &known, &instance);
}

/// Supersedes the line's ticket, so frames and answers from that line are dropped from now on.
fn dropLine(state: *State, out: *Effects, close: bool) void {
    const ticket = state.tickets.issue(.line);
    state.tickets.supersede(.line);
    if (close) out.push(.{ .close_line = ticket });
}

fn startDial(state: *State, out: *Effects, failures: u8) void {
    state.tickets.supersede(.line);
    const ticket = state.tickets.issue(.line);
    out.push(.{ .dial = .{ .ticket = ticket, .instance = state.instance } });
    state.link = .{ .dialing = .{ .failures = failures } };
}

fn probe(state: *State, failures: u8) void {
    state.link = .{ .probing = .{ .failures = failures } };
}

fn backoff(state: *State, now_ms: u64, failures: u8) void {
    state.link = .{ .backoff = .{ .until_ms = now_ms + redialDelayMs(failures), .failures = failures } };
}

fn enterPolling(state: *State, now_ms: u64, retry_line_ms: ?u64) void {
    state.link = .{ .polling = .{ .retry_line_ms = retry_line_ms } };
    for (&state.watched) |*slot| {
        if (slot.*) |*watched| {
            owe(watched);
            watched.polls = 0;
            watched.poll_due_ms = now_ms + pollIntervalMs(watched.target, 0);
        }
    }
}

// A failed target's retry reads the latest state, so a change leaves it waiting.
fn owe(watched: *Watched) void {
    watched.phase = switch (watched.phase) {
        .clean, .dirty => .dirty,
        .reading, .reading_dirty => .reading_dirty,
        .failed => .failed,
    };
}

fn oweAll(state: *State) void {
    for (&state.watched) |*slot| {
        if (slot.*) |*watched| owe(watched);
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
            .sessions => |other| std.mem.eql(line_wire.Id, ids.slice(), other.slice()),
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
        .command => @min(command_poll_max_ms, @as(u64, command_poll_first_ms) << @min(polls, 4)),
    };
}

fn redialDelayMs(failures: u8) u64 {
    return @min(redial_max_ms, @as(u64, redial_min_ms) << @min(failures, 4));
}

// Tests. Each runs one domain whole: every Event over every Link and Phase, and the
// properties the design depends on (one read in flight, news owed once, drops on leave or instance change).

const alpha: line_wire.Id = "aaaaaa".*;
const beta: line_wire.Id = "bbbbbb".*;
const instance_a: [16]u8 = @splat('a');
const instance_b: [16]u8 = @splat('b');

fn step(state: *State, event: Event, now_ms: u64) Effects {
    var out: Effects = .{};
    update(state, event, now_ms, &out);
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
        if (watched.phase == .dirty) try std.testing.expect(!readable(state) or state.instance == null);
        if (watched.phase == .failed and readable(state)) {
            try std.testing.expect((deadline(state) orelse return error.TestUnexpectedResult) <= watched.retry_ms);
        }
    }
    var rereads: usize = 0;
    for (effects.slice()) |effect| {
        if (effect != .reread) continue;
        rereads += 1;
        try std.testing.expect(state.tickets.admit(effect.reread.ticket, .read) == .apply);
        // Every read is bound to the instance the link knows.
        try std.testing.expectEqualSlices(u8, &(state.instance orelse return error.TestUnexpectedResult), &effect.reread.instance);
        const watched = state.watched[0] orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(Phase.reading, watched.phase);
    }
    try std.testing.expect(rereads <= 1);
    // No dead ends: every state either waits on an answer it asked for or has a time to act.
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
            .{ .read_done = target },
            .{ .read_done = stale_target },
            .{ .read_failed = target },
            .{ .read_failed = stale_target },
            .{ .host_read = .{ .ticket = host, .seen = .{ .stopped = .unasked }, .instance = instance_b, .start_available = true } },
            .{ .host_read = .{ .ticket = host, .seen = .held, .instance = null, .start_available = false } },
            .{ .host_read = .{ .ticket = host, .seen = .{ .stopped = .asked }, .instance = instance_a, .start_available = true } },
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
        if (answer == .during_custody) continue;
        host = readHostTicket(step(&state, .{ .upgrade = .released }, 3)) orelse return error.TestUnexpectedResult;
        const after = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = null, .start_available = true } }, 4);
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

        // Host A is replaced: A's read is refused by B, the probe finds B, and every read A
        // still owes is dropped while the next ones are bound to B.
        var reads: [2]Ticket = undefined;
        var n: usize = 0;
        for (learned.slice()) |effect| {
            if (effect == .reread) {
                reads[n] = effect.reread.ticket;
                n += 1;
            }
        }
        const host = readHostTicket(step(&state, .{ .read_failed = reads[0] }, 2)) orelse return error.TestUnexpectedResult;
        _ = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_b, .start_available = true } }, 3);
        try std.testing.expect(!admits(&state, reads[1]));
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
                try std.testing.expectEqual(@as(?u64, null), deadline(&state));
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

    const crashed = step(&state, .{ .host_read = .{ .ticket = host, .seen = stopped, .instance = instance_a, .start_available = true } }, now);
    try std.testing.expectEqual(@as(usize, 1), countOf(crashed, .start_host));
    now = deadline(&state) orelse return error.TestUnexpectedResult;
    host = readHostTicket(step(&state, .tick, now)) orelse return error.TestUnexpectedResult;

    const replaced = step(&state, .{ .host_read = .{ .ticket = host, .seen = .up, .instance = instance_b, .start_available = true } }, now);
    try std.testing.expectEqual(@as(usize, 1), countOf(replaced, .dial));
    try std.testing.expectEqual(@as(usize, 0), countOf(replaced, .start_host));
}
