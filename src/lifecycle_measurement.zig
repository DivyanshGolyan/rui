const std = @import("std");
const Timestamp = std.Io.Clock.Timestamp;

pub const trace_interval_ms = 100;

pub const Boundary = struct { start_ns: u64, end_ns: u64, wait_ns: u64 };

pub const Service = struct { boundary: ?Boundary, lifecycle_gap_ns: ?u64 };

pub const Stop = struct { boundary: ?Boundary, lifecycle_gap_ns: u64 };

pub const Measurement = struct {
    last_service_at: ?Timestamp = null,
    next_trace_at: ?Timestamp = null,
    maximum_gap_ns: u64 = 0,
    wait_since_service_ns: u64 = 0,

    pub fn waited(self: *Measurement, from: Timestamp, to: Timestamp) void {
        self.wait_since_service_ns += @intCast(from.durationTo(to).raw.nanoseconds);
    }

    pub fn serviced(self: *Measurement, observed: Timestamp) Service {
        const boundary = self.close(observed);
        self.last_service_at = observed;
        self.wait_since_service_ns = 0;
        const due = if (self.next_trace_at) |deadline| deadline.compare(.lte, observed) else true;
        if (!due) return .{ .boundary = boundary, .lifecycle_gap_ns = null };
        self.next_trace_at = observed.addDuration(.{ .raw = .fromMilliseconds(trace_interval_ms), .clock = .awake });
        return .{ .boundary = boundary, .lifecycle_gap_ns = self.maximum_gap_ns };
    }

    pub fn stopped(self: *Measurement, observed: Timestamp) Stop {
        return .{ .boundary = self.close(observed), .lifecycle_gap_ns = self.maximum_gap_ns };
    }

    fn close(self: *Measurement, observed: Timestamp) ?Boundary {
        const last = self.last_service_at orelse return null;
        self.maximum_gap_ns = @max(self.maximum_gap_ns, @as(u64, @intCast(last.durationTo(observed).raw.nanoseconds)));
        return .{ .start_ns = @intCast(last.raw.nanoseconds), .end_ns = @intCast(observed.raw.nanoseconds), .wait_ns = self.wait_since_service_ns };
    }
};

const ms = 1_000_000;

fn at(milliseconds: i96) Timestamp {
    return .{ .raw = .fromNanoseconds(milliseconds * ms), .clock = .awake };
}

test "lifecycle service traces each boundary with its wait, and the widest gap at most once per interval and at stop" {
    const Event = union(enum) {
        wait: [2]i96,
        service: struct { at: i96, want: Service },
        stop: struct { at: i96, want: Stop },
    };
    const events = [_]Event{
        .{ .service = .{ .at = 1000, .want = .{ .boundary = null, .lifecycle_gap_ns = 0 } } },
        .{ .wait = .{ 1001, 1004 } },
        .{ .wait = .{ 1005, 1006 } },
        .{ .service = .{ .at = 1010, .want = .{ .boundary = .{ .start_ns = 1000 * ms, .end_ns = 1010 * ms, .wait_ns = 4 * ms }, .lifecycle_gap_ns = null } } },
        .{ .service = .{ .at = 1050, .want = .{ .boundary = .{ .start_ns = 1010 * ms, .end_ns = 1050 * ms, .wait_ns = 0 }, .lifecycle_gap_ns = null } } },
        .{ .service = .{ .at = 1060, .want = .{ .boundary = .{ .start_ns = 1050 * ms, .end_ns = 1060 * ms, .wait_ns = 0 }, .lifecycle_gap_ns = null } } },
        .{ .service = .{ .at = 1099, .want = .{ .boundary = .{ .start_ns = 1060 * ms, .end_ns = 1099 * ms, .wait_ns = 0 }, .lifecycle_gap_ns = null } } },
        .{ .service = .{ .at = 1100, .want = .{ .boundary = .{ .start_ns = 1099 * ms, .end_ns = 1100 * ms, .wait_ns = 0 }, .lifecycle_gap_ns = 40 * ms } } },
        .{ .service = .{ .at = 1105, .want = .{ .boundary = .{ .start_ns = 1100 * ms, .end_ns = 1105 * ms, .wait_ns = 0 }, .lifecycle_gap_ns = null } } },
        .{ .wait = .{ 1106, 1107 } },
        .{ .stop = .{ .at = 1170, .want = .{ .boundary = .{ .start_ns = 1105 * ms, .end_ns = 1170 * ms, .wait_ns = 1 * ms }, .lifecycle_gap_ns = 65 * ms } } },
    };
    var measurement: Measurement = .{};
    for (events) |event| switch (event) {
        .wait => |span| measurement.waited(at(span[0]), at(span[1])),
        .service => |service| try std.testing.expectEqualDeep(service.want, measurement.serviced(at(service.at))),
        .stop => |stop| try std.testing.expectEqualDeep(stop.want, measurement.stopped(at(stop.at))),
    };
    var unserved: Measurement = .{};
    unserved.waited(at(0), at(5));
    try std.testing.expectEqualDeep(Stop{ .boundary = null, .lifecycle_gap_ns = 0 }, unserved.stopped(at(10)));
}
