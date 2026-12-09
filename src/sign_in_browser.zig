//! The callback line the person pastes on the browser sign-in page, typed into a locked, wiped page of memory and
//! handed line by line to the worker that checks it, plus the link and what the worker last said about it. An
//! editor buffer the screen keeps, like the other text editors.
const std = @import("std");
const core = @import("sign_in.zig");
const authorize_core = @import("oauth/authorize.zig");
const plan_login = @import("chatgpt_plan_login.zig");

/// A change to the entry: the person typed, erased, confirmed or cleared, or the worker saw a stray paste (one that is
/// not the callback).
pub const Edit = union(enum) { append: []const u8, erase, confirm, clear, stray };

pub const Browser = struct {
    link: @import("bounded.zig").Bounded(plan_login.max_link_bytes),
    entry: [authorize_core.max_request_line_bytes]u8,
    len: usize,
    confirmed: usize,
    overflow: bool,
    stray: bool,
    checking: bool,
    failure: ?core.Failure,

    pub fn init(self: *Browser) void {
        self.link = .{};
        self.len = 0;
        self.confirmed = 0;
        self.overflow = false;
        self.stray = false;
        self.checking = false;
        self.failure = null;
    }

    /// Moves the confirmed lines into `buffer` for the worker and wipes them here.
    pub fn take(browser: *Browser, buffer: []u8) ?usize {
        const moved = @min(browser.confirmed, buffer.len);
        if (moved == 0) return null;
        @memcpy(buffer[0..moved], browser.entry[0..moved]);
        const rest = browser.len - moved;
        std.mem.copyForwards(u8, browser.entry[0..rest], browser.entry[moved..browser.len]);
        std.crypto.secureZero(u8, browser.entry[rest..browser.len]);
        browser.len = rest;
        browser.confirmed -= moved;
        return moved;
    }

    pub fn edit(browser: *Browser, change: Edit) void {
        switch (change) {
            .append => |text| {
                browser.stray = false;
                browser.checking = false;
                if (browser.overflow or text.len >= browser.entry.len - browser.len) {
                    browser.overflow = true;
                    return;
                }
                @memcpy(browser.entry[browser.len..][0..text.len], text);
                browser.len += text.len;
            },
            .erase => {
                if (browser.overflow) return browser.discard();
                if (browser.len == browser.confirmed) return;
                browser.len -= 1;
                browser.entry[browser.len] = 0;
            },
            .confirm => {
                if (browser.overflow) {
                    browser.discard();
                    browser.stray = true;
                    return;
                }
                if (browser.len == browser.confirmed) return;
                browser.entry[browser.len] = '\n';
                browser.len += 1;
                browser.confirmed = browser.len;
                browser.checking = true;
            },
            .stray => {
                browser.stray = true;
                browser.checking = false;
            },
            .clear => {
                std.crypto.secureZero(u8, browser.entry[0..browser.len]);
                browser.len = 0;
                browser.confirmed = 0;
                browser.overflow = false;
                browser.stray = false;
                browser.checking = false;
            },
        }
    }

    /// Records how the worker's browser sign-in failed, in the page's words.
    pub fn fail(browser: *Browser, failure: plan_login.Failure) void {
        browser.failure = failureOf(failure);
    }

    /// Bytes typed after the last confirmed line.
    pub fn typed(browser: *const Browser) usize {
        return browser.len - browser.confirmed;
    }

    fn discard(browser: *Browser) void {
        std.crypto.secureZero(u8, browser.entry[browser.confirmed..browser.len]);
        browser.len = browser.confirmed;
        browser.overflow = false;
    }
};

/// The page's failure for how the browser sign-in failed.
fn failureOf(failure: plan_login.Failure) core.Failure {
    return switch (failure) {
        .invalid_host_id => .host_id,
        .refused => .denied,
        .timed_out => .expired,
        .no_answer_source => .login,
        .callback => .answer,
        .unreachable_service => .unreachable_service,
        .exchange => |cause| switch (cause) {
            .plan_scope_missing => .plan,
            .code_refused => .denied,
            .not_for_this_sign_in, .unreadable => .answer,
        },
    };
}

test "Sign-in paste source moves confirmed lines across reads, keeps typing, and wipes what it moved" {
    const mapped = try @import("os/pages.zig").Mapped(Browser).map();
    defer mapped.unmap();
    const browser = mapped.value;
    browser.init();
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), browser.take(&buffer));
    browser.edit(.{ .append = "not it" });
    try std.testing.expectEqual(@as(?usize, null), browser.take(&buffer));
    browser.edit(.confirm);
    browser.edit(.{ .append = "http://127.0.0.1:1455/" });
    browser.edit(.{ .append = "auth/callback?code=c" });
    browser.edit(.confirm);
    browser.edit(.{ .append = "still typing" });
    var moved: std.ArrayList(u8) = .empty;
    defer moved.deinit(std.testing.allocator);
    var reads: usize = 0;
    while (browser.take(&buffer)) |count| {
        try std.testing.expect(count != 0);
        try moved.appendSlice(std.testing.allocator, buffer[0..count]);
        reads += 1;
    }
    try std.testing.expect(reads > 1);
    try std.testing.expectEqualStrings("not it\nhttp://127.0.0.1:1455/auth/callback?code=c\n", moved.items);
    try std.testing.expectEqualStrings("still typing", browser.entry[0..browser.len]);
    for (browser.entry[browser.len..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    browser.edit(.erase);
    try std.testing.expectEqualStrings("still typin", browser.entry[0..browser.len]);
    for (0..browser.entry.len / 64 + 1) |_| browser.edit(.{ .append = &@as([64]u8, @splat('x')) });
    try std.testing.expect(browser.overflow);
    browser.edit(.confirm);
    try std.testing.expect(browser.stray and !browser.overflow);
    try std.testing.expectEqual(@as(usize, 0), browser.len);
    try std.testing.expectEqual(@as(?usize, null), browser.take(&buffer));
    for (browser.entry) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    browser.edit(.{ .append = "abc" });
    browser.edit(.confirm);
    try std.testing.expect(!browser.stray and browser.checking);
    browser.edit(.{ .append = "def" });
    browser.edit(.clear);
    try std.testing.expectEqual(@as(usize, 0), browser.len);
    try std.testing.expectEqual(@as(?usize, null), browser.take(&buffer));
    for (browser.entry) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "a browser sign-in failure reads as expiry, denial, plan scope, an unusable answer or Host id, or no service" {
    const Row = struct { plan_login.Failure, core.Failure };
    const rows = [_]Row{
        .{ .{ .invalid_host_id = "damaged" }, .host_id },
        .{ .{ .refused = "access_denied" }, .denied },
        .{ .timed_out, .expired },
        .{ .no_answer_source, .login },
        .{ .{ .callback = .state_mismatch }, .answer },
        .{ .{ .callback = .client_id_mismatch }, .answer },
        .{ .{ .callback = .missing_client_id }, .answer },
        .{ .{ .callback = .damaged }, .answer },
        .{ .{ .unreachable_service = "connection refused" }, .unreachable_service },
        .{ .{ .exchange = .plan_scope_missing }, .plan },
        .{ .{ .exchange = .code_refused }, .denied },
        .{ .{ .exchange = .not_for_this_sign_in }, .answer },
        .{ .{ .exchange = .unreadable }, .answer },
    };
    var covered: std.EnumSet(std.meta.Tag(plan_login.Failure)) = .empty;
    for (rows) |row| {
        covered.insert(std.meta.activeTag(row[0]));
        try std.testing.expectEqual(row[1], failureOf(row[0]));
    }
    try std.testing.expect(covered.eql(.full));
}
