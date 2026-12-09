const std = @import("std");
const protocol = @import("protocol.zig");

/// Intake's state tables. Each type's `next` is the one decision table for its
/// state: it takes what happened and returns the state it leads to, or null
/// when the event is illegal there. Mutexes, handles and effects stay with
/// the Intake that owns them.
pub const Exchange = struct {
    pub const State = enum { header, body, ready, working, reply, retired, closed };

    /// How the Host refuses an exchange that failed before its work ran: the HTTP status, the error
    /// type the reply names, and its stable code.
    pub const Refusal = struct {
        status: u16,
        kind: protocol.ErrorType,
        code: []const u8,

        /// Which surface the exchange asked for, where that changes a too-large refusal's code.
        pub const Asked = enum { discovery, publish, search, other };

        pub fn of(err: anyerror, asked: Asked) Refusal {
            return switch (err) {
                error.ClientCapacity => busy("ordinary_capacity_exhausted"),
                error.ControlCapacity => busy("control_capacity_exhausted"),
                error.DiscoveryCapacity => busy("discovery_capacity_exhausted"),
                error.LinesFull => busy("line_capacity_exhausted"),
                error.HostStopping => busy("host_stopping"),
                error.OutOfMemory => busy(@errorName(err)),
                error.HostInstanceChanged => invocation(409, "host_instance_changed"),
                error.CanonicalStoreFailure => invocation(500, "canonical_store_failure"),
                error.RequestIdentityExhausted => invocation(500, "request_identity_exhausted"),
                error.ScratchCapacityExhausted => invocation(507, @errorName(err)),
                error.EnvironmentTooLarge => invocation(413, "environment_too_large"),
                error.UnsupportedControl => .{ .status = 501, .kind = .unsupported, .code = "control_surface_enters_in_later_slice" },
                error.RequestTooLarge => invocation(400, switch (asked) {
                    .discovery => "DiscoveryRequestTooLarge",
                    .publish, .search => "too_large",
                    .other => "control_request_too_large",
                }),
                error.ContentTooLarge => invocation(400, if (asked == .publish) "too_large" else @errorName(err)),
                error.EnvironmentRequired => invocation(400, "environment_required"),
                error.InvalidEnvironment => invocation(400, "invalid_environment"),
                error.InvalidSince => invocation(400, "invalid_since"),
                else => invocation(400, @errorName(err)),
            };
        }

        fn busy(code: []const u8) Refusal {
            return .{ .status = 503, .kind = .busy, .code = code };
        }

        fn invocation(status: u16, code: []const u8) Refusal {
            return .{ .status = status, .kind = .invocation_error, .code = code };
        }
    };

    /// What happened to an exchange. `next` decides the state it leads to.
    pub const Event = union(enum) {
        upgraded,
        header_parsed,
        body_partial,
        body_complete,
        /// Held only when the route is host_stop, which keeps a ready exchange for the stop.
        stop_unhanded: struct { host_stop_route: bool },
        prepare,
        worked,
        refusal_pending,
        refusal_done,
        reply_done,
        fill_requested,
        cleaned,
        retire,
        hand_off,
    };

    /// The one decision table for an exchange's state. Null means the event is illegal from `state`.
    pub fn next(state: State, event: Event) ?State {
        return switch (event) {
            .upgraded => if (state == .header) .closed else null,
            .header_parsed => if (state == .header) .body else null,
            .body_partial => switch (state) {
                .body, .working => .body,
                else => null,
            },
            .body_complete => switch (state) {
                .body, .working => .ready,
                else => null,
            },
            .stop_unhanded => |stop| switch (state) {
                .header, .body => .retired,
                .ready => if (stop.host_stop_route) .ready else .retired,
                .working, .reply, .retired, .closed => state,
            },
            .prepare => if (state == .ready) .reply else null,
            .worked => if (state == .working) .reply else null,
            .refusal_pending => switch (state) {
                .header, .body, .working, .reply => .reply,
                else => null,
            },
            .refusal_done => switch (state) {
                .header, .body, .working, .reply => .retired,
                else => null,
            },
            .reply_done => if (state == .reply) .retired else null,
            .fill_requested => if (state == .reply) .ready else null,
            .cleaned => switch (state) {
                .retired, .working => .closed,
                else => null,
            },
            .retire => .retired,
            .hand_off => switch (state) {
                .ready, .retired => .working,
                else => null,
            },
        };
    }
};

/// Intake capacity: a new request is refused when its class is already full. Lines take no intake slot;
/// control requests keep a small reserve of their own, discovery a smaller one, and every other request
/// shares the configured capacity.
pub const Admission = struct {
    pub const Class = enum { control, discovery, ordinary, line };
    pub const Refusal = enum { control, discovery, client };

    control: usize = 0,
    discovery: usize = 0,
    ordinary: usize = 0,

    /// Counts one open request of `class`.
    pub fn count(self: *Admission, class: Class) void {
        switch (class) {
            .control => self.control += 1,
            .discovery => self.discovery += 1,
            .ordinary => self.ordinary += 1,
            .line => {},
        }
    }

    /// Why a request of `class` is refused, counted among the open requests, or null when it fits.
    pub fn refusal(self: Admission, class: Class, capacity: usize) ?Refusal {
        return switch (class) {
            .line => null,
            .control => if (self.control > 2) .control else null,
            .discovery => if (self.discovery > 1) .discovery else null,
            .ordinary => if (self.ordinary > capacity) .client else null,
        };
    }
};

/// Splits a request's header from the bytes that arrive. The request line ends at the first CRLF and
/// names the route, so intake can refuse a full class before the rest arrives; the header ends at the
/// first blank line; a header that reaches `protocol.max_header_bytes` before it ends is too large.
pub const Header = struct {
    pub const Stop = enum { more, request_line, end, too_large };
    pub const Take = struct { bytes: usize, stop: Stop };

    /// How many `arriving` bytes the header takes after the `held` ones, and why it stopped there.
    /// `routed` is true once the request line has been read.
    pub fn take(held: []const u8, routed: bool, arriving: []const u8) Take {
        for (0..arriving.len) |index| {
            if (held.len + index == protocol.max_header_bytes) return .{ .bytes = index, .stop = .too_large };
            const taken = arriving[0 .. index + 1];
            if (!routed and endsWith(held, taken, "\r\n")) return .{ .bytes = taken.len, .stop = .request_line };
            if (endsWith(held, taken, "\r\n\r\n")) return .{ .bytes = taken.len, .stop = .end };
        }
        return .{ .bytes = arriving.len, .stop = .more };
    }

    fn endsWith(held: []const u8, taken: []const u8, suffix: []const u8) bool {
        const length = held.len + taken.len;
        if (length < suffix.len) return false;
        for (suffix, length - suffix.len..) |byte, at| {
            const actual = if (at < held.len) held[at] else taken[at - held.len];
            if (actual != byte) return false;
        }
        return true;
    }
};

/// Whether a line may open on this Host. A line that names a Host instance must name this one; a
/// changed instance is refused before a fenced Store, and a fenced Store before a stopping Host.
pub const Line = struct {
    asked: ?protocol.InstanceId,
    host: protocol.InstanceId,
    fenced: bool,
    stopping: bool,

    pub fn admit(line: Line) error{ HostInstanceChanged, CanonicalStoreFailure, HostStopping }!void {
        if (line.asked) |asked| if (!std.mem.eql(u8, &asked, &line.host)) return error.HostInstanceChanged;
        if (line.fenced) return error.CanonicalStoreFailure;
        if (line.stopping) return error.HostStopping;
    }
};

pub const Worker = struct {
    pub const State = enum { idle, requested, running, done };
    pub const Event = enum { hand_off, start, finish, collect };

    /// The one decision table for a Worker's state. Null means the event is illegal from `state`.
    pub fn next(state: State, event: Event) ?State {
        return switch (event) {
            .hand_off => if (state == .idle) .requested else null,
            .start => if (state == .requested) .running else null,
            .finish => if (state == .running) .done else null,
            .collect => if (state == .done) .idle else null,
        };
    }
};

fn sameExchangeEvent(a: Exchange.Event, b: Exchange.Event) bool {
    return switch (a) {
        .stop_unhanded => |stop| switch (b) {
            .stop_unhanded => |other| stop.host_stop_route == other.host_stop_route,
            else => false,
        },
        else => std.meta.activeTag(a) == std.meta.activeTag(b),
    };
}

test "EXR-110 each intake state table moves only by its listed transitions" {
    const ExchangeRow = struct { from: Exchange.State, event: Exchange.Event, want: Exchange.State };
    const exchange_legal = [_]ExchangeRow{
        .{ .from = .header, .event = .upgraded, .want = .closed },
        .{ .from = .header, .event = .header_parsed, .want = .body },
        .{ .from = .body, .event = .body_partial, .want = .body },
        .{ .from = .working, .event = .body_partial, .want = .body },
        .{ .from = .body, .event = .body_complete, .want = .ready },
        .{ .from = .working, .event = .body_complete, .want = .ready },
        .{ .from = .header, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .retired },
        .{ .from = .body, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .retired },
        .{ .from = .ready, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .retired },
        .{ .from = .header, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .retired },
        .{ .from = .body, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .retired },
        .{ .from = .ready, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .ready },
        .{ .from = .working, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .working },
        .{ .from = .working, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .working },
        .{ .from = .reply, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .reply },
        .{ .from = .reply, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .reply },
        .{ .from = .retired, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .retired },
        .{ .from = .retired, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .retired },
        .{ .from = .closed, .event = .{ .stop_unhanded = .{ .host_stop_route = false } }, .want = .closed },
        .{ .from = .closed, .event = .{ .stop_unhanded = .{ .host_stop_route = true } }, .want = .closed },
        .{ .from = .ready, .event = .prepare, .want = .reply },
        .{ .from = .working, .event = .worked, .want = .reply },
        .{ .from = .header, .event = .refusal_pending, .want = .reply },
        .{ .from = .body, .event = .refusal_pending, .want = .reply },
        .{ .from = .working, .event = .refusal_pending, .want = .reply },
        .{ .from = .reply, .event = .refusal_pending, .want = .reply },
        .{ .from = .header, .event = .refusal_done, .want = .retired },
        .{ .from = .body, .event = .refusal_done, .want = .retired },
        .{ .from = .working, .event = .refusal_done, .want = .retired },
        .{ .from = .reply, .event = .refusal_done, .want = .retired },
        .{ .from = .reply, .event = .reply_done, .want = .retired },
        .{ .from = .reply, .event = .fill_requested, .want = .ready },
        .{ .from = .retired, .event = .cleaned, .want = .closed },
        .{ .from = .working, .event = .cleaned, .want = .closed },
        .{ .from = .header, .event = .retire, .want = .retired },
        .{ .from = .body, .event = .retire, .want = .retired },
        .{ .from = .ready, .event = .retire, .want = .retired },
        .{ .from = .working, .event = .retire, .want = .retired },
        .{ .from = .reply, .event = .retire, .want = .retired },
        .{ .from = .retired, .event = .retire, .want = .retired },
        .{ .from = .closed, .event = .retire, .want = .retired },
        .{ .from = .ready, .event = .hand_off, .want = .working },
        .{ .from = .retired, .event = .hand_off, .want = .working },
    };
    const exchange_events = [_]Exchange.Event{
        .upgraded,
        .header_parsed,
        .body_partial,
        .body_complete,
        .{ .stop_unhanded = .{ .host_stop_route = false } },
        .{ .stop_unhanded = .{ .host_stop_route = true } },
        .prepare,
        .worked,
        .refusal_pending,
        .refusal_done,
        .reply_done,
        .fill_requested,
        .cleaned,
        .retire,
        .hand_off,
    };
    for (@typeInfo(Exchange.Event).@"union".field_names) |name| {
        var listed = false;
        for (exchange_events) |event| listed = listed or std.mem.eql(u8, @tagName(event), name);
        try std.testing.expect(listed);
    }
    for (std.enums.values(Exchange.State)) |from| {
        for (exchange_events) |event| {
            var want: ?Exchange.State = null;
            for (exchange_legal) |row| {
                if (row.from == from and sameExchangeEvent(row.event, event)) want = row.want;
            }
            try std.testing.expectEqual(want, Exchange.next(from, event));
        }
    }

    const WorkerRow = struct { from: Worker.State, event: Worker.Event, want: Worker.State };
    const worker_legal = [_]WorkerRow{
        .{ .from = .idle, .event = .hand_off, .want = .requested },
        .{ .from = .requested, .event = .start, .want = .running },
        .{ .from = .running, .event = .finish, .want = .done },
        .{ .from = .done, .event = .collect, .want = .idle },
    };
    for (std.enums.values(Worker.State)) |from| {
        for (std.enums.values(Worker.Event)) |event| {
            var want: ?Worker.State = null;
            for (worker_legal) |row| {
                if (row.from == from and row.event == event) want = row.want;
            }
            try std.testing.expectEqual(want, Worker.next(from, event));
        }
    }
}

test "intake admits each class until its own share is full, and never refuses a line" {
    const Row = struct { open: []const Admission.Class, class: Admission.Class, capacity: usize = 4, want: ?Admission.Refusal };
    const rows = [_]Row{
        .{ .open = &.{.control}, .class = .control, .want = null },
        .{ .open = &.{ .control, .control }, .class = .control, .want = null },
        .{ .open = &.{ .control, .control, .control }, .class = .control, .want = .control },
        .{ .open = &.{.discovery}, .class = .discovery, .want = null },
        .{ .open = &.{ .discovery, .discovery }, .class = .discovery, .want = .discovery },
        .{ .open = &.{ .ordinary, .ordinary, .ordinary, .ordinary }, .class = .ordinary, .want = null },
        .{ .open = &.{ .ordinary, .ordinary, .ordinary, .ordinary, .ordinary }, .class = .ordinary, .want = .client },
        .{ .open = &.{ .ordinary, .ordinary }, .class = .ordinary, .capacity = 1, .want = .client },
        // Classes do not share: full control and discovery leave room for ordinary requests, and the reverse.
        .{ .open = &.{ .control, .control, .control, .discovery, .discovery, .ordinary }, .class = .ordinary, .want = null },
        .{ .open = &.{ .ordinary, .ordinary, .ordinary, .ordinary, .ordinary, .control }, .class = .control, .want = null },
        // Lines take no slot and are never refused.
        .{ .open = &.{ .line, .line, .line, .line, .line, .line, .ordinary }, .class = .ordinary, .capacity = 1, .want = null },
        .{ .open = &.{ .ordinary, .ordinary, .ordinary, .control, .control, .control }, .class = .line, .capacity = 0, .want = null },
    };
    for (rows) |row| {
        var load: Admission = .{};
        for (row.open) |class| load.count(class);
        try std.testing.expectEqual(row.want, load.refusal(row.class, row.capacity));
    }
}

test "a refused exchange names its status, error type and code by its failure and the surface it asked" {
    const Case = struct { err: anyerror, asked: Exchange.Refusal.Asked = .other, status: u16, kind: protocol.ErrorType, code: []const u8 };
    const cases = [_]Case{
        .{ .err = error.ClientCapacity, .status = 503, .kind = .busy, .code = "ordinary_capacity_exhausted" },
        .{ .err = error.ControlCapacity, .status = 503, .kind = .busy, .code = "control_capacity_exhausted" },
        .{ .err = error.DiscoveryCapacity, .status = 503, .kind = .busy, .code = "discovery_capacity_exhausted" },
        .{ .err = error.LinesFull, .status = 503, .kind = .busy, .code = "line_capacity_exhausted" },
        .{ .err = error.HostStopping, .status = 503, .kind = .busy, .code = "host_stopping" },
        .{ .err = error.OutOfMemory, .status = 503, .kind = .busy, .code = "OutOfMemory" },
        .{ .err = error.HostInstanceChanged, .status = 409, .kind = .invocation_error, .code = "host_instance_changed" },
        .{ .err = error.CanonicalStoreFailure, .status = 500, .kind = .invocation_error, .code = "canonical_store_failure" },
        .{ .err = error.RequestIdentityExhausted, .status = 500, .kind = .invocation_error, .code = "request_identity_exhausted" },
        .{ .err = error.ScratchCapacityExhausted, .status = 507, .kind = .invocation_error, .code = "ScratchCapacityExhausted" },
        .{ .err = error.EnvironmentTooLarge, .status = 413, .kind = .invocation_error, .code = "environment_too_large" },
        .{ .err = error.UnsupportedControl, .status = 501, .kind = .unsupported, .code = "control_surface_enters_in_later_slice" },
        .{ .err = error.RequestTooLarge, .asked = .discovery, .status = 400, .kind = .invocation_error, .code = "DiscoveryRequestTooLarge" },
        .{ .err = error.RequestTooLarge, .asked = .publish, .status = 400, .kind = .invocation_error, .code = "too_large" },
        .{ .err = error.RequestTooLarge, .asked = .search, .status = 400, .kind = .invocation_error, .code = "too_large" },
        .{ .err = error.RequestTooLarge, .status = 400, .kind = .invocation_error, .code = "control_request_too_large" },
        .{ .err = error.ContentTooLarge, .asked = .publish, .status = 400, .kind = .invocation_error, .code = "too_large" },
        .{ .err = error.ContentTooLarge, .asked = .search, .status = 400, .kind = .invocation_error, .code = "ContentTooLarge" },
        .{ .err = error.ContentTooLarge, .asked = .discovery, .status = 400, .kind = .invocation_error, .code = "ContentTooLarge" },
        .{ .err = error.EnvironmentRequired, .status = 400, .kind = .invocation_error, .code = "environment_required" },
        .{ .err = error.InvalidEnvironment, .status = 400, .kind = .invocation_error, .code = "invalid_environment" },
        .{ .err = error.InvalidSince, .status = 400, .kind = .invocation_error, .code = "invalid_since" },
        // Any other failure is the client's request: 400 with the failure's own name.
        .{ .err = error.InvalidHeader, .status = 400, .kind = .invocation_error, .code = "InvalidHeader" },
        .{ .err = error.TransferInactive, .asked = .discovery, .status = 400, .kind = .invocation_error, .code = "TransferInactive" },
    };
    for (cases) |case| {
        const refusal: Exchange.Refusal = .of(case.err, case.asked);
        try std.testing.expectEqual(case.status, refusal.status);
        try std.testing.expectEqual(case.kind, refusal.kind);
        try std.testing.expectEqualStrings(case.code, refusal.code);
    }
}

test "a header ends its request line at the first CRLF, ends at the first blank line, and stops at its size limit" {
    const full: [protocol.max_header_bytes]u8 = @splat('a');
    const Row = struct { held: []const u8, routed: bool = true, arriving: []const u8, want: Header.Take };
    for ([_]Row{
        .{ .held = "", .arriving = "", .want = .{ .bytes = 0, .stop = .more } },
        .{ .held = "", .routed = false, .arriving = "POST /v1/x HTTP/1.1\r\nA: b", .want = .{ .bytes = 21, .stop = .request_line } },
        .{ .held = "", .routed = false, .arriving = "POST /v1/x HTTP/1.1\n", .want = .{ .bytes = 20, .stop = .more } },
        // A routed header reads past line ends to the blank line, and leaves the body.
        .{ .held = "", .arriving = "POST /v1/x HTTP/1.1\r\nA: b\r\n\r\nbody", .want = .{ .bytes = 29, .stop = .end } },
        .{ .held = "POST /v1/x HTTP/1.1\r\nA: b\r\n", .arriving = "\r\nbody", .want = .{ .bytes = 2, .stop = .end } },
        // The ends are found across the bytes already held.
        .{ .held = "POST /v1/x HTTP/1.1\r", .routed = false, .arriving = "\nA", .want = .{ .bytes = 1, .stop = .request_line } },
        .{ .held = "POST /v1/x HTTP/1.1\r\nA: b\r\n\r", .arriving = "\nbody", .want = .{ .bytes = 1, .stop = .end } },
        .{ .held = "A: b\r\n", .arriving = "\n\r\n", .want = .{ .bytes = 3, .stop = .more } },
        // The limit counts held bytes: the last byte that fits may still end the header.
        .{ .held = full[0 .. full.len - 1], .arriving = "ab", .want = .{ .bytes = 1, .stop = .too_large } },
        .{ .held = &full, .arriving = "\r", .want = .{ .bytes = 0, .stop = .too_large } },
        .{ .held = full[0 .. full.len - 4] ++ "\r\n\r", .arriving = "\n", .want = .{ .bytes = 1, .stop = .end } },
    }) |row| try std.testing.expectEqual(row.want, Header.take(row.held, row.routed, row.arriving));
}

test "a line opens only on the Host instance it names, refusing a changed instance, then a fenced Store, then a stopping Host" {
    const host: protocol.InstanceId = @splat(0xab);
    const other: protocol.InstanceId = @splat(0xcd);
    const Row = struct { asked: ?protocol.InstanceId, fenced: bool = false, stopping: bool = false, want: anyerror!void };
    for ([_]Row{
        .{ .asked = null, .want = {} },
        .{ .asked = host, .want = {} },
        .{ .asked = other, .want = error.HostInstanceChanged },
        .{ .asked = other, .fenced = true, .stopping = true, .want = error.HostInstanceChanged },
        .{ .asked = host, .fenced = true, .want = error.CanonicalStoreFailure },
        .{ .asked = null, .fenced = true, .stopping = true, .want = error.CanonicalStoreFailure },
        .{ .asked = host, .stopping = true, .want = error.HostStopping },
        .{ .asked = null, .stopping = true, .want = error.HostStopping },
    }) |row| try std.testing.expectEqual(row.want, (Line{ .asked = row.asked, .host = host, .fenced = row.fenced, .stopping = row.stopping }).admit());
}
