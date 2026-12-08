//! The chat info panel's last read of its Session: a runtime cache beside the panel, refreshed from
//! the Host, never edited by the person. Whether the read or the status capture failed goes with it.
const status = @import("status_page.zig");

/// Holds the last Session read and whether a read has ever succeeded.
session: status.Session = undefined,
ready: bool = false,
read_failed: bool = false,
capture_failed: bool = false,

const Self = @This();

/// Reads the Session through `read`; a failed read keeps the last good one and says it failed.
pub fn refresh(self: *Self, context: *anyopaque, read: *const fn (*anyopaque, *status.Session) anyerror!void) void {
    read(context, &self.session) catch {
        self.read_failed = true;
        return;
    };
    self.read_failed = false;
    self.ready = true;
}

/// Whether the last read or status capture failed.
pub fn failed(self: *const Self) bool {
    return self.read_failed or self.capture_failed;
}
