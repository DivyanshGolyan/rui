//! When an Upgrade run checks, installs, stops and ends. One transition function (`step`) takes
//! what happened and says what the shell must do next. The shell owns the worker thread, the
//! check and installation results, and the gate that settles Esc against publication.
//! Pure: no allocator, no I/O.

const std = @import("std");

pub const Operation = enum { check, install };

pub const Stage = union(enum) {
    /// Not begun.
    idle,
    running: Operation,
    /// Ended after this operation; a run cancelled before it began ends after `check`.
    finished: Operation,
};

/// What the shell must do after a step. `finish` ends the run. `abandon` stops the running
/// worker and waits for it, then steps `joined`: the stage stays `running` until the worker joins,
/// because the worker reads it.
pub const Effect = enum { none, start_check, start_install, cancel_worker, finish, abandon };

pub const Lifecycle = struct {
    stage: Stage = .idle,
    /// A stop was asked for; it ends the run at the next chance and keeps it from installing.
    cancelling: bool = false,

    pub const Event = union(enum) {
        /// The shell may run now.
        begin,
        /// The worker could not start.
        start_failed,
        /// The worker finished. `installs` says whether a check that succeeded found something to install.
        joined: struct { installs: bool },
        /// A stop the gate let through (publication had not begun).
        cancel,
        /// The viewer is leaving: stop the worker and end now.
        settle,
    };

    pub fn step(self: *Lifecycle, event: Event) Effect {
        switch (event) {
            .begin => {
                std.debug.assert(self.stage == .idle);
                self.stage = if (self.cancelling) .{ .finished = .check } else .{ .running = .check };
                return if (self.cancelling) .finish else .start_check;
            },
            .start_failed => {
                self.stage = .{ .finished = self.operation() };
                return .finish;
            },
            .joined => |joined| {
                std.debug.assert(self.stage == .running);
                const installs = self.stage.running == .check and joined.installs and !self.cancelling;
                self.stage = if (installs) .{ .running = .install } else .{ .finished = self.operation() };
                return if (installs) .start_install else .finish;
            },
            .cancel => {
                if (self.stage == .finished) return .none;
                self.cancelling = true;
                return if (self.stage == .running) .cancel_worker else .none;
            },
            .settle => {
                if (self.stage != .running) return .none;
                self.cancelling = true;
                return .abandon;
            },
        }
    }

    pub fn started(self: Lifecycle) bool {
        return self.stage != .idle;
    }

    pub fn finished(self: Lifecycle) bool {
        return self.stage == .finished;
    }

    /// The operation running now or the one the run ended after; `check` before it begins.
    pub fn operation(self: Lifecycle) Operation {
        return switch (self.stage) {
            .idle => .check,
            .running, .finished => |op| op,
        };
    }
};

/// What a finished run leaves for the viewer to show after it.
pub const Report = enum { none, receipt, detailed };

pub fn report(failed: bool, cleanup_retained: bool, incompatible: bool, has_result: bool) Report {
    if (failed or cleanup_retained or incompatible) return .detailed;
    return if (has_result) .receipt else .none;
}

test "an Upgrade run's lifecycle over every stage, stop and event" {
    const stages = [_]Stage{ .idle, .{ .running = .check }, .{ .running = .install }, .{ .finished = .check }, .{ .finished = .install } };
    const events = [_]Lifecycle.Event{ .begin, .start_failed, .{ .joined = .{ .installs = false } }, .{ .joined = .{ .installs = true } }, .cancel, .settle };
    for (stages) |stage| for ([_]bool{ false, true }) |cancelling| for (events) |event| {
        // `begin` only comes before a run starts; `joined` only while a worker runs.
        if (event == .begin and stage != .idle) continue;
        if (event == .joined and stage != .running) continue;
        if (event == .start_failed and stage != .running) continue;
        var life: Lifecycle = .{ .stage = stage, .cancelling = cancelling };
        const before = life;
        const effect = life.step(event);
        switch (event) {
            .begin => if (cancelling) {
                try std.testing.expectEqual(Effect.finish, effect);
                try std.testing.expectEqual(Stage{ .finished = .check }, life.stage);
            } else {
                try std.testing.expectEqual(Effect.start_check, effect);
                try std.testing.expectEqual(Stage{ .running = .check }, life.stage);
            },
            .start_failed => {
                try std.testing.expectEqual(Effect.finish, effect);
                try std.testing.expectEqual(Stage{ .finished = before.operation() }, life.stage);
            },
            .joined => |joined| if (stage.running == .check and joined.installs and !cancelling) {
                try std.testing.expectEqual(Effect.start_install, effect);
                try std.testing.expectEqual(Stage{ .running = .install }, life.stage);
            } else {
                try std.testing.expectEqual(Effect.finish, effect);
                try std.testing.expectEqual(Stage{ .finished = stage.running }, life.stage);
            },
            .cancel => {
                try std.testing.expectEqual(stage != .finished or cancelling, life.cancelling);
                try std.testing.expectEqual(if (stage == .running) Effect.cancel_worker else Effect.none, effect);
                try std.testing.expectEqual(stage, life.stage);
            },
            .settle => if (stage == .running) {
                try std.testing.expectEqual(Effect.abandon, effect);
                try std.testing.expect(life.cancelling);
                // The worker still runs and reads the stage: it moves only once the worker joins.
                try std.testing.expectEqual(stage, life.stage);
                try std.testing.expectEqual(Effect.finish, life.step(.{ .joined = .{ .installs = true } }));
                try std.testing.expectEqual(Stage{ .finished = stage.running }, life.stage);
            } else {
                try std.testing.expectEqual(Effect.none, effect);
                try std.testing.expectEqual(before, life);
            },
        }
    };
}

test "a finished run reports detail for any failure, kept cleanup or incompatible Host, else its receipt" {
    for ([_]bool{ false, true }) |failed| for ([_]bool{ false, true }) |cleanup| for ([_]bool{ false, true }) |incompatible| for ([_]bool{ false, true }) |result| {
        const expected: Report = if (failed or cleanup or incompatible) .detailed else if (result) .receipt else .none;
        try std.testing.expectEqual(expected, report(failed, cleanup, incompatible, result));
    };
}
