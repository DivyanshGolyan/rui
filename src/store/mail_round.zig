const std = @import("std");
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const transition = @import("transition.zig");
const protocol = @import("session_mail.zig");
const mail = @import("domain/mail.zig");
const tree = @import("domain/tree_mail.zig");
const creation = @import("domain/creation_mail.zig");
const commands = @import("domain/command.zig");
const capture = @import("domain/mail_capture.zig");
const Id = @import("../change_ring.zig").Id;
const initUnfilled = @import("../heap_unfilled.zig").initUnfilled;

const Route = enum { edge, child, peer };
fn classify(head: anytype) Route {
    if (head.kind == .owed or (head.kind == .reply and head.value == .small and head.value.small == .gone)) return .edge;
    if (head.kind == .create or (head.kind == .reply and head.value == .small and head.value.small == .bytes and !commands.MessageDelivery.isReply(head.value.small.bytes))) return .child;
    return .peer;
}

const Delivery = struct {
    child: creation.Hook = .{},
    served: *const @import("../provider_route.zig").Served,
    peer: tree.Hook = undefined,
    creating: bool = false,

    pub fn cleanupGone(_: *Delivery, kind: protocol.Kind) bool {
        return kind == .message or kind == .reply;
    }

    pub fn decide(self: *Delivery, envelope: mail.Envelope) !mail.Effect {
        self.creating = classify(envelope) == .child;
        if (self.creating) return self.child.decide(envelope);
        if (envelope.gone and !self.peer.cleanupGone(envelope.kind)) return .{ .apply = null };
        return self.peer.decide(envelope);
    }

    pub fn stage(self: *Delivery, r: anytype, batch: mail.Batch, ran: ?mail.Stage) !mail.Stage {
        if (self.creating) return self.child.stage(r, batch, ran);
        const item = &batch.items()[0];
        if (item.gone and !self.peer.cleanupGone(item.kind)) return .done;
        return self.peer.stage(r, batch, ran);
    }

    pub fn announced(self: *const Delivery, envelope: *const mail.Envelope) ?core.Announcement {
        return self.child.announced(envelope);
    }

    pub fn committed(self: *Delivery, count: usize) void {
        if (self.creating) self.child.committed(count) else self.peer.committed(count);
    }
};

fn MailJob(comptime T: type) type {
    return struct {
        t: T,
        run: transition.Run(T) = undefined,
    };
}

pub const Hop = struct {
    const Step = union(enum) {
        prepare: MailJob(capture.Prepare),
        pairs: MailJob(mail.Discover),
        held: MailJob(tree.DiscoverHeld),
        drain: MailJob(tree.Drain),
        receive: MailJob(mail.Receive(Delivery)),
        forget: MailJob(mail.Forget),
        select: MailJob(@import("domain/birth_claim.zig").Select),
        configure: MailJob(commands.Configure),
        message: MailJob(commands.SubmitMessage),
        agent: MailJob(commands.StartAgent),
        send: MailJob(commands.SendAgentMessage),
    };

    faults: core.Faults = .{},
    loan: core.LaneLoan = .{ .kind = .mail },
    delivery: ?*Delivery = null,
    birth: ?*Birth = null,
    failed: ?anyerror = null,
    work: Step,

    fn begin(hop: *Hop, comptime kind: std.meta.Tag(Step), input: @FieldType(@FieldType(@FieldType(Step, @tagName(kind)), "t"), "input")) void {
        hop.work = @unionInit(Step, @tagName(kind), .{ .t = .{ .input = input } });
    }

    fn commandKey(loan: *const core.LaneLoan) []const u8 {
        const hop: *const Hop = @alignCast(@fieldParentPtr("loan", loan));
        return hop.birth.?.request.key;
    }

    pub fn send(lane: *Lane, input: commands.SendAgentMessage.Input, faults: core.Faults) !commands.SendResult {
        var hop = sending(input, faults);
        const sender = hop.sendingSession();
        try lane.post(&hop.loan, &sender, .direct);
        return try hop.work.send.run.answer;
    }

    pub fn sending(input: commands.SendAgentMessage.Input, faults: core.Faults) Hop {
        return .{ .faults = faults, .work = .{ .send = .{ .t = .{ .input = input } } } };
    }

    fn sendingSession(hop: *const Hop) @TypeOf(hop.work.send.t.owner().session) {
        return hop.work.send.t.owner().session;
    }

    pub fn dispatch(hop: *Hop, db: *Store, wake: core.LaneLoan.Wake) !*const core.LaneLoan {
        const session = hop.sendingSession();
        return db.bindTo(&session).lend(&hop.loan, &session, wake);
    }

    pub fn continueLoan(hop: *Hop) bool {
        if (hop.work == .select) {
            const birth = hop.birth.?;
            birth.step(.{ .selected = hop.work.select.run.answer catch return false }) catch |err| {
                hop.failed = err;
                return false;
            };
            if (birth.state != .reservation) return false;
            hop.faults = birth.faults;
            switch (birth.command) {
                inline else => |*input, kind| hop.begin(@field(std.meta.Tag(Step), @tagName(kind)), input.*),
            }
            return true;
        }
        if (hop.work != .prepare) return false;
        const job = &hop.work.prepare;
        job.run.answer catch return false;
        const p = job.t.input;
        const bound = if (p.captured) |*value| value else null;
        switch (p.source) {
            .pair => |pair| {
                const hook = hop.delivery.?;
                hook.peer = .{ .served = hook.served, .captured = bound };
                hop.begin(.receive, .{ .keys = pair.key[0..1], .hook = hook, .scratch = pair.scratch });
            },
            .held => |target| hop.begin(.drain, .{ .target = target, .captured = bound }),
        }
        return true;
    }

    pub fn restart(hop: *Hop) void {
        switch (hop.work) {
            .prepare => |*job| {
                const p = job.t.input;
                const session = p.reading.session;
                p.deinit();
                p.* = .{ .io = p.io, .files = p.files, .source = p.source, .window = p.window };
                p.start(session);
            },
            .receive => |*job| {
                const hook = job.t.input.hook;
                hook.* = .{
                    .served = hook.served,
                    .child = .{ .installation = hook.child.installation, .projection = hook.child.projection },
                    .peer = .{ .served = hook.served, .captured = hook.peer.captured },
                };
            },
            else => {},
        }
        switch (hop.work) {
            inline else => |*job| job.t = .{ .input = job.t.input },
        }
    }

    pub fn writes(hop: *const Hop) bool {
        return switch (hop.work) {
            inline else => |*job| @TypeOf(job.t).commit != .none,
        };
    }

    pub fn finish(hop: *Hop, lane: *Lane, lost: bool) void {
        if (hop.failed) |err| return lane.finishLoan(&hop.loan, err);
        switch (hop.work) {
            inline else => |*job| {
                _ = job.run.provenAnswer(lost) catch |err| return lane.finishLoan(&hop.loan, err);
                lane.finishLoan(&hop.loan, {});
            },
        }
    }
};

const claims = @import("domain/birth_claim.zig");

pub const Birth = struct {
    node: std.DoublyLinkedList.Node = .{},
    loan: core.LaneLoan = .{ .kind = .mail },
    request: claims.Select.Input,
    command: union(enum) { configure: commands.Configure.Input, message: commands.SubmitMessage.Input, agent: commands.StartAgent.Input },
    agent: ?commands.AgentStart = null,
    faults: core.Faults,
    plan: ?commands.CreatePlan = null,
    state: State = .selection,
    const Leg = struct { address: protocol.Address, fresh: bool };
    const State = union(enum) { selection, reservation, forward: Leg, reverse: Leg, completed };
    pub const Event = union(enum) { selected: claims.Selection, reserved: ?commands.AgentStart, delivered: struct { token: ?mail.DeliveryToken, result: ?commands.CreationResult } };

    pub fn step(b: *Birth, event: Event) !void {
        b.state = switch (event) {
            .selected => |selection| switch (selection) {
                .existing_command => .reservation,
                .conflict, .aborted => rejected: {
                    switch (b.command) {
                        .agent => return error.StaleActionAttemptBinding,
                        inline else => |input| input.reply.* = .conflict,
                    }
                    break :rejected .completed;
                },
                .join => |address| .{ .forward = .{ .address = address, .fresh = false } },
                .fresh => |choice| reserve: {
                    b.plan = .{ .selected = choice, .offer = choice.offer };
                    switch (b.command) {
                        inline else => |*input| input.plan = &b.plan.?,
                    }
                    break :reserve .reservation;
                },
            },
            .reserved => |agent| ready_to_send: {
                std.debug.assert(b.state == .reservation);
                if (b.plan) |plan| if (plan.posted) |address| break :ready_to_send .{ .forward = .{ .address = address, .fresh = true } };
                b.agent = agent;
                break :ready_to_send .completed;
            },
            .delivered => |delivery| switch (b.state) {
                .forward => |leg| sent: {
                    if (delivery.token) |sent| {
                        if (!std.meta.eql(sent.address, leg.address)) return;
                    } else if (leg.fresh) return error.CorruptStore;
                    break :sent .{ .reverse = leg };
                },
                .reverse => |leg| received: {
                    if (delivery.token == null) return error.CorruptStore;
                    const result = delivery.result orelse return;
                    switch (b.command) {
                        .agent => b.agent = if (result == .agent) result.agent else return error.CorruptStore,
                        inline .configure, .message => |input, kind| {
                            if (!std.mem.eql(u8, @tagName(result), @tagName(kind))) return error.CorruptStore;
                            input.reply.* = .{ .accepted = @field(result, @tagName(kind)) };
                            input.reply.accepted.replayed = !leg.fresh;
                        },
                    }
                    break :received .completed;
                },
                else => unreachable,
            },
        };
    }

    pub fn next(b: *const Birth) ?protocol.Key {
        return switch (b.state) {
            .forward => |leg| protocol.Key.of(leg.address.pair),
            .reverse => |leg| protocol.Key.of(leg.address.pair.reversed()),
            .completed => null,
            else => unreachable,
        };
    }

    pub fn hook(b: *const Birth) creation.Hook {
        const fresh = b.state == .forward and b.state.forward.fresh;
        return .{
            .projection = switch (b.command) {
                .agent => null,
                inline else => |input| input.receipt,
            },
            .installation = if (fresh) .{
                .id = b.state.forward.address.id,
                .callback = switch (b.command) {
                    .configure => |input| if (input.committed) |cb| .{ .creation = cb } else .none,
                    inline .agent, .message => |input, kind| if (input.committed) |cb| .{ .message = .{ .callback = cb, .from_peer = kind == .agent } } else .none,
                },
            } else null,
        };
    }

    pub fn enqueue(b: *Birth, db: *Store) !bool {
        return db.bindTo(&b.request.parent).queueBirth(&b.node);
    }

    pub fn dispatch(b: *Birth, db: *Store, wake: core.LaneLoan.Wake) !*const core.LaneLoan {
        b.loan = .{ .kind = .mail, .wake = wake, .leaves_process = false };
        if (!try b.enqueue(db)) return error.MultiLaneDispatchUnavailable;
        return &b.loan;
    }

    pub fn returned(b: *const Birth) bool {
        return b.loan.returned();
    }

    pub fn submit(b: *Birth, db: *Store) !bool {
        for (db.lanes()) |*lane| if (lane.ownsCurrentThread()) return error.RecursiveLaneRequest;
        if (!try b.enqueue(db)) return false;
        try b.wait(db);
        return true;
    }

    pub fn wait(b: *Birth, db: *Store) !void {
        return b.loan.wait(db.io);
    }

    fn finish(b: *Birth, db: *Store, result: anyerror!void) void {
        db.bindTo(&b.request.parent).answerLoan(&b.loan, result);
    }
};

pub const MailLoop = struct {
    birth: ?*Birth = null,
    db: *Store,
    faults: core.Faults,
    waiting: bool = false,
    hop: Hop = undefined,
    key: ?protocol.Key = null,
    hook: Delivery = undefined,
    scratch: mail.Scratch = undefined,
    window: capture.Window = undefined,
    token: mail.DeliveryToken = undefined,
    results: tree.DiscoverHeld.Result = .{ .len = 0 },
    next: usize = 0,
    scanning: bool = false,
    prefer_mail: bool = false,
    files: capture.Files,
    preparation: ?capture.Input = null,

    home: *Lane,
    page: mail.Discover.Result = .{},
    pair: usize = 0,
    generation: ?u64 = null,
    blocked: bool = false,
    left: @import("mail_left_out.zig") = .{},

    pub fn init(loop: *MailLoop, db: *Store, home: *Lane, faults: core.Faults, files: capture.Files) void {
        initUnfilled(loop, .{ .db = db, .home = home, .faults = faults, .files = files }, &.{ "hop", "hook", "scratch", "window", "token" });
    }

    fn startBirth(loop: *MailLoop) !bool {
        const node = loop.home.nextBirth() orelse return false;
        const birth: *Birth = @fieldParentPtr("node", node);
        loop.birth = birth;
        loop.prefer_mail = true;
        const parent = &birth.request.parent;
        return loop.post(loop.home, parent, .select, birth.request);
    }

    fn endBirth(loop: *MailLoop, result: anyerror!void) bool {
        const b = loop.birth.?;
        loop.birth = null;
        loop.key = null;
        b.finish(loop.db, result);
        return true;
    }

    fn continueBirth(loop: *MailLoop) !bool {
        loop.key = loop.birth.?.next() orelse return loop.endBirth({});
        return loop.receive();
    }

    fn afterDelivery(loop: *MailLoop, token: ?mail.DeliveryToken) !bool {
        const b = loop.birth orelse {
            if (token != null) loop.home.noticeMail();
            loop.key = null;
            return true;
        };
        try b.step(.{ .delivered = .{ .token = token, .result = loop.hook.child.result } });
        return loop.continueBirth();
    }

    fn prove(loop: *MailLoop) !bool {
        const db = loop.db;
        const sender = &loop.key.?.sender;
        loop.hop = .{ .loan = .{ .kind = .proof, .wake = .{ .context = loop.home, .notify = Lane.notifyMail } }, .work = undefined };
        return loop.enqueue(db.bindTo(sender), sender);
    }

    fn post(loop: *MailLoop, lane: *Lane, session: []const u8, comptime kind: std.meta.Tag(Hop.Step), input: anytype) !bool {
        const birth = if (kind == .select) loop.birth else null;
        initUnfilled(&loop.hop, .{
            .birth = birth,
            .loan = core.LaneLoan{ .kind = .mail, .command_key = if (birth != null and birth.?.command != .agent) Hop.commandKey else null, .wake = .{ .context = loop.home, .notify = Lane.notifyMail } },
            .faults = if (kind == .prepare and loop.birth == null) loop.faults else core.Faults{},
            .delivery = if (kind == .prepare) &loop.hook else null,
        }, &.{"work"});
        loop.hop.begin(kind, input);
        return loop.enqueue(lane, session);
    }

    fn enqueue(loop: *MailLoop, lane: *Lane, session: []const u8) !bool {
        if (!try lane.enqueue(&loop.hop.loan, session, .internal)) return error.StoreFenced;
        loop.waiting = true;
        return true;
    }

    fn receive(loop: *MailLoop) !bool {
        const db = loop.db;
        const key = &loop.key.?;
        loop.hook = .{ .child = if (loop.birth) |birth| birth.hook() else .{}, .served = db.servedSet() };
        return loop.prepare(&key.target, .{ .pair = .{ .key = key, .scratch = &loop.scratch } });
    }

    fn prepare(loop: *MailLoop, session: *const Id, source: @FieldType(capture.Input, "source")) !bool {
        std.debug.assert(loop.preparation == null);
        loop.preparation = .{ .io = loop.db.io, .files = loop.files, .source = source, .window = &loop.window };
        const p = &loop.preparation.?;
        p.start(session);
        return loop.post(loop.db.bindTo(session), session, .prepare, p);
    }

    fn releaseInput(loop: *MailLoop) void {
        if (loop.preparation) |*p| p.deinit();
        loop.preparation = null;
    }

    fn complete(loop: *MailLoop) !bool {
        return loop.settleHop() catch |err| {
            if (err != error.SessionDamaged) return err;
            if (loop.birth != null) return loop.endBirth(err);
            if (loop.key) |key| {
                try loop.left.add(key);
                loop.key = null;
            } else {
                try loop.left.add(.results(loop.results.targets[loop.next].ref));
                loop.next += 1;
            }
            return true;
        };
    }

    fn settleHop(loop: *MailLoop) !bool {
        const db = loop.db;
        const hop = &loop.hop;
        loop.waiting = false;
        loop.releaseInput();
        hop.loan.result catch |err| {
            if (loop.birth != null) return loop.endBirth(err);
            return err;
        };
        if (hop.loan.kind == .proof) return loop.receive();
        switch (hop.work) {
            .select => return loop.continueBirth(),
            .configure, .message, .agent => {
                try loop.birth.?.step(.{ .reserved = if (hop.work == .agent) try hop.work.agent.run.answer else null });
                return loop.continueBirth();
            },
            .pairs => |*job| {
                loop.page = try job.run.answer;
                loop.pair = 0;
            },
            .held => |*job| {
                loop.results = try job.run.answer;
                loop.next = 0;
                loop.scanning = false;
            },
            .drain => |*job| {
                const result = try job.run.answer;
                if (result == .blocked) loop.blocked = true;
                if (result == .admitted) db.peerCommitted();
                loop.next += 1;
            },
            .receive => |*job| switch ((try job.run.answer)[0]) {
                .empty => return loop.afterDelivery(null),
                .blocked => {
                    if (loop.birth != null) return error.CorruptStore;
                    loop.blocked = true;
                    loop.key = null;
                },
                .delivered => |done| {
                    loop.token = done.token;
                    const sender = &loop.token.address.pair.from.ref;
                    return loop.post(db.bindTo(sender), sender, .forget, (&loop.token)[0..1]);
                },
            },
            .forget => return loop.afterDelivery(loop.token),
            else => unreachable,
        }
        return true;
    }

    pub fn advance(loop: *MailLoop) !bool {
        const db = loop.db;
        if (loop.waiting) {
            if (!loop.hop.loan.returned()) return false;
            return loop.complete();
        }
        if (!loop.prefer_mail and try loop.startBirth()) return true;
        loop.prefer_mail = false;
        while (loop.next < loop.results.len) {
            const target = &loop.results.targets[loop.next];
            if (loop.home.homes(&target.ref) and !loop.left.keys.contains(protocol.Key.results(target.ref))) return loop.prepare(&target.ref, .{ .held = target.* });
            loop.next += 1;
        }
        if (loop.results.after) |after| return loop.post(loop.home, "", .held, after);
        while (loop.pair < loop.page.len) {
            const i = loop.pair;
            loop.pair += 1;
            const key = loop.page.keys[i];
            if (loop.left.keys.contains(key) or !loop.home.homes(if (loop.page.creating[i]) &key.sender else &key.target)) continue;
            loop.key = key;
            return loop.prove();
        }
        if (loop.scanning and loop.page.after == null) return loop.post(loop.home, "", .held, null);
        if (!loop.scanning) {
            const generation = db.commitGeneration();
            if (!loop.home.takeMailNotice() and !(loop.blocked and loop.generation != generation)) return loop.startBirth();
            loop.generation = generation;
            loop.blocked = false;
            loop.scanning = true;
        }
        return loop.post(loop.home, "", .pairs, loop.page.after);
    }

    pub fn drain(loop: *MailLoop) bool {
        while (loop.home.nextBirth()) |node| {
            const birth: *Birth = @fieldParentPtr("node", node);
            birth.finish(loop.db, error.StoreFenced);
        }
        if (loop.waiting and !loop.hop.loan.returned()) return false;
        loop.releaseInput();
        if (loop.birth != null) _ = loop.endBirth(error.StoreFenced);
        loop.key = null;
        loop.left.deinit();
        loop.left = .{};
        return true;
    }
};
