const std = @import("std");
const protocol = @import("protocol.zig");
const start_report = @import("start_report.zig");
const settings_handoff = @import("host_settings_handoff.zig");

pub const Limitation = enum {
    inaccessible,
    incompatible,
    ownership_status,
    ownership_observation,
    ownership_directory_unavailable,
    ownership_directory_mismatch,
    ownership_confirmation,
    application_owned,
    configuration_unavailable,
    target_capability,
    not_start_eligible,
};

pub const Unsupported = struct {
    limitation: Limitation,
    cause: protocol.Bounded(64) = .{},

    pub fn of(limitation: Limitation) Unsupported {
        return .{ .limitation = limitation };
    }

    pub fn because(limitation: Limitation, cause: []const u8) Unsupported {
        return .{ .limitation = limitation, .cause = protocol.Bounded(64).from(cause[0..@min(cause.len, 64)]) catch unreachable };
    }
};

pub const Stage = enum { stopping, awaiting_retirement, starting, verifying };

pub const TargetStep = enum { resolving, checking };

pub const EffectTag = enum {
    resolve_target,
    confirm_current,
    reconstruct_sources,
    check_target,
    reobserve,
    snapshot,
    stop,
    await_retirement,
    start,
    verify,
    done,

    pub fn stage(self: EffectTag) ?Stage {
        return switch (self) {
            .stop => .stopping,
            .await_retirement => .awaiting_retirement,
            .start => .starting,
            .verify => .verifying,
            else => null,
        };
    }
};

const Ready = struct { instance: protocol.InstanceId, pid: c_int, settings_matched: bool };

pub const Outcome = union(enum) {
    not_needed,
    superseded,
    already_ready: Ready,
    ready: Ready,
    client_incompatible: c_int,
    unsupported: Unsupported,
    replacement_observed,
    cancelled,
    faulted: struct { effect: EffectTag, cause: protocol.Bounded(64) },
    target_unusable: TargetStep,
    refused: struct { stage: enum { checking, starting }, failure: start_report.Failure },
    failed: Stage,
    unconfirmed: Stage,
};

pub const Seen = struct {
    status: ?enum { unavailable, owned_unavailable, access_failure, incompatible, ready } = null,
    observed: ?bool = null,
    snapshot: ?bool = null,
    managed: ?bool = null,
    environment: ?bool = null,
    sources: ?bool = null,
    directory: ?enum { unavailable, mismatch, same } = null,
    confirmed: ?bool = null,
};

pub fn startHandoverEligible(foreign: bool, order: std.math.Order, selected_matches: bool) bool {
    return foreign and order == .lt and selected_matches;
}

test "SH-133 start activation requires an older foreign Host and the selected client" {
    const rows = [_]struct { foreign: bool, order: std.math.Order, selected: bool, eligible: bool }{
        .{ .foreign = false, .order = .lt, .selected = false, .eligible = false },
        .{ .foreign = false, .order = .lt, .selected = true, .eligible = false },
        .{ .foreign = false, .order = .eq, .selected = false, .eligible = false },
        .{ .foreign = false, .order = .eq, .selected = true, .eligible = false },
        .{ .foreign = false, .order = .gt, .selected = false, .eligible = false },
        .{ .foreign = false, .order = .gt, .selected = true, .eligible = false },
        .{ .foreign = true, .order = .lt, .selected = false, .eligible = false },
        .{ .foreign = true, .order = .lt, .selected = true, .eligible = true },
        .{ .foreign = true, .order = .eq, .selected = false, .eligible = false },
        .{ .foreign = true, .order = .eq, .selected = true, .eligible = false },
        .{ .foreign = true, .order = .gt, .selected = false, .eligible = false },
        .{ .foreign = true, .order = .gt, .selected = true, .eligible = false },
    };
    for (rows) |row| try std.testing.expectEqual(row.eligible, startHandoverEligible(row.foreign, row.order, row.selected));
}

pub fn startHandoverWanted(incompatible: bool, frozen: bool) bool {
    return incompatible and !frozen;
}

pub const StartStep = enum { attach, keep_incompatible, report };

pub fn startStep(selected: Selected) StartStep {
    return switch (selected) {
        .outcome => |outcome| switch (outcome) {
            .ready, .already_ready, .superseded, .not_needed => .attach,
            .unsupported, .target_unusable, .cancelled => .keep_incompatible,
            .refused, .failed, .unconfirmed, .faulted, .replacement_observed, .client_incompatible => .report,
        },
        .failed => .report,
    };
}

test "SH-132 an ordinary start hands over only an incompatible start and attaches, keeps or reports each outcome" {
    const wanted = [_]struct { incompatible: bool, frozen: bool, expected: bool }{
        .{ .incompatible = true, .frozen = false, .expected = true },
        .{ .incompatible = true, .frozen = true, .expected = false },
        .{ .incompatible = false, .frozen = false, .expected = false },
        .{ .incompatible = false, .frozen = true, .expected = false },
    };
    for (wanted) |row| try std.testing.expectEqual(row.expected, startHandoverWanted(row.incompatible, row.frozen));
    const instance: protocol.InstanceId = @splat(7);
    const cause = try protocol.Bounded(64).from("TestCause");
    const Row = struct { selected: Selected, step: StartStep, fresh: bool = false, matching: bool = false };
    const observation: Selected = .{ .failed = .of(.observation, error.OutOfMemory) };
    const selection: Selected = .{ .failed = .of(.selection, error.NoVerifiedRelease) };
    const rows = [_]Row{
        .{ .selected = .{ .outcome = .not_needed }, .step = .attach, .fresh = true },
        .{ .selected = .{ .outcome = .superseded }, .step = .attach },
        .{ .selected = .{ .outcome = .{ .already_ready = .{ .instance = instance, .pid = 1, .settings_matched = false } } }, .step = .attach },
        .{ .selected = .{ .outcome = .{ .already_ready = .{ .instance = instance, .pid = 1, .settings_matched = true } } }, .step = .attach, .matching = true },
        .{ .selected = .{ .outcome = .{ .ready = .{ .instance = instance, .pid = 1, .settings_matched = false } } }, .step = .attach },
        .{ .selected = .{ .outcome = .{ .ready = .{ .instance = instance, .pid = 1, .settings_matched = true } } }, .step = .attach, .matching = true },
        .{ .selected = .{ .outcome = .{ .unsupported = .of(.not_start_eligible) } }, .step = .keep_incompatible },
        .{ .selected = .{ .outcome = .{ .unsupported = .of(.inaccessible) } }, .step = .keep_incompatible },
        .{ .selected = .{ .outcome = .{ .target_unusable = .checking } }, .step = .keep_incompatible },
        .{ .selected = .{ .outcome = .cancelled }, .step = .keep_incompatible },
        .{ .selected = .{ .outcome = .{ .refused = .{ .stage = .checking, .failure = start_report.Failure.init(.settings_invalid, "refused") } } }, .step = .report },
        .{ .selected = .{ .outcome = .{ .failed = .stopping } }, .step = .report },
        .{ .selected = .{ .outcome = .{ .unconfirmed = .verifying } }, .step = .report },
        .{ .selected = .{ .outcome = .{ .faulted = .{ .effect = .resolve_target, .cause = cause } } }, .step = .report },
        .{ .selected = .{ .outcome = .{ .faulted = .{ .effect = .stop, .cause = cause } } }, .step = .report },
        .{ .selected = .{ .outcome = .replacement_observed }, .step = .report },
        .{ .selected = .{ .outcome = .{ .client_incompatible = 3 } }, .step = .report },
        .{ .selected = observation, .step = .report },
        .{ .selected = selection, .step = .report },
    };
    var seen: [std.meta.tags(std.meta.Tag(Outcome)).len]bool = @splat(false);
    for (rows) |row| {
        try std.testing.expectEqual(row.step, startStep(row.selected));
        const attachment = row.selected.attachment();
        try std.testing.expectEqual(row.fresh, attachment == .fresh);
        try std.testing.expectEqual(row.matching, attachment == .instance);
        if (row.matching) try std.testing.expectEqual(instance, attachment.instance);
        if (row.selected == .outcome) seen[@backingInt(std.meta.activeTag(row.selected.outcome))] = true;
    }
    for (seen) |covered| try std.testing.expect(covered);
}

pub const Eligibility = union(enum) {
    read: enum { status, observe, snapshot, version, environment, sources, directory, confirm },
    absent,
    unsupported: Limitation,
    managed,
};

pub fn eligibility(seen: Seen) Eligibility {
    switch (seen.status orelse return .{ .read = .status }) {
        .unavailable => return .absent,
        .owned_unavailable => return .{ .unsupported = .ownership_status },
        .access_failure => return .{ .unsupported = .inaccessible },
        .incompatible, .ready => {},
    }
    if (!(seen.observed orelse return .{ .read = .observe })) return .{ .unsupported = .ownership_observation };
    if (!(seen.snapshot orelse return .{ .read = .snapshot })) return .{ .unsupported = .configuration_unavailable };
    if (!(seen.managed orelse return .{ .read = .version })) return .{ .unsupported = .application_owned };
    if (!(seen.environment orelse return .{ .read = .environment })) return .{ .unsupported = .configuration_unavailable };
    if (!(seen.sources orelse return .{ .read = .sources })) return .{ .unsupported = .configuration_unavailable };
    switch (seen.directory orelse return .{ .read = .directory }) {
        .unavailable => return .{ .unsupported = .ownership_directory_unavailable },
        .mismatch => return .{ .unsupported = .ownership_directory_mismatch },
        .same => {},
    }
    if (!(seen.confirmed orelse return .{ .read = .confirm })) return .{ .unsupported = .ownership_confirmation };
    return .managed;
}

pub const Reading = enum { unreadable, changed, same };

pub const Running = struct { instance: protocol.InstanceId, pid: c_int };

pub const Same = struct { running: Running, settings: ?settings_handoff.Digest };

pub const Facts = struct {
    eligibility: union(enum) {
        absent,
        unsupported: Unsupported,
        managed: struct {
            order: std.math.Order,
            environment_parses: bool,
        },
    },
    census: enum { same, replaced } = .same,
    target_failed: ?TargetStep = null,
    same_executable: ?bool = null,
    current: ?union(enum) { unreadable, changed, same: Same } = null,
    sources: ?bool = null,
    check: ?Check = null,
    before_stop: ?Reading = null,
    snapshot: ?Reading = null,
    stop: ?enum { failed, instance_changed, done } = null,
    retired: ?bool = null,
    start: ?Start = null,
    proof: ?Outcome = null,
};

pub fn environmentParses(environment: []const []const u8) bool {
    for (environment) |entry| if (std.mem.indexOfScalar(u8, entry, '=') == null) return false;
    return true;
}

test "a Host's environment parses only when every entry names a value" {
    const Row = struct { environment: []const []const u8, parses: bool };
    for ([_]Row{
        .{ .environment = &.{}, .parses = true },
        .{ .environment = &.{"HOME=/home/a"}, .parses = true },
        .{ .environment = &.{ "EMPTY=", "=value", "A=b=c" }, .parses = true },
        .{ .environment = &.{"HOME"}, .parses = false },
        .{ .environment = &.{""}, .parses = false },
        .{ .environment = &.{ "HOME=/home/a", "BROKEN" }, .parses = false },
        .{ .environment = &.{ "BROKEN", "HOME=/home/a" }, .parses = false },
    }) |row| try std.testing.expectEqual(row.parses, environmentParses(row.environment));
}

pub const Run = struct {
    succeeded: bool,
    refusal: ?start_report.Failure = null,
    stdout: []const u8 = "",
};

pub const Check = union(enum) {
    cancelled,
    unavailable,
    refused: start_report.Failure,
    untyped,
    bad_frame,
    ok: settings_handoff.Digest,

    pub fn of(run: Run) Check {
        if (!run.succeeded) return if (run.refusal) |failure| .{ .refused = failure } else .untyped;
        settings_handoff.accept(run.stdout) catch return .bad_frame;
        return .{ .ok = settings_handoff.digest(run.stdout) };
    }
};

pub const Start = union(enum) {
    unavailable,
    refused: start_report.Failure,
    untyped,
    started,

    pub fn of(run: Run) Start {
        if (run.succeeded) return .started;
        return if (run.refusal) |failure| .{ .refused = failure } else .untyped;
    }
};

pub const Effect = union(EffectTag) {
    resolve_target,
    confirm_current,
    reconstruct_sources,
    check_target,
    reobserve,
    snapshot,
    stop,
    await_retirement,
    start,
    verify,
    done: Outcome,
};

pub fn next(facts: Facts, cancelled: bool) Effect {
    const managed = switch (facts.eligibility) {
        .absent => return .{ .done = .not_needed },
        .unsupported => |reason| return .{ .done = .{ .unsupported = reason } },
        .managed => |value| value,
    };
    if (facts.census == .replaced) return .{ .done = .replacement_observed };
    if (cancelled and facts.same_executable == null) return .{ .done = .cancelled };
    if (managed.order == .gt) return .{ .done = .superseded };
    if (!managed.environment_parses) return .{ .done = .{ .unsupported = .of(.configuration_unavailable) } };
    if (facts.target_failed) |step| return .{ .done = .{ .target_unusable = step } };
    const same = facts.same_executable orelse return .resolve_target;
    var running: ?Same = null;
    if (same) running = switch (facts.current orelse return .confirm_current) {
        .unreadable => return .{ .done = .{ .unconfirmed = .verifying } },
        .changed => return .{ .done = .replacement_observed },
        .same => |value| if (value.settings == null) return .{ .done = .{ .already_ready = .{ .instance = value.running.instance, .pid = value.running.pid, .settings_matched = false } } } else value,
    };
    if (!(facts.sources orelse return .reconstruct_sources)) return .{ .done = .{ .unsupported = .of(.configuration_unavailable) } };
    const checked: settings_handoff.Digest = switch (facts.check orelse return .check_target) {
        .cancelled => return .{ .done = .cancelled },
        .unavailable => return .{ .done = .{ .target_unusable = .checking } },
        .refused => |failure| return .{ .done = .{ .refused = .{ .stage = .checking, .failure = failure } } },
        .untyped, .bad_frame => return .{ .done = .{ .unsupported = .of(.target_capability) } },
        .ok => |digest| digest,
    };
    if (running) |same_host| if (std.mem.eql(u8, &same_host.settings.?, &checked)) return .{ .done = .{ .already_ready = .{ .instance = same_host.running.instance, .pid = same_host.running.pid, .settings_matched = true } } };
    if (cancelled and facts.before_stop == null) return .{ .done = .cancelled };
    switch (facts.before_stop orelse return .reobserve) {
        .unreadable => return .{ .done = .{ .unconfirmed = .stopping } },
        .changed => return .{ .done = .replacement_observed },
        .same => {},
    }
    switch (facts.snapshot orelse return .snapshot) {
        .unreadable => return .{ .done = .{ .unconfirmed = .stopping } },
        .changed => return .{ .done = .{ .unsupported = .of(.configuration_unavailable) } },
        .same => {},
    }
    switch (facts.stop orelse return .stop) {
        .failed => return .{ .done = .{ .unconfirmed = .stopping } },
        .instance_changed => return .{ .done = .replacement_observed },
        .done => {},
    }
    if (!(facts.retired orelse return .await_retirement)) return .{ .done = .{ .unconfirmed = .awaiting_retirement } };
    switch (facts.start orelse return .start) {
        .unavailable => return .{ .done = .{ .unconfirmed = .starting } },
        .refused => |failure| return .{ .done = .{ .refused = .{ .stage = .starting, .failure = failure } } },
        .untyped => return .{ .done = .{ .failed = .starting } },
        .started => {},
    }
    return .{ .done = facts.proof orelse return .verify };
}

pub const Identity = struct {
    instance: protocol.InstanceId,
    store: []const u8,

    fn eql(a: Identity, b: Identity) bool {
        return std.mem.eql(u8, &a.instance, &b.instance) and std.mem.eql(u8, a.store, b.store);
    }
};

pub const Probe = struct {
    stopped: Identity,
    checked: settings_handoff.Digest,
    before: ?bool = null,
    status: ?union(enum) {
        unavailable,
        unanswered,
        answered: Identity,
    } = null,
    after: ?bool = null,
    version: ?union(enum) { unknown, order: std.math.Order } = null,
    own: ?union(enum) {
        unavailable,
        incompatible,
        ready: struct { identity: Identity, settings_digest: ?settings_handoff.Digest },
    } = null,
    final: ?union(enum) { differs, same: c_int } = null,
};

pub const Verdict = union(enum) {
    read: enum { before, status, after, version, own, final },
    again,
    done: Outcome,
};

pub fn verdict(probe: Probe) Verdict {
    if (!(probe.before orelse return .{ .read = .before })) return .again;
    const answered = switch (probe.status orelse return .{ .read = .status }) {
        .unavailable => return .{ .done = .{ .unconfirmed = .verifying } },
        .unanswered => return .again,
        .answered => |identity| identity,
    };
    if (!(probe.after orelse return .{ .read = .after })) return .again;
    const order = switch (probe.version orelse return .{ .read = .version }) {
        .unknown => return .{ .done = .{ .unconfirmed = .verifying } },
        .order => |value| value,
    };
    if (order != .eq or std.mem.eql(u8, &answered.instance, &probe.stopped.instance) or
        !std.mem.eql(u8, answered.store, probe.stopped.store)) return .{ .done = .replacement_observed };
    const own = probe.own orelse return .{ .read = .own };
    switch (own) {
        .unavailable => return .again,
        .incompatible => {},
        .ready => |ready| if (!ready.identity.eql(answered)) return .again,
    }
    const pid = switch (probe.final orelse return .{ .read = .final }) {
        .differs => return .again,
        .same => |value| value,
    };
    if (own == .incompatible) return .{ .done = .{ .client_incompatible = pid } };
    const digest = own.ready.settings_digest;
    return .{ .done = .{ .ready = .{
        .instance = answered.instance,
        .pid = pid,
        .settings_matched = digest != null and std.mem.eql(u8, &digest.?, &probe.checked),
    } } };
}

pub const Process = struct { pid: c_int, started: u64 };

pub const Retirement = struct {
    stopped: Process,
    known: Known = .start,

    pub const Peer = union(enum) { unreadable, serving: Process };

    pub const Known = union(enum) {
        start,
        process_gone: bool,
        lease_released: bool,
        peer: Peer,
    };

    pub const Step = union(enum) {
        read: enum { process, lease, peer },
        retired,
        again,
    };

    pub fn step(self: Retirement) Step {
        return switch (self.known) {
            .start => .{ .read = .process },
            .process_gone => |gone| if (gone) .{ .read = .lease } else .again,
            .lease_released => |released| if (released) .retired else .{ .read = .peer },
            .peer => |peer| switch (peer) {
                .unreadable => .again,
                .serving => |serving| if (std.meta.eql(serving, self.stopped)) .again else .retired,
            },
        };
    }
};

test "a stopped Host retires once its process is gone and its lease is released or another process serves the Store" {
    const stopped: Process = .{ .pid = 41, .started = 7 };
    const Row = struct { known: Retirement.Known, want: Retirement.Step };
    for ([_]Row{
        .{ .known = .start, .want = .{ .read = .process } },
        .{ .known = .{ .process_gone = false }, .want = .again },
        .{ .known = .{ .process_gone = true }, .want = .{ .read = .lease } },
        .{ .known = .{ .lease_released = true }, .want = .retired },
        .{ .known = .{ .lease_released = false }, .want = .{ .read = .peer } },
        .{ .known = .{ .peer = .unreadable }, .want = .again },
        .{ .known = .{ .peer = .{ .serving = stopped } }, .want = .again },
        .{ .known = .{ .peer = .{ .serving = .{ .pid = 42, .started = 7 } } }, .want = .retired },
        .{ .known = .{ .peer = .{ .serving = .{ .pid = 41, .started = 8 } } }, .want = .retired },
    }) |row| try std.testing.expectEqual(row.want, (Retirement{ .stopped = stopped, .known = row.known }).step());
}

pub const Category = enum { restarted, current, skipped, failed };

pub const Counts = struct {
    restarted: usize = 0,
    current: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    unresolved: usize = 0,
    batch_failure: ?BatchFailure = null,

    pub fn hosts(self: Counts) usize {
        return self.restarted + self.current + self.skipped + self.failed;
    }

    pub fn hasFailures(self: Counts) bool {
        return self.failed != 0 or self.unresolved != 0 or self.batch_failure != null;
    }

    pub fn add(self: *Counts, kind: Category) void {
        switch (kind) {
            .restarted => self.restarted += 1,
            .current => self.current += 1,
            .skipped => self.skipped += 1,
            .failed => self.failed += 1,
        }
    }
};

pub fn words(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .not_needed => "no longer running",
        .superseded => "newer build already running",
        .already_ready => |running| if (running.settings_matched) "already on selected build" else "settings not verified",
        .ready => "restarted",
        .client_incompatible => "restarted; client incompatible",
        .unsupported => |held| switch (held.limitation) {
            .inaccessible => "Host inaccessible",
            .incompatible => "Host protocol unsupported",
            .ownership_status => "Host status unavailable",
            .ownership_observation => "Host observation failed",
            .ownership_directory_unavailable => "Host directory unavailable",
            .ownership_directory_mismatch => "Host directories differ",
            .ownership_confirmation => "Host identity unconfirmed",
            .application_owned => "application-owned Host",
            .configuration_unavailable => "launch configuration unavailable",
            .target_capability => "target cannot check restart",
            .not_start_eligible => "not eligible to start",
        },
        .replacement_observed => "replacement Host observed",
        .cancelled => "activation cancelled",
        .faulted => |fault| if (fault.effect.stage()) |stage| words(.{ .unconfirmed = stage }) else "handover failed",
        .target_unusable => |step| switch (step) {
            .resolving => "target resolution failed",
            .checking => "target check failed",
        },
        .refused => |refusal| switch (refusal.stage) {
            .checking => "settings refused",
            .starting => "refused to start",
        },
        .failed => |stage| switch (stage) {
            .stopping => "stop failed",
            .awaiting_retirement => "retire failed",
            .starting => "start failed",
            .verifying => "verify failed",
        },
        .unconfirmed => |stage| switch (stage) {
            .stopping => "stop unconfirmed",
            .awaiting_retirement => "retire unconfirmed",
            .starting => "start unconfirmed",
            .verifying => "verify unconfirmed",
        },
    };
}

pub fn selectedCategory(selected: Selected) Category {
    return switch (selected) {
        .outcome => |outcome| category(outcome),
        .failed => .failed,
    };
}

pub fn category(outcome: Outcome) Category {
    return switch (outcome) {
        .ready, .client_incompatible => .restarted,
        .already_ready => .current,
        .superseded, .not_needed, .unsupported => .skipped,
        .replacement_observed, .cancelled, .faulted, .target_unusable, .failed, .unconfirmed, .refused => .failed,
    };
}

pub fn guides(outcome: Outcome) bool {
    return switch (outcome) {
        .unsupported, .replacement_observed, .cancelled, .faulted, .target_unusable, .failed, .unconfirmed, .refused => true,
        .not_needed, .superseded, .already_ready, .ready, .client_incompatible => false,
    };
}

fn selectedGuides(selected: Selected) bool {
    return switch (selected) {
        .outcome => |outcome| guides(outcome),
        .failed => true,
    };
}

pub fn clientSafe(outcome: Outcome) bool {
    return switch (outcome) {
        .client_incompatible, .unconfirmed, .failed, .replacement_observed, .refused => false,
        .faulted => |fault| fault.effect.stage() == null,
        .not_needed, .superseded, .already_ready, .ready, .unsupported, .cancelled, .target_unusable => true,
    };
}

pub const EntryStage = enum { discovery, observation, selection };

pub const EntryFailure = struct {
    stage: EntryStage,
    cause: protocol.Bounded(64),

    pub fn of(stage: EntryStage, err: anyerror) EntryFailure {
        return .{ .stage = stage, .cause = protocol.Bounded(64).from(@errorName(err)) catch unreachable };
    }
};

pub const Selected = union(enum) {
    outcome: Outcome,
    failed: EntryFailure,

    pub fn attachment(self: Selected) union(enum) { refused, fresh, instance: protocol.InstanceId } {
        if (self == .failed) return .refused;
        return switch (self.outcome) {
            .ready, .already_ready => |host| if (host.settings_matched) .{ .instance = host.instance } else .refused,
            .not_needed => .fresh,
            else => .refused,
        };
    }
};

pub fn selectedWords(selected: Selected) []const u8 {
    return switch (selected) {
        .outcome => |outcome| if (outcome == .ready and !outcome.ready.settings_matched) "settings not verified" else words(outcome),
        .failed => |failure| switch (failure.stage) {
            .discovery => "sources unreadable",
            .observation => "observation failed",
            .selection => "build unverified",
        },
    };
}

pub fn selectedClientSafe(selected: Selected) bool {
    return switch (selected) {
        .outcome => |outcome| clientSafe(outcome),
        .failed => false,
    };
}

pub const Line = struct {
    place: enum { own, other, unverified_store, unlocated },
    state: union(enum) { outcome: Outcome, failed: EntryFailure },
};

pub const BatchFailure = enum { cancelled, other };

pub const GuidanceScope = enum { none, other_stores, local_or_unknown };

pub const Summary = struct {
    counts: Counts,
    guidance: GuidanceScope,
    own: Selected,

    pub fn leavesOwn(self: Summary) bool {
        return selectedGuides(self.own);
    }
};

pub const Tally = struct {
    counts: Counts = .{},
    guidance: GuidanceScope = .none,
    own: ?Selected = null,
    unlocated: bool = false,

    pub fn add(self: *Tally, line: Line) void {
        const selected: Selected = switch (line.state) {
            .outcome => |value| .{ .outcome = value },
            .failed => |failure| .{ .failed = failure },
        };
        if (selected == .failed and selected.failed.stage == .discovery) {
            self.counts.unresolved += 1;
        } else self.counts.add(selectedCategory(selected));
        if (selectedGuides(selected)) switch (line.place) {
            .own, .unverified_store, .unlocated => self.guidance = .local_or_unknown,
            .other => if (self.guidance == .none) {
                self.guidance = .other_stores;
            },
        };
        switch (line.place) {
            .own => if (self.own == null) {
                self.own = selected;
            },
            .other, .unverified_store => {},
            .unlocated => self.unlocated = true,
        }
    }

    pub fn finish(self: Tally, failure: ?BatchFailure) Summary {
        var counts = self.counts;
        counts.batch_failure = failure;
        return .{
            .counts = counts,
            .guidance = if (failure == null) self.guidance else .local_or_unknown,
            .own = self.own orelse .{ .outcome = if (failure == .cancelled)
                .cancelled
            else if (self.unlocated or failure != null)
                .{ .unconfirmed = .verifying }
            else
                .not_needed },
        };
    }
};

const sh60 = struct {
    const Row = struct { outcome: Outcome, category: Category, guides: bool, safe: bool };
    const fault_cause = protocol.Bounded(64).from("TypedFault") catch unreachable;
    const failure = start_report.Failure.init(.settings_invalid, "typed refusal");
    const rows = [_]Row{
        .{ .outcome = .not_needed, .category = .skipped, .guides = false, .safe = true },
        .{ .outcome = .superseded, .category = .skipped, .guides = false, .safe = true },
        .{ .outcome = .{ .already_ready = .{ .instance = @splat(1), .pid = 42, .settings_matched = false } }, .category = .current, .guides = false, .safe = true },
        .{ .outcome = .{ .ready = .{ .instance = @splat(2), .pid = 43, .settings_matched = true } }, .category = .restarted, .guides = false, .safe = true },
        .{ .outcome = .{ .client_incompatible = 44 }, .category = .restarted, .guides = false, .safe = false },
        .{ .outcome = .{ .unsupported = .of(.inaccessible) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.incompatible) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.ownership_status) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.ownership_observation) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.ownership_directory_unavailable) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.ownership_directory_mismatch) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.ownership_confirmation) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.application_owned) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.configuration_unavailable) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .{ .unsupported = .of(.target_capability) }, .category = .skipped, .guides = true, .safe = true },
        .{ .outcome = .replacement_observed, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .cancelled, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .resolve_target, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .confirm_current, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .reconstruct_sources, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .check_target, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .reobserve, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .snapshot, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .faulted = .{ .effect = .stop, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .faulted = .{ .effect = .await_retirement, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .faulted = .{ .effect = .start, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .faulted = .{ .effect = .verify, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .faulted = .{ .effect = .done, .cause = fault_cause } }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .target_unusable = .resolving }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .target_unusable = .checking }, .category = .failed, .guides = true, .safe = true },
        .{ .outcome = .{ .refused = .{ .stage = .checking, .failure = failure } }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .refused = .{ .stage = .starting, .failure = failure } }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .failed = .stopping }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .failed = .awaiting_retirement }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .failed = .starting }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .failed = .verifying }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .unconfirmed = .stopping }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .unconfirmed = .awaiting_retirement }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .unconfirmed = .starting }, .category = .failed, .guides = true, .safe = false },
        .{ .outcome = .{ .unconfirmed = .verifying }, .category = .failed, .guides = true, .safe = false },
    };

    const entry_failure: EntryFailure = .of(.observation, error.OutOfMemory);

    fn expectSummary(expected: struct { failure: ?BatchFailure = null, restarted: usize = 0, current: usize = 0, skipped: usize = 0, failed: usize = 0, guidance: GuidanceScope, own: Selected, safe: bool }, actual: Summary) !void {
        try std.testing.expectEqual(expected.restarted, actual.counts.restarted);
        try std.testing.expectEqual(expected.current, actual.counts.current);
        try std.testing.expectEqual(expected.skipped, actual.counts.skipped);
        try std.testing.expectEqual(expected.failed, actual.counts.failed);
        try std.testing.expectEqual(expected.failure, actual.counts.batch_failure);
        try std.testing.expectEqual(expected.guidance, actual.guidance);
        try std.testing.expectEqual(std.meta.activeTag(expected.own), std.meta.activeTag(actual.own));
        switch (expected.own) {
            .outcome => |outcome| try std.testing.expect(std.meta.eql(outcome, actual.own.outcome)),
            .failed => |entry| {
                try std.testing.expectEqual(entry.stage, actual.own.failed.stage);
                try std.testing.expectEqualStrings(entry.cause.slice(), actual.own.failed.cause.slice());
            },
        }
        try std.testing.expectEqual(expected.safe, selectedClientSafe(actual.own));
    }
};

test "SH-69 every outcome counts once and only the client's own Store decides its safety" {
    var covered: std.EnumSet(std.meta.Tag(Outcome)) = .empty;
    for (sh60.rows) |row| {
        covered.insert(std.meta.activeTag(row.outcome));
        try std.testing.expectEqual(row.category, category(row.outcome));
        try std.testing.expectEqual(row.guides, guides(row.outcome));
        try std.testing.expectEqual(row.safe, clientSafe(row.outcome));
    }
    try std.testing.expectEqual(std.meta.tags(std.meta.Tag(Outcome)).len, covered.count());

    const failures = [_]?BatchFailure{ null, .cancelled, .other };
    for (0..sh60.rows.len + 1) |index| {
        const row: ?sh60.Row = if (index < sh60.rows.len) sh60.rows[index] else null;
        for (std.enums.values(@FieldType(Line, "place"))) |place| for (failures) |failure| {
            var tally: Tally = .{};
            tally.add(.{ .place = place, .state = if (row) |value| .{ .outcome = value.outcome } else .{ .failed = sh60.entry_failure } });
            const own: Selected = if (place == .own)
                (if (row) |value| .{ .outcome = value.outcome } else .{ .failed = sh60.entry_failure })
            else if (failure == .cancelled)
                .{ .outcome = .cancelled }
            else if (place == .unlocated or failure != null)
                .{ .outcome = .{ .unconfirmed = .verifying } }
            else
                .{ .outcome = .not_needed };
            const own_safe = selectedClientSafe(own);
            const kind: Category = if (row) |value| value.category else .failed;
            try sh60.expectSummary(.{
                .restarted = @intFromBool(kind == .restarted),
                .current = @intFromBool(kind == .current),
                .skipped = @intFromBool(kind == .skipped),
                .failed = @intFromBool(kind == .failed),
                .failure = failure,
                .guidance = if (failure != null) .local_or_unknown else if (row == null or row.?.guides) switch (place) {
                    .own, .unverified_store, .unlocated => .local_or_unknown,
                    .other => .other_stores,
                } else .none,
                .own = own,
                .safe = own_safe,
            }, tally.finish(failure));
        };
    }

    const ready: Outcome = .{ .ready = .{ .instance = @splat(1), .pid = 42, .settings_matched = true } };
    const unrelated: Line = .{ .place = .other, .state = .{ .outcome = .{ .unsupported = .of(.application_owned) } } };
    for ([_]@FieldType(Line, "place"){ .own, .unverified_store, .unlocated }) |place| {
        const concern: Line = .{ .place = place, .state = .{ .failed = sh60.entry_failure } };
        for ([_][2]Line{ .{ unrelated, concern }, .{ concern, unrelated } }) |lines| {
            var tally: Tally = .{};
            tally.add(.{ .place = .own, .state = .{ .outcome = ready } });
            for (lines) |line| tally.add(line);
            try sh60.expectSummary(.{
                .restarted = 1,
                .skipped = 1,
                .failed = 1,
                .guidance = .local_or_unknown,
                .own = .{ .outcome = ready },
                .safe = true,
            }, tally.finish(null));
        }
    }
    const Batch = struct { lines: []const Line, failure: ?BatchFailure = null, restarted: usize = 0, current: usize = 0, skipped: usize = 0, failed: usize = 0, guidance: GuidanceScope, own: Selected, safe: bool };
    const failed_own: Selected = .{ .failed = sh60.entry_failure };
    for ([_]Batch{
        .{ .lines = &.{}, .guidance = .none, .own = .{ .outcome = .not_needed }, .safe = true },
        .{ .lines = &.{}, .failure = .other, .guidance = .local_or_unknown, .own = .{ .outcome = .{ .unconfirmed = .verifying } }, .safe = false },
        .{ .lines = &.{}, .failure = .cancelled, .guidance = .local_or_unknown, .own = .{ .outcome = .cancelled }, .safe = true },
        .{ .lines = &.{
            .{ .place = .other, .state = .{ .outcome = .{ .client_incompatible = 123 } } },
            .{ .place = .own, .state = .{ .outcome = ready } },
        }, .restarted = 2, .guidance = .none, .own = .{ .outcome = ready }, .safe = true },
        .{ .lines = &.{
            .{ .place = .other, .state = .{ .outcome = .{ .failed = .starting } } },
            .{ .place = .own, .state = .{ .outcome = ready } },
        }, .restarted = 1, .failed = 1, .guidance = .other_stores, .own = .{ .outcome = ready }, .safe = true },
        .{ .lines = &.{
            .{ .place = .unlocated, .state = .{ .failed = sh60.entry_failure } },
            .{ .place = .own, .state = .{ .outcome = ready } },
        }, .restarted = 1, .failed = 1, .guidance = .local_or_unknown, .own = .{ .outcome = ready }, .safe = true },
        .{ .lines = &.{
            .{ .place = .unlocated, .state = .{ .failed = sh60.entry_failure } },
        }, .failed = 1, .guidance = .local_or_unknown, .own = .{ .outcome = .{ .unconfirmed = .verifying } }, .safe = false },
        .{ .lines = &.{
            .{ .place = .own, .state = .{ .failed = sh60.entry_failure } },
            .{ .place = .own, .state = .{ .outcome = ready } },
        }, .failed = 1, .restarted = 1, .guidance = .local_or_unknown, .own = failed_own, .safe = false },
        .{ .lines = &.{
            .{ .place = .own, .state = .{ .outcome = ready } },
            .{ .place = .own, .state = .{ .outcome = .{ .client_incompatible = 7 } } },
            .{ .place = .other, .state = .{ .outcome = .{ .unsupported = .of(.application_owned) } } },
            .{ .place = .other, .state = .{ .outcome = .{ .already_ready = .{ .instance = @splat(3), .pid = 9, .settings_matched = false } } } },
        }, .restarted = 2, .current = 1, .skipped = 1, .guidance = .other_stores, .own = .{ .outcome = ready }, .safe = true },
        .{ .lines = &.{
            .{ .place = .own, .state = .{ .failed = sh60.entry_failure } },
            .{ .place = .own, .state = .{ .outcome = ready } },
        }, .failure = .cancelled, .restarted = 1, .failed = 1, .guidance = .local_or_unknown, .own = failed_own, .safe = false },
    }) |batch| {
        var tally: Tally = .{};
        for (batch.lines) |line| tally.add(line);
        try sh60.expectSummary(.{
            .restarted = batch.restarted,
            .current = batch.current,
            .skipped = batch.skipped,
            .failed = batch.failed,
            .failure = batch.failure,
            .guidance = batch.guidance,
            .own = batch.own,
            .safe = batch.safe,
        }, tally.finish(batch.failure));
    }
}

test "SH-49 a running Host is offered for restart only when every observation holds" {
    const Status = Child(@FieldType(Seen, "status"));
    const Directory = Child(@FieldType(Seen, "directory"));
    const flags = [_]?bool{ null, false, true };
    var count: usize = 0;
    for ([_]?Status{ null, .unavailable, .owned_unavailable, .access_failure, .incompatible, .ready }) |status| for (flags) |observed| for (flags) |snapshot| for (flags) |managed| for (flags) |environment| for (flags) |sources| for ([_]?Directory{ null, .unavailable, .mismatch, .same }) |directory| for (flags) |confirmed| {
        const seen: Seen = .{ .status = status, .observed = observed, .snapshot = snapshot, .managed = managed, .environment = environment, .sources = sources, .directory = directory, .confirmed = confirmed };
        const expected: Eligibility = expected: {
            const Read = @FieldType(Eligibility, "read");
            const s = status orelse break :expected .{ .read = .status };
            if (s == .unavailable) break :expected .absent;
            if (s == .owned_unavailable) break :expected .{ .unsupported = .ownership_status };
            if (s == .access_failure) break :expected .{ .unsupported = .inaccessible };
            const reads = [_]struct { value: ?bool, read: Read, limitation: Limitation }{
                .{ .value = observed, .read = .observe, .limitation = .ownership_observation },
                .{ .value = snapshot, .read = .snapshot, .limitation = .configuration_unavailable },
                .{ .value = managed, .read = .version, .limitation = .application_owned },
                .{ .value = environment, .read = .environment, .limitation = .configuration_unavailable },
                .{ .value = sources, .read = .sources, .limitation = .configuration_unavailable },
            };
            for (reads) |row| {
                const value = row.value orelse break :expected .{ .read = row.read };
                if (!value) break :expected .{ .unsupported = row.limitation };
            }
            const d = directory orelse break :expected .{ .read = .directory };
            if (d == .unavailable) break :expected .{ .unsupported = .ownership_directory_unavailable };
            if (d == .mismatch) break :expected .{ .unsupported = .ownership_directory_mismatch };
            const c = confirmed orelse break :expected .{ .read = .confirm };
            break :expected if (c) .managed else .{ .unsupported = .ownership_confirmation };
        };
        const actual = eligibility(seen);
        try std.testing.expect(std.meta.eql(expected, actual));
        try std.testing.expectEqual(status != null and (status.? == .incompatible or status.? == .ready) and observed == true and snapshot == true and
            managed == true and environment == true and sources == true and directory == .same and confirmed == true, actual == .managed);
        count += 1;
    };
    try std.testing.expectEqual(6 * 3 * 3 * 3 * 3 * 3 * 4 * 3, count);
}

const fixture = struct {
    const Managed = @FieldType(@FieldType(Facts, "eligibility"), "managed");
    const Current = Child(@FieldType(Facts, "current"));
    const Check = Child(@FieldType(Facts, "check"));
    const Stop = Child(@FieldType(Facts, "stop"));
    const Start = Child(@FieldType(Facts, "start"));
    const refusal = start_report.Failure.init(.settings_invalid, "typed refusal");
    const running: Running = .{ .instance = @splat(5), .pid = 55 };
    const digest: settings_handoff.Digest = @splat('c');
    const readings = [_]?Reading{ null, .unreadable, .changed, .same };
    const flags = [_]?bool{ null, false, true };

    fn expectEffect(expected: Effect, actual: Effect) !void {
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
        if (expected == .done) {
            try std.testing.expectEqual(std.meta.activeTag(expected.done), std.meta.activeTag(actual.done));
            if (expected.done == .refused) {
                const wanted = expected.done.refused;
                const received = actual.done.refused;
                try std.testing.expectEqual(wanted.stage, received.stage);
                try std.testing.expectEqual(wanted.failure.code, received.failure.code);
                return std.testing.expectEqualStrings(wanted.failure.message.slice(), received.failure.message.slice());
            }
        }
        try std.testing.expect(std.meta.eql(expected, actual));
    }

    fn checked() Facts {
        return .{
            .eligibility = .{ .managed = .{ .order = .lt, .environment_parses = true } },
            .same_executable = false,
            .sources = true,
            .check = .{ .ok = digest },
            .before_stop = .same,
            .snapshot = .same,
        };
    }
};

test "SH-24 a stop is asked for only after every check before it holds" {
    const Eligibility_ = @FieldType(Facts, "eligibility");
    var eligibilities: [1 + std.enums.values(Limitation).len + 6]Eligibility_ = undefined;
    eligibilities[0] = .absent;
    for (std.enums.values(Limitation), 1..) |reason, index| eligibilities[index] = .{ .unsupported = .because(reason, @tagName(reason)) };
    var index: usize = 1 + std.enums.values(Limitation).len;
    for ([_]std.math.Order{ .lt, .eq, .gt }) |order| for ([_]bool{ false, true }) |parses| {
        eligibilities[index] = .{ .managed = .{ .order = order, .environment_parses = parses } };
        index += 1;
    };
    const digests = [_]settings_handoff.Digest{ @splat('a'), @splat('b') };
    const checks = [_]?fixture.Check{ null, .cancelled, .unavailable, .{ .refused = fixture.refusal }, .untyped, .bad_frame, .{ .ok = digests[0] }, .{ .ok = digests[1] } };
    const currents = [_]?fixture.Current{
        null,
        .unreadable,
        .changed,
        .{ .same = .{ .running = fixture.running, .settings = null } },
        .{ .same = .{ .running = fixture.running, .settings = digests[0] } },
        .{ .same = .{ .running = fixture.running, .settings = digests[1] } },
    };
    var stops: usize = 0;
    var count: usize = 0;
    const target_failures = [_]?TargetStep{ null, .resolving, .checking };
    for (eligibilities) |eligible| for ([_]@FieldType(Facts, "census"){ .same, .replaced }) |census| for ([_]bool{ false, true }) |cancelled|
        for (target_failures) |target_failed| for (fixture.flags) |same_executable| for (currents) |current| for (fixture.flags) |sources|
            for (checks) |check| for (fixture.readings) |before_stop| for (fixture.readings) |snapshot| {
                const facts: Facts = .{ .eligibility = eligible, .census = census, .target_failed = target_failed, .same_executable = same_executable, .current = current, .sources = sources, .check = check, .before_stop = before_stop, .snapshot = snapshot };
                const expected: Effect = expected: {
                    const managed = switch (eligible) {
                        .absent => break :expected .{ .done = .not_needed },
                        .unsupported => |reason| break :expected .{ .done = .{ .unsupported = reason } },
                        .managed => |value| value,
                    };
                    if (census == .replaced) break :expected .{ .done = .replacement_observed };
                    if (cancelled and same_executable == null) break :expected .{ .done = .cancelled };
                    if (managed.order == .gt) break :expected .{ .done = .superseded };
                    if (!managed.environment_parses) break :expected .{ .done = .{ .unsupported = .of(.configuration_unavailable) } };
                    if (target_failed) |step| break :expected .{ .done = .{ .target_unusable = step } };
                    const same = same_executable orelse break :expected .resolve_target;
                    var running_same: ?@FieldType(fixture.Current, "same") = null;
                    if (same) running_same = switch (current orelse break :expected .confirm_current) {
                        .unreadable => break :expected .{ .done = .{ .unconfirmed = .verifying } },
                        .changed => break :expected .{ .done = .replacement_observed },
                        .same => |value| if (value.settings == null) break :expected .{ .done = .{ .already_ready = .{ .instance = value.running.instance, .pid = value.running.pid, .settings_matched = false } } } else value,
                    };
                    if (!(sources orelse break :expected .reconstruct_sources)) break :expected .{ .done = .{ .unsupported = .of(.configuration_unavailable) } };
                    const checked_digest: settings_handoff.Digest = switch (check orelse break :expected .check_target) {
                        .cancelled => break :expected .{ .done = .cancelled },
                        .unavailable => break :expected .{ .done = .{ .target_unusable = .checking } },
                        .refused => break :expected .{ .done = .{ .refused = .{ .stage = .checking, .failure = fixture.refusal } } },
                        .untyped, .bad_frame => break :expected .{ .done = .{ .unsupported = .of(.target_capability) } },
                        .ok => |digest| digest,
                    };
                    if (running_same) |value| if (value.settings) |settings| {
                        if (std.mem.eql(u8, &settings, &checked_digest)) break :expected .{ .done = .{ .already_ready = .{ .instance = value.running.instance, .pid = value.running.pid, .settings_matched = true } } };
                    };
                    if (cancelled and before_stop == null) break :expected .{ .done = .cancelled };
                    switch (before_stop orelse break :expected .reobserve) {
                        .unreadable => break :expected .{ .done = .{ .unconfirmed = .stopping } },
                        .changed => break :expected .{ .done = .replacement_observed },
                        .same => {},
                    }
                    switch (snapshot orelse break :expected .snapshot) {
                        .unreadable => break :expected .{ .done = .{ .unconfirmed = .stopping } },
                        .changed => break :expected .{ .done = .{ .unsupported = .of(.configuration_unavailable) } },
                        .same => {},
                    }
                    break :expected .stop;
                };
                const actual = next(facts, cancelled);
                try fixture.expectEffect(expected, actual);
                const running_settings: ?settings_handoff.Digest = if (current) |value| switch (value) {
                    .same => |same_value| same_value.settings,
                    else => null,
                } else null;
                const checked_settings: ?settings_handoff.Digest = if (check) |value| switch (value) {
                    .ok => |digest| digest,
                    else => null,
                } else null;
                const unchanged = running_settings != null and checked_settings != null and std.mem.eql(u8, &running_settings.?, &checked_settings.?);
                const restarts = same_executable == false or (same_executable == true and running_settings != null and !unchanged);
                const holds = eligible == .managed and eligible.managed.order != .gt and eligible.managed.environment_parses and census == .same and
                    target_failed == null and restarts and sources == true and check != null and check.? == .ok and
                    before_stop == .same and snapshot == .same;
                try std.testing.expectEqual(holds, actual == .stop);
                if (actual == .done) switch (actual.done) {
                    .failed => unreachable,
                    .unconfirmed => |stage| try std.testing.expect(stage == .stopping or stage == .verifying),
                    .refused => |refused| try std.testing.expectEqual(.checking, refused.stage),
                    else => {},
                };
                stops += @intFromBool(holds);
                count += 1;
            };
    try std.testing.expectEqual(eligibilities.len * 2 * 2 * target_failures.len * 3 * currents.len * 3 * checks.len * 4 * 4, count);
    try std.testing.expectEqual(2 * 2 * (currents.len * 2 + 2), stops);
}

test "SH-81 after the stop every ending names a stage" {
    const proofs = [_]?Outcome{ null, .{ .ready = .{ .instance = fixture.running.instance, .pid = fixture.running.pid, .settings_matched = true } }, .{ .client_incompatible = 9 }, .replacement_observed, .{ .unconfirmed = .verifying } };
    const starts = [_]?fixture.Start{ null, .unavailable, .{ .refused = fixture.refusal }, .untyped, .started };
    var count: usize = 0;
    for ([_]fixture.Stop{ .failed, .instance_changed, .done }) |stop| for (fixture.flags) |retired| for (starts) |start| for (proofs) |proof| {
        var facts = fixture.checked();
        facts.stop = stop;
        facts.retired = retired;
        facts.start = start;
        facts.proof = proof;
        const expected: Effect = switch (stop) {
            .failed => .{ .done = .{ .unconfirmed = .stopping } },
            .instance_changed => .{ .done = .replacement_observed },
            .done => if (retired) |value| (if (!value) .{ .done = .{ .unconfirmed = .awaiting_retirement } } else if (start) |value_start| switch (value_start) {
                .unavailable => .{ .done = .{ .unconfirmed = .starting } },
                .refused => .{ .done = .{ .refused = .{ .stage = .starting, .failure = fixture.refusal } } },
                .untyped => .{ .done = .{ .failed = .starting } },
                .started => if (proof) |value_proof| .{ .done = value_proof } else .verify,
            } else .start) else .await_retirement,
        };
        for ([_]bool{ false, true }) |cancelled| {
            const actual = next(facts, cancelled);
            try fixture.expectEffect(expected, actual);
            if (actual == .done) switch (actual.done) {
                .cancelled, .unsupported, .not_needed, .superseded, .already_ready, .target_unusable => return error.TestUnexpectedResult,
                .faulted => return error.TestUnexpectedResult,
                .unconfirmed, .failed => {},
                .refused => |refused| try std.testing.expectEqual(.starting, refused.stage),
                .ready, .client_incompatible, .replacement_observed => {},
            };
            count += 1;
        }
    };
    try std.testing.expectEqual(3 * 3 * starts.len * proofs.len * 2, count);
    try fixture.expectEffect(.stop, next(fixture.checked(), true));
}

test "SH-80 only complete proof makes a replacement ready" {
    const stopped: Identity = .{ .instance = @splat(1), .store = "database-wire-identity" };
    const replacement: Identity = .{ .instance = @splat(2), .store = "database-wire-identity" };
    const Status = Child(@FieldType(Probe, "status"));
    const Version = Child(@FieldType(Probe, "version"));
    const Own = Child(@FieldType(Probe, "own"));
    const Final = Child(@FieldType(Probe, "final"));
    const old_instance: Identity = .{ .instance = stopped.instance, .store = replacement.store };
    const other_store: Identity = .{ .instance = replacement.instance, .store = "other-store" };
    const statuses = [_]?Status{ null, .unavailable, .unanswered, .{ .answered = replacement }, .{ .answered = old_instance }, .{ .answered = other_store } };
    const versions = [_]?Version{ null, .unknown, .{ .order = .lt }, .{ .order = .eq }, .{ .order = .gt } };
    const matching: Own = .{ .ready = .{ .identity = replacement, .settings_digest = fixture.digest } };
    var different = matching;
    different.ready.settings_digest.?[31] ^= 1;
    const missing: Own = .{ .ready = .{ .identity = replacement, .settings_digest = null } };
    const previous: Own = .{ .ready = .{ .identity = old_instance, .settings_digest = fixture.digest } };
    const owns = [_]?Own{ null, .unavailable, .incompatible, matching, different, missing, previous, .{ .ready = .{ .identity = other_store, .settings_digest = fixture.digest } } };
    const finals = [_]?Final{ null, .differs, .{ .same = 77 } };
    var proven: usize = 0;
    var count: usize = 0;
    for (fixture.flags) |before| for (statuses) |status| for (fixture.flags) |after| for (versions) |version| for (owns) |own| for (finals) |final| {
        const probe: Probe = .{ .stopped = stopped, .checked = fixture.digest, .before = before, .status = status, .after = after, .version = version, .own = own, .final = final };
        const expected: Verdict = expected: {
            if (!(before orelse break :expected .{ .read = .before })) break :expected .again;
            const answered = switch (status orelse break :expected .{ .read = .status }) {
                .unavailable => break :expected .{ .done = .{ .unconfirmed = .verifying } },
                .unanswered => break :expected .again,
                .answered => |identity| identity,
            };
            if (!(after orelse break :expected .{ .read = .after })) break :expected .again;
            const v = version orelse break :expected .{ .read = .version };
            if (v == .unknown) break :expected .{ .done = .{ .unconfirmed = .verifying } };
            if (v.order != .eq or !std.mem.eql(u8, answered.store, "database-wire-identity") or answered.instance[0] != 2)
                break :expected .{ .done = .replacement_observed };
            const o = own orelse break :expected .{ .read = .own };
            const agrees = switch (o) {
                .unavailable => false,
                .incompatible => true,
                .ready => |ready| ready.identity.instance[0] == 2 and std.mem.eql(u8, ready.identity.store, "database-wire-identity"),
            };
            if (!agrees) break :expected .again;
            const f = final orelse break :expected .{ .read = .final };
            if (f == .differs) break :expected .again;
            break :expected .{ .done = if (o == .incompatible) .{ .client_incompatible = 77 } else .{ .ready = .{ .instance = replacement.instance, .pid = 77, .settings_matched = std.meta.eql(o, matching) } } };
        };
        const actual = verdict(probe);
        if (!std.meta.eql(expected, actual)) {
            std.debug.print("expected {any}, found {any}\n", .{ expected, actual });
            return error.TestExpectedEqual;
        }
        const complete = before == true and status != null and status.? == .answered and status.?.answered.instance[0] == 2 and
            std.mem.eql(u8, status.?.answered.store, stopped.store) and after == true and
            version != null and version.? == .order and version.?.order == .eq and own != null and
            (own.? == .incompatible or (own.? == .ready and own.?.ready.identity.eql(replacement))) and
            final != null and final.? == .same;
        try std.testing.expectEqual(complete, actual == .done and (actual.done == .ready or actual.done == .client_incompatible));
        proven += @intFromBool(complete);
        count += 1;
    };
    try std.testing.expectEqual(3 * statuses.len * 3 * versions.len * owns.len * finals.len, count);
    try std.testing.expectEqual(4, proven);

    const proof: Probe = .{ .stopped = stopped, .checked = fixture.digest, .before = true, .status = .{ .answered = replacement }, .after = true, .version = .{ .order = .eq }, .own = matching, .final = .{ .same = 8 } };
    try std.testing.expect(std.meta.eql(Verdict{ .done = .{ .ready = .{ .instance = replacement.instance, .pid = 8, .settings_matched = true } } }, verdict(proof)));
    const unmatched: Verdict = .{ .done = .{ .ready = .{ .instance = replacement.instance, .pid = 8, .settings_matched = false } } };
    for ([_]struct { probe: Probe, expected: Verdict }{
        .{ .probe = with(proof, "own", .incompatible), .expected = .{ .done = .{ .client_incompatible = 8 } } },
        .{ .probe = with(proof, "own", .unavailable), .expected = .again },
        .{ .probe = with(proof, "own", previous), .expected = .again },
        .{ .probe = with(proof, "own", different), .expected = unmatched },
        .{ .probe = with(proof, "own", missing), .expected = unmatched },
        .{ .probe = with(proof, "status", .{ .answered = old_instance }), .expected = .{ .done = .replacement_observed } },
        .{ .probe = with(proof, "status", .{ .answered = other_store }), .expected = .{ .done = .replacement_observed } },
        .{ .probe = with(proof, "version", .{ .order = .lt }), .expected = .{ .done = .replacement_observed } },
        .{ .probe = with(proof, "version", .unknown), .expected = .{ .done = .{ .unconfirmed = .verifying } } },
    }) |case| try std.testing.expect(std.meta.eql(case.expected, verdict(case.probe)));
}

fn Child(comptime Optional: type) type {
    return @typeInfo(Optional).optional.child;
}

fn with(probe: Probe, comptime name: []const u8, value: Child(@FieldType(Probe, name))) Probe {
    var result = probe;
    @field(result, name) = value;
    return result;
}

test "a finished check or start says what its child run reported" {
    const gpa = std.testing.allocator;
    const settings = try gpa.create(@import("host_settings.zig").Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var frozen_failure: start_report.Failure = undefined;
    var frame = try settings_handoff.freeze(gpa, "/host", settings, .automatic, &frozen_failure);
    defer frame.deinit(gpa);
    const refused: start_report.Failure = .init(.store_locked, "locked");

    const Case = struct { run: Run, check: std.meta.Tag(Check), start: std.meta.Tag(Start) };
    const cases = [_]Case{
        .{ .run = .{ .succeeded = true, .stdout = frame.bytes }, .check = .ok, .start = .started },
        .{ .run = .{ .succeeded = true }, .check = .bad_frame, .start = .started },
        .{ .run = .{ .succeeded = true, .stdout = frame.bytes[0 .. frame.bytes.len / 2] }, .check = .bad_frame, .start = .started },
        .{ .run = .{ .succeeded = false, .refusal = refused, .stdout = frame.bytes }, .check = .refused, .start = .refused },
        .{ .run = .{ .succeeded = false, .stdout = frame.bytes }, .check = .untyped, .start = .untyped },
        .{ .run = .{ .succeeded = false }, .check = .untyped, .start = .untyped },
    };
    for (cases, 0..) |case, at| {
        errdefer std.debug.print("case {d}\n", .{at});
        const check: Check = .of(case.run);
        const start: Start = .of(case.run);
        try std.testing.expectEqual(case.check, std.meta.activeTag(check));
        try std.testing.expectEqual(case.start, std.meta.activeTag(start));
        switch (check) {
            .ok => |digest| try std.testing.expectEqualSlices(u8, &settings_handoff.digest(frame.bytes), &digest),
            .refused => |failure| try std.testing.expectEqual(refused.code, failure.code),
            else => {},
        }
        if (start == .refused) try std.testing.expectEqual(refused.code, start.refused.code);
    }
}
