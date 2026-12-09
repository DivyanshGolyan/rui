const std = @import("std");

pub fn Guarded(comptime T: type) type {
    return struct {
        const Self = @This();

        mutex: std.Io.Mutex = .init,
        under_lock: T,

        pub fn init(value: T) Self {
            return .{ .under_lock = value };
        }

        pub fn lock(self: *Self, io: std.Io) Held {
            self.mutex.lockUncancelable(io);
            return .{ .value = &self.under_lock, .mutex = &self.mutex };
        }

        pub const Held = struct {
            value: *T,
            mutex: *std.Io.Mutex,

            pub fn unlock(self: Held, io: std.Io) void {
                self.mutex.unlock(io);
            }

            pub fn wait(self: Held, io: std.Io, condition: *std.Io.Condition) void {
                condition.waitUncancelable(io, self.mutex);
            }
        };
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
                const held = guarded.lock(std.testing.io);
                defer held.unlock(std.testing.io);
                held.value.count += 1;
            }
            const held = guarded.lock(std.testing.io);
            defer held.unlock(std.testing.io);
            held.value.ready = true;
            condition.signal(std.testing.io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Bump.run, .{ &shared, &changed });
    for (0..1000) |_| {
        const held = shared.lock(io);
        defer held.unlock(io);
        held.value.count += 1;
    }
    {
        const held = shared.lock(io);
        defer held.unlock(io);
        while (!held.value.ready) held.wait(io, &changed);
    }
    thread.join();
    const held = shared.lock(io);
    defer held.unlock(io);
    try std.testing.expectEqual(@as(u32, 2000), held.value.count);
}
