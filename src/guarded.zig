const std = @import("std");

pub fn Guarded(comptime T: type) type {
    return struct {
        const Self = @This();

        mutex: std.Io.Mutex = .init,
        under_lock: T,

        pub fn init(value: T) Self {
            return .{ .under_lock = value };
        }

        pub fn lock(self: *Self, io: std.Io) *T {
            self.mutex.lockUncancelable(io);
            return &self.under_lock;
        }

        pub fn unlock(self: *Self, io: std.Io) void {
            self.mutex.unlock(io);
        }

        pub fn wait(self: *Self, io: std.Io, condition: *std.Io.Condition) void {
            condition.waitUncancelable(io, &self.mutex);
        }
    };
}

test "a guarded value is reached only through its lock, and a wait releases it to the signaller" {
    const Shared = struct { count: u32 = 0, ready: bool = false };
    var shared: Guarded(Shared) = .init(.{});
    var changed: std.Io.Condition = .init;
    const io = std.testing.io;
    const Bump = struct {
        fn run(guarded: *Guarded(Shared), condition: *std.Io.Condition) void {
            for (0..1000) |_| {
                const value = guarded.lock(std.testing.io);
                defer guarded.unlock(std.testing.io);
                value.count += 1;
            }
            const value = guarded.lock(std.testing.io);
            defer guarded.unlock(std.testing.io);
            value.ready = true;
            condition.signal(std.testing.io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Bump.run, .{ &shared, &changed });
    for (0..1000) |_| {
        const value = shared.lock(io);
        defer shared.unlock(io);
        value.count += 1;
    }
    {
        const value = shared.lock(io);
        defer shared.unlock(io);
        while (!value.ready) shared.wait(io, &changed);
    }
    thread.join();
    const value = shared.lock(io);
    defer shared.unlock(io);
    try std.testing.expectEqual(@as(u32, 2000), value.count);
}
