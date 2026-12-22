const std = @import("std");
const builtin = @import("builtin");
const input_media = @import("../input_media.zig");

pub const max_bytes = 16 * 1024 * 1024;
const allocator = std.heap.page_allocator;

pub const command_key = builtin.os.tag == .macos;

pub fn read(io: std.Io, environment: *const std.process.Environ.Map) !?[]u8 {
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY" }) |name| {
        if (environment.contains(name)) return null;
    }

    return switch (builtin.os.tag) {
        .macos => blk: {
            var result: MacResult = null;
            if (!rui_clipboard_macos_read(max_bytes, &result, receiveMacImage)) return error.ClipboardFileUnreadable;
            break :blk result;
        },
        .linux => readLinux(io, environment),
        else => null,
    };
}

const MacResult = (std.mem.Allocator.Error || error{AnimatedImage})!?[]u8;
extern fn rui_clipboard_macos_read(
    limit: usize,
    context: *MacResult,
    receive: *const fn (*MacResult, [*]const u8, usize) callconv(.c) bool,
) bool;

fn receiveMacImage(result: *MacResult, data: [*]const u8, length: usize) callconv(.c) bool {
    if (length == 0 or length > max_bytes) return false;
    const bytes = data[0..length];
    const valid = validImage(bytes) catch |err| {
        result.* = err;
        return true;
    };
    if (!valid) return false;
    result.* = allocator.dupe(u8, bytes) catch |err| err;
    return true;
}

fn validImage(bytes: []const u8) error{AnimatedImage}!bool {
    _ = input_media.inspect(bytes, null, .{ .max_bytes = max_bytes }) catch |err| switch (err) {
        error.AnimatedImage => return error.AnimatedImage,
        else => return false,
    };
    return true;
}

/// WSLg: hands Windows clipboard images to Wayland only as BMP, and Windows Terminal keeps Ctrl+V for text.
const Sources = struct {
    windows: bool,
    wayland: bool,
    x11: bool,

    fn of(environment: *const std.process.Environ.Map) Sources {
        return .{
            .windows = environment.contains("WSL_INTEROP") or environment.contains("WSL_DISTRO_NAME"),
            .wayland = environment.contains("WAYLAND_DISPLAY"),
            .x11 = environment.contains("DISPLAY"),
        };
    }

    fn any(self: Sources) bool {
        return self.windows or self.wayland or self.x11;
    }

    /// WSL: a cold powershell.exe start takes over a second.
    fn deadline(self: Sources) std.Io.Duration {
        return .fromMilliseconds(if (self.windows) 5000 else 1000);
    }
};

const windows_clipboard_script =
    "Add-Type -AssemblyName System.Windows.Forms,System.Drawing;" ++
    "$o=[Console]::OpenStandardOutput();" ++
    "$d=[Windows.Forms.Clipboard]::GetDataObject();" ++
    "foreach($t in @('image/gif','GIF','image/webp','WebP')){if($d -and $d.GetDataPresent($t,$false)){$r=$d.GetData($t,$false);if($r -is [IO.Stream]){$r.CopyTo($o);exit 0}}};" ++
    "$i=[Windows.Forms.Clipboard]::GetImage();" ++
    "if($i){$m=[IO.MemoryStream]::new();$i.Save($m,[Drawing.Imaging.ImageFormat]::Png);$o.Write($m.ToArray(),0,$m.Length);$o.Flush();exit 0};" ++
    "$f=[Windows.Forms.Clipboard]::GetFileDropList();" ++
    "if($f.Count -eq 1 -and [IO.FileInfo]::new($f[0]).Length -le " ++ std.fmt.comptimePrint("{d}", .{max_bytes}) ++ "){$b=[IO.File]::ReadAllBytes($f[0]);$o.Write($b,0,$b.Length);$o.Flush();exit 0};" ++
    "exit 1";
const windows_argv = [_][]const u8{ "powershell.exe", "-NoProfile", "-NonInteractive", "-STA", "-Command", windows_clipboard_script };

fn readLinux(io: std.Io, environment: *const std.process.Environ.Map) !?[]u8 {
    const sources = Sources.of(environment);
    if (!sources.any()) return null;

    const Result = union(enum) { read: anyerror!?[]u8, deadline: std.Io.Cancelable!void };
    var storage: [2]Result = undefined;
    var pending = std.Io.Select(Result).init(io, &storage);
    defer while (pending.cancel()) |result| switch (result) {
        .read => |outcome| if (outcome catch null) |bytes| allocator.free(bytes),
        .deadline => {},
    };
    try pending.concurrent(.read, readLinuxSources, .{ io, environment, sources });
    try pending.concurrent(.deadline, std.Io.sleep, .{ io, sources.deadline(), .awake });
    return switch (try pending.await()) {
        .read => |outcome| outcome,
        .deadline => null,
    };
}

fn readLinuxSources(io: std.Io, environment: *const std.process.Environ.Map, sources: Sources) !?[]u8 {
    if (sources.windows) if (try runClipboard(io, environment, &windows_argv, .image)) |bytes| return bytes;
    if (sources.wayland) {
        const list = [_][]const u8{ "wl-paste", "--list-types" };
        if (try readOffered(io, environment, &list, &.{ "wl-paste", "--no-newline", "--type" })) |bytes| return bytes;
    }
    const xclip = [_][]const u8{ "xclip", "-selection", "clipboard", "-out", "-target" };
    if (sources.x11) return readOffered(io, environment, &(xclip ++ .{"TARGETS"}), &xclip);
    return null;
}

fn readOffered(io: std.Io, environment: *const std.process.Environ.Map, list: []const []const u8, comptime request: []const []const u8) !?[]u8 {
    const offers = try runClipboard(io, environment, list, .targets) orelse return null;
    defer allocator.free(offers);
    var names = std.EnumArray(input_media.Format, ?[]const u8).initFill(null);
    var lines = std.mem.tokenizeAny(u8, offers, "\r\n");
    while (lines.next()) |name| {
        const format = input_media.Format.fromMime(name) orelse continue;
        names.set(format, name);
    }
    for (input_media.Format.original_before_preview) |format| {
        const target = names.get(format) orelse continue;
        if (try runClipboard(io, environment, request ++ .{target}, .image)) |bytes| return bytes;
    }
    return null;
}

fn runClipboard(io: std.Io, environment: *const std.process.Environ.Map, argv: []const []const u8, output: enum { targets, image }) !?[]u8 {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = environment,
        .stdout_limit = .limited(max_bytes),
        .stderr_limit = .limited(8192),
    }) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return null,
        else => return err,
    };
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (result.term == .exited and result.term.exited == 0 and (output == .targets or try validImage(result.stdout))) return result.stdout;
    allocator.free(result.stdout);
    return null;
}

test "SUI-119 clipboard image reads the supported local clipboard" {
    {
        var environment = std.process.Environ.Map.init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("WAYLAND_DISPLAY", "wayland-0");
        try environment.put("DISPLAY", ":0");
        try environment.put("WSL_DISTRO_NAME", "Ubuntu");
        for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY" }) |name| {
            try environment.put(name, "set");
            try std.testing.expectEqual(null, try read(std.testing.io, &environment));
            _ = environment.swapRemove(name);
        }
    }
    if (builtin.os.tag != .linux) return;
    const testing = std.testing;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(testing.io, &path)];
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("PATH", root);
    const block = try environment.createPosixBlock(testing.allocator, .{});
    defer block.deinit(testing.allocator);
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = .{ .block = block } });
    defer threaded.deinit();
    const io = threaded.io();

    const png = @embedFile("../codecs/fixtures/image-input/pixel.png");
    const jpeg = @embedFile("../testing/fixtures/input-baseline.jpg");
    const x11_png = @embedFile("../codecs/fixtures/image-input/pixel-multi-window.png");
    try fixture.dir.writeFile(io, .{ .sub_path = "image.png", .data = png });
    try fixture.dir.writeFile(io, .{ .sub_path = "image.jpg", .data = jpeg });
    try fixture.dir.writeFile(io, .{ .sub_path = "image.gif", .data = input_media.gif_fixture });
    try fixture.dir.writeFile(io, .{ .sub_path = "animated.gif", .data = input_media.animated_gif });
    try fixture.dir.writeFile(io, .{ .sub_path = "image.webp", .data = input_media.webp_fixture });
    try fixture.dir.writeFile(io, .{ .sub_path = "x11.png", .data = x11_png });
    try fixture.dir.writeFile(io, .{
        .sub_path = "powershell.exe",
        .data =
        \\#!/bin/sh
        \\[ "$1 $2 $3 $4" = '-NoProfile -NonInteractive -STA -Command' ] || exit 2
        \\case "$5" in *GetImage*GetFileDropList*Length*) ;; *) exit 2 ;; esac
        \\case "$FIXTURE_WINDOWS" in
        \\  jpeg) exec /bin/cat "$PATH/image.jpg" ;;
        \\  text) printf 'not an image'; exit 0 ;;
        \\esac
        \\exit 1
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    try fixture.dir.writeFile(io, .{
        .sub_path = "wl-paste",
        .data =
        \\#!/bin/sh
        \\case "$FIXTURE_WAYLAND:$*" in
        \\  gif:--list-types) printf 'text/plain\nimage/png\nImage/GIF\n'; exit 0 ;;
        \\  webp:--list-types) printf 'image/png\nimage/webp\n'; exit 0 ;;
        \\  animated:--list-types) printf 'image/png\nimage/gif\n'; exit 0 ;;
        \\  *:--list-types) printf 'text/plain\nimage/%s\n' "$FIXTURE_WAYLAND"; exit 0 ;;
        \\  png:--no-newline\ --type\ image/png) exec /bin/cat "$PATH/image.png" ;;
        \\  jpeg:--no-newline\ --type\ image/jpeg) exec /bin/cat "$PATH/image.jpg" ;;
        \\  gif:--no-newline\ --type\ Image/GIF) exec /bin/cat "$PATH/image.gif" ;;
        \\  animated:--no-newline\ --type\ image/gif) exec /bin/cat "$PATH/animated.gif" ;;
        \\  gif:*image/png|webp:*image/png|animated:*image/png) exec /bin/cat "$PATH/image.png" ;;
        \\  webp:--no-newline\ --type\ image/webp) exec /bin/cat "$PATH/image.webp" ;;
        \\  text:*) printf 'not an image'; exit 0 ;;
        \\esac
        \\exit 1
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    try fixture.dir.writeFile(io, .{
        .sub_path = "xclip",
        .data =
        \\#!/bin/sh
        \\[ "$FIXTURE_X11" = png ] || exit 1
        \\[ "$*" = '-selection clipboard -out -target TARGETS' ] && { printf 'text/plain\nIMAGE/Png\n'; exit 0; }
        \\[ "$*" = '-selection clipboard -out -target IMAGE/Png' ] || exit 1
        \\exec /bin/cat "$PATH/x11.png"
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });

    const Holds = enum { png, jpeg, gif, webp, text, empty };
    const Expected = enum { none, windows, wayland_png, wayland_jpeg, wayland_gif, wayland_webp, x11 };
    for ([_]struct { wsl: ?[]const u8 = null, wayland: bool = false, x11: bool = false, windows: Holds = .empty, wayland_holds: Holds = .empty, x11_holds: Holds = .empty, expected: Expected }{
        .{ .windows = .jpeg, .wayland_holds = .png, .x11_holds = .png, .expected = .none },
        .{ .wayland = true, .x11 = true, .wayland_holds = .png, .x11_holds = .png, .expected = .wayland_png },
        .{ .wayland = true, .wayland_holds = .jpeg, .expected = .wayland_jpeg },
        .{ .wayland = true, .wayland_holds = .gif, .expected = .wayland_gif },
        .{ .wayland = true, .wayland_holds = .webp, .expected = .wayland_webp },
        .{ .wayland = true, .wayland_holds = .text, .expected = .none },
        .{ .wayland = true, .x11 = true, .wayland_holds = .empty, .x11_holds = .png, .expected = .x11 },
        .{ .x11 = true, .wayland_holds = .png, .x11_holds = .png, .expected = .x11 },
        .{ .wsl = "WSL_DISTRO_NAME", .windows = .jpeg, .wayland_holds = .png, .expected = .windows },
        .{ .wsl = "WSL_INTEROP", .windows = .jpeg, .expected = .windows },
        .{ .wsl = "WSL_DISTRO_NAME", .windows = .text, .expected = .none },
        .{ .wsl = "WSL_DISTRO_NAME", .wayland = true, .x11 = true, .windows = .jpeg, .wayland_holds = .png, .x11_holds = .png, .expected = .windows },
        .{ .wsl = "WSL_DISTRO_NAME", .wayland = true, .windows = .text, .wayland_holds = .png, .expected = .wayland_png },
        .{ .wsl = "WSL_DISTRO_NAME", .wayland = true, .windows = .empty, .wayland_holds = .png, .expected = .wayland_png },
        .{ .wsl = "WSL_DISTRO_NAME", .wayland = true, .x11 = true, .expected = .none },
    }) |case| {
        for ([_][]const u8{ "WSL_DISTRO_NAME", "WSL_INTEROP", "WAYLAND_DISPLAY", "DISPLAY" }) |name| _ = environment.swapRemove(name);
        if (case.wsl) |name| try environment.put(name, "set");
        if (case.wayland) try environment.put("WAYLAND_DISPLAY", "wayland-0");
        if (case.x11) try environment.put("DISPLAY", ":0");
        try environment.put("FIXTURE_WINDOWS", @tagName(case.windows));
        try environment.put("FIXTURE_WAYLAND", @tagName(case.wayland_holds));
        try environment.put("FIXTURE_X11", @tagName(case.x11_holds));
        const expected: ?[]const u8 = switch (case.expected) {
            .none => null,
            .windows, .wayland_jpeg => jpeg,
            .wayland_png => png,
            .wayland_gif => input_media.gif_fixture,
            .wayland_webp => input_media.webp_fixture,
            .x11 => x11_png,
        };
        const bytes = try read(io, &environment);
        defer if (bytes) |held| allocator.free(held);
        if (expected) |want| try testing.expectEqualSlices(u8, want, bytes orelse return error.TestUnexpectedResult) else try testing.expectEqual(null, bytes);
    }

    try environment.put("WAYLAND_DISPLAY", "wayland-0");
    try environment.put("FIXTURE_WINDOWS", "jpeg");
    try environment.put("FIXTURE_WAYLAND", "png");
    try fixture.dir.deleteFile(io, "powershell.exe");
    {
        const bytes = (try read(io, &environment)) orelse return error.TestUnexpectedResult;
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, png, bytes);
    }
    try environment.put("FIXTURE_WAYLAND", "animated");
    try testing.expectError(error.AnimatedImage, read(io, &environment));
    try fixture.dir.deleteFile(io, "wl-paste");
    try fixture.dir.deleteFile(io, "xclip");
    try environment.put("DISPLAY", ":0");
    try testing.expectEqual(null, try read(io, &environment));
}

test "macOS clipboard image receiver keeps supported bytes and rejects invalid files" {
    const png = @embedFile("../codecs/fixtures/image-input/pixel.png");
    const jpeg = @embedFile("../testing/fixtures/input-baseline.jpg");
    for ([_][]const u8{ png, jpeg, input_media.gif_fixture, input_media.webp_fixture }) |bytes| {
        var result: MacResult = null;
        try std.testing.expect(receiveMacImage(&result, bytes.ptr, bytes.len));
        const image = try result orelse return error.TestUnexpectedResult;
        defer allocator.free(image);
        try std.testing.expectEqualSlices(u8, bytes, image);
    }
    for ([_][]const u8{ input_media.animated_gif, input_media.animated_webp }) |bytes| {
        var animated: MacResult = null;
        try std.testing.expect(receiveMacImage(&animated, bytes.ptr, bytes.len));
        try std.testing.expectError(error.AnimatedImage, animated);
    }
    var result: MacResult = null;
    for ([_][]const u8{ "not an image", png[0..12], jpeg[0..12] }) |bytes| {
        try std.testing.expect(!receiveMacImage(&result, bytes.ptr, bytes.len));
        try std.testing.expectEqual(null, try result);
    }
}
