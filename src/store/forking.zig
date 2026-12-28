const std = @import("std");
const store_core = @import("Store.zig");
const transition = @import("transition.zig");
const fork_domain = @import("domain/fork.zig");
const session_id = @import("../session_id.zig");

const Store = store_core.Store;
const Lane = store_core.Lane;
const Faults = store_core.Faults;

pub fn openFork(self: *Store, io: std.Io, source: []const u8, message: ?u64, faults: Faults) !fork_domain.Opened {
    if (source.len != session_id.bytes) return .{ .refused = .session_not_found };
    return self.queue().write(openForkHeld, self.bindToRef(source), .{ io, source, message, faults });
}

fn openForkHeld(lane: *Lane, io: std.Io, source: []const u8, message: ?u64, faults: Faults) !fork_domain.Opened {
    return transition.apply(lane, fork_domain.Open, .{ .source = source, .message = message, .io = io }, faults);
}

pub fn forkPage(self: *Store, io: std.Io, fork: []const u8, window: u32, faults: Faults) !fork_domain.Paged {
    std.debug.assert(window != 0 and window <= fork_domain.window_positions);
    if (fork.len != session_id.bytes) return .not_open;
    return self.queue().write(forkPageHeld, self.bindToRef(fork), .{ io, fork, window, faults });
}

fn forkPageHeld(lane: *Lane, io: std.Io, fork: []const u8, window: u32, faults: Faults) !fork_domain.Paged {
    var scratch: fork_domain.Page.Scratch = undefined;
    return transition.apply(lane, fork_domain.Page, .{ .fork = fork, .window = window, .scratch = &scratch, .io = io }, faults);
}

pub fn sealFork(self: *Store, fork: []const u8, faults: Faults) !fork_domain.Sealed {
    if (fork.len != session_id.bytes) return .not_open;
    return self.queue().write(sealForkHeld, self.bindToRef(fork), .{ fork, faults });
}

fn sealForkHeld(lane: *Lane, fork: []const u8, faults: Faults) !fork_domain.Sealed {
    var scratch: fork_domain.Seal.Scratch = undefined;
    return transition.apply(lane, fork_domain.Seal, .{ .fork = fork, .scratch = &scratch }, faults);
}
