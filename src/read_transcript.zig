const std = @import("std");
const tool_delivery = @import("tool_delivery.zig");
const protocol = @import("protocol.zig");
const core = @import("core_tools.zig");
const storage = @import("store.zig");
const utf8_validation = @import("utf8_validation.zig");
const outcome_code = @import("outcome_code.zig");
const content_value = @import("content_value.zig");
const part_text = @import("part_text.zig");
const entry_text = @import("entry_text.zig");
const transcript_read = @import("transcript_read.zig");
const transcript_outline = @import("transcript_outline.zig");

const window_bytes = 16 * 1024;
const HostedReference = content_value.Reference;
const max_hosted_texts = @typeInfo(@FieldType(protocol.ActivityItem.HostedBody, "list")).array.len;

pub fn run(store: *storage.Store, arena: std.mem.Allocator, input: *const storage.CoreActionInput, faults: storage.Faults) !void {
    const arguments = try arena.create(core.ReadTranscript);
    arguments.* = .{};
    const check: core.ReadTranscriptCheck = if (input.arguments.reference.length > core.read_transcript_max_argument_bytes)
        .{ .rejected = "the arguments take more than 4096 bytes" }
    else check: {
        const bytes = try arena.alloc(u8, @intCast(input.arguments.reference.length));
        try store.readCoreArguments(input, bytes);
        break :check try core.checkReadTranscript(arena, bytes, arguments);
    };
    if (check == .rejected) return fail(store, arena, input, check.rejected, faults);
    const session = if (arguments.id) |id| id.slice() else input.session.slice();
    const result = render(store, arena, session, arguments) catch |err|
        return fail(store, arena, input, transcript_read.failure(err, arguments.full != null) orelse return err, faults);
    _ = try tool_delivery.deliver(store, .{ .core = input.binding }, .succeeded, .{ .text = result }, faults);
}

fn fail(store: *storage.Store, arena: std.mem.Allocator, input: *const storage.CoreActionInput, reason: []const u8, faults: storage.Faults) !void {
    const text = try refusal(arena, reason);
    _ = try tool_delivery.deliver(store, .{ .core = input.binding }, .failed, .{ .text = text }, faults);
}

pub fn refusal(arena: std.mem.Allocator, reason: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Rui could not read the transcript: {s}.", .{reason});
}

pub const Reading = struct {
    arguments: core.ReadTranscript = .{},
    request: protocol.ActivityPage = .{},
    page: protocol.ActivityFacts = undefined,
    previews: [protocol.ActivityPage.items]storage.LaneUnit.Transcript.Preview = undefined,
    walk: ?*storage.LaneUnit.Parts = null,
    index: usize = 0,
    collected: [protocol.ActivityPage.items]?PartsView = @splat(null),
    full_text: ?struct { text: []const u8, total: u64 } = null,
    windows: std.ArrayList(Window) = .empty,
    pending: usize = 0,
    input: storage.LaneUnit.Transcript = undefined,

    const Window = struct {
        source: storage.StoredContent,
        start: u64,
        into: []u8,

        pub fn request(win: Window, db: *storage.Store, lane: *storage.Store.WaitingLane, active: *?storage.ContentReader) storage.LaneUnit.Request {
            if (active.*) |*reader| reader.close();
            active.* = @as(storage.ContentReader, undefined);
            active.*.?.openReply(db.locate(lane, win.source), false);
            return .{ .arguments = .{ .reader = &active.*.?, .start = win.start, .into = win.into } };
        }
    };
    const PartsView = struct { count: usize, images: usize, shown: []const u8 };

    const PartSource = struct {
        walk: *storage.LaneUnit.Parts,
        index: usize = 0,
        pub const Stop = void;

        pub fn next(src: *PartSource) !?content_value.Part {
            if (src.index == src.walk.slice().len) return null;
            const part = src.walk.slice()[src.index];
            src.index += 1;
            return .{ .ordinal = part.ordinal, .reference = part.reference, .kind = part.kind };
        }

        pub fn text(src: *PartSource, part: content_value.Part, start_at: u64, count: u64, sink: *Sink) !?void {
            const saved = src.walk.slice()[part.ordinal];
            try sink.read(.{ .content_id = saved.content_id, .reference = part.reference }, start_at, @intCast(count));
            return null;
        }
    };

    const Sink = struct {
        self: *Reading,
        arena: std.mem.Allocator,
        bytes: []u8,
        used: usize = 0,

        pub fn feed(sink: *Sink, bytes: []const u8) !void {
            @memcpy(sink.bytes[sink.used..][0..bytes.len], bytes);
            sink.used += bytes.len;
        }

        fn read(sink: *Sink, source: storage.StoredContent, start_at: u64, count: usize) !void {
            if (count == 0) return;
            try sink.self.windows.append(sink.arena, .{ .source = source, .start = start_at, .into = sink.bytes[sink.used..][0..count] });
            sink.used += count;
        }
    };

    pub fn nextWindow(self: *Reading) ?Window {
        if (self.pending == self.windows.items.len) return null;
        defer self.pending += 1;
        return self.windows.items[self.pending];
    }

    pub fn partsRead(self: *Reading, arena: std.mem.Allocator) !void {
        const walk = self.walk.?;
        var src: PartSource = .{ .walk = walk };
        var images: usize = 0;
        for (walk.slice()) |part| images += @intFromBool(part.kind == .image);
        const total = try part_text.length(&src);
        const offset = self.arguments.offset;
        if (offset > total) return error.InvalidOffset;
        const max: usize = if (self.arguments.full != null) window_bytes else if (self.page.items[self.index].value == .tool_result) 0 else 100;
        const bytes = try arena.alloc(u8, @intCast(@min(total - offset, max)));
        var sink: Sink = .{ .self = self, .arena = arena, .bytes = bytes };
        src.index = 0;
        _ = try part_text.write(&src, .{ .start = offset, .length = bytes.len }, &sink);
        if (sink.used != bytes.len) return error.ShortCanonicalRead;
        if (self.arguments.full != null) self.full_text = .{ .text = bytes, .total = total };
        self.collected[self.index] = .{ .count = walk.slice().len, .images = images, .shown = bytes };
    }

    pub fn acceptRound(self: *Reading, arena: std.mem.Allocator, completed: storage.LaneUnit.Result) !?storage.LaneUnit.Request {
        switch (completed) {
            .transcript => |result| {
                try result;
                if (self.input == .entry) self.page.items[0] = self.input.entry.read.item;
            },
            .parts => |result| {
                if (try result == .more) return .{ .parts = self.walk.? };
                try self.partsRead(arena);
            },
            .arguments => |window| {
                try window.result;
                return null;
            },
            else => unreachable,
        }
        return self.advance(arena);
    }

    pub fn advance(self: *Reading, arena: std.mem.Allocator) !?storage.LaneUnit.Request {
        if (self.arguments.diagnostic != null) return null;
        const count = switch (self.input) {
            .entry => 1,
            .page => self.page.count,
            .search => |search| search.facts.count,
        };
        while (self.index < count) : (self.index += 1) {
            const body = self.page.items[self.index].body();
            if (body == .value and body.value == .parts) {
                if (self.collected[self.index] == null) {
                    if (self.walk == null) {
                        self.walk = try arena.create(storage.LaneUnit.Parts);
                        self.walk.?.* = .{ .arena = arena };
                    }
                    self.walk.?.start(self.previews[self.index].stored orelse return error.CorruptStore);
                    return .{ .parts = self.walk.? };
                }
            } else if (self.arguments.full != null) try self.planFull(arena);
            if (self.arguments.full != null) break;
        }
        return null;
    }

    fn planFull(self: *Reading, arena: std.mem.Allocator) !void {
        const body = self.page.items[self.index].body();
        const saved = &self.previews[self.index];
        const offset = self.arguments.offset;
        var lengths: [max_hosted_texts]u64 = undefined;
        const count: usize = switch (body) {
            .value => |value| blk: {
                saved.fields[0] = saved.stored orelse return error.CorruptStore;
                lengths[0] = value.text.length;
                break :blk 1;
            },
            .call => |call| blk: {
                lengths[0] = CallField.of(call.name, unavailable_name).length();
                lengths[1] = CallField.of(call.arguments, unavailable_arguments).length();
                break :blk 2;
            },
            .hosted => |hosted| blk: {
                for (hosted.refs(), 0..) |ref, i| lengths[i] = ref.length;
                break :blk hosted.len;
            },
            .report => |report| {
                var line: [outcome_code.max_report_bytes]u8 = undefined;
                const text = report.joined(&line);
                const win = try transcript_read.Joined.window(.{ .lengths = &.{text.len} }, offset, window_bytes);
                self.full_text = .{ .text = try arena.dupe(u8, text[@intCast(offset)..][0..win.bytes]), .total = text.len };
                return;
            },
            .none, .unavailable => return if (offset == 0) {} else error.InvalidOffset,
        };
        const joined: transcript_read.Joined = .{ .lengths = lengths[0..count] };
        var win = try joined.window(offset, window_bytes);
        const bytes = try arena.alloc(u8, win.bytes);
        self.full_text = .{ .text = bytes, .total = joined.total() };
        var sink: Sink = .{ .self = self, .arena = arena, .bytes = bytes };
        while (win.next()) |segment| switch (segment) {
            .separator => try sink.feed("\n"),
            .piece => |at| if (saved.fields[at.index]) |source| {
                try sink.read(source, at.start, at.length);
            } else {
                if (body != .call) return error.CorruptStore;
                const missing: []const u8 = if (at.index == 0) unavailable_name else unavailable_arguments;
                try sink.feed(missing[@intCast(at.start)..][0..at.length]);
            },
        };
    }

    pub fn failure(self: *const Reading, arena: std.mem.Allocator, err: anyerror) !struct { succeeded: bool, text: []const u8 } {
        if (self.arguments.diagnostic != null and err == error.ContentNotFound) return .{ .succeeded = true, .text = no_diagnostic };
        const reason = transcript_read.failure(err, self.arguments.full != null) orelse return err;
        return .{ .succeeded = false, .text = try refusal(arena, reason) };
    }

    pub fn start(self: *Reading, arena: std.mem.Allocator, session: []const u8) !storage.LaneUnit.Transcript {
        try prepare(&self.request, if (self.arguments.id) |*id| id.slice() else session, &self.arguments);
        if (self.arguments.query) |query| {
            const search = try arena.create(storage.LaneUnit.Transcript.Search);
            search.init(searchRequest(&self.request, query), .{ .items = &self.page.items, .previews = &self.previews });
            self.input = .{ .search = search };
        } else if (self.arguments.full orelse self.arguments.diagnostic) |address| {
            const entry = try arena.create(storage.LaneUnit.Transcript.Entry);
            entry.init(.{ .session = self.request.session, .position = address.position, .ordinal = address.ordinal.? }, if (self.arguments.diagnostic != null) .diagnostic else .{ .full = &self.previews[0] });
            self.input = .{ .entry = entry };
        } else {
            self.input = .{ .page = .{
                .workspace = try arena.create(storage.LaneUnit.Transcript.Workspace),
                .request = &self.request,
                .page = &self.page,
                .previews = &self.previews,
            } };
        }
        return self.input;
    }

    pub fn finish(self: *Reading, arena: std.mem.Allocator) ![]const u8 {
        var output: std.Io.Writer.Allocating = .init(arena);
        const out = &output.writer;
        const session = self.request.session.slice();
        if (self.arguments.diagnostic != null) return explainEntry(arena, session, &self.page.items[self.index]);
        if (self.full_text) |result| {
            try writeFull(out, session, &self.page.items[self.index], self.arguments.offset, result.text, result.total);
            return output.written();
        }
        if (self.input == .search) {
            const facts = &self.input.search.facts;
            try writeSearchHeading(out, session);
            for (facts.items[0..facts.count], 0..) |*match, i| {
                try self.writeItem(out, i);
                try writeHits(out, match);
            }
            try searchContinuation(out, session, &self.arguments, facts);
            return output.written();
        }
        if (self.input == .entry) {
            try self.writeItem(out, 0);
        } else {
            try writeHeading(out, session, &self.page);
            for (0..self.page.count) |i| try self.writeItem(out, i);
            try continuation(out, session, &self.arguments, &self.page);
        }
        return output.written();
    }

    fn writeItem(self: *Reading, out: *std.Io.Writer, i: usize) !void {
        const item = &self.page.items[i];
        const preview = &self.previews[i];
        const bytes = preview.bytes[0..preview.len];
        const note = switch (try transcript_outline.writeHead(out, item)) {
            .done => |note| note,
            .tool => note: {
                try transcript_outline.writeName(out, if (preview.reference) |ref| .{ .read = bytes, .length = ref.length } else null);
                if (item.value == .call) break :note item.value.call.description;
                const line = item.value.tool_result.presentation.line orelse break :note null;
                break :note line.description();
            },
        };
        try entry_text.writeFacts(out, item);
        if (item.body() == .value) {
            const value = item.body().value;
            if (self.collected[i]) |parts| {
                try out.print(" {d} parts, {d} images", .{ parts.count, parts.images });
                if (item.value != .tool_result) try writePreview(out, parts.shown);
            } else {
                try out.print(" {d} bytes", .{value.text.length});
                if (item.value != .tool_result) try writePreview(out, bytes);
            }
        } else if (item.body() == .unavailable) try out.writeAll(" content unavailable");
        try transcript_outline.writeEnd(out, note);
    }
};

fn prepare(request: *protocol.ActivityPage, session: []const u8, arguments: *const core.ReadTranscript) !void {
    request.* = .{ .direction = .backward, .limit = arguments.limit, .kinds = arguments.kinds };
    try request.session.set(session);
    if (arguments.before) |before| {
        request.position = before.position;
        request.ordinal = before.ordinal;
    }
}

fn searchRequest(page: *const protocol.ActivityPage, query: @FieldType(protocol.ActivitySearch, "query")) protocol.ActivitySearch {
    return .{
        .session = page.session,
        .query = query,
        .kinds = page.kinds,
        .limit = page.limit,
        .before_position = if (page.position == 0) null else page.position,
        .before_ordinal = page.ordinal,
    };
}

fn writeSearchHeading(out: *std.Io.Writer, session: []const u8) !void {
    try out.print("Session {s}, newest first: search matches.\n", .{session});
}

fn writeHits(out: *std.Io.Writer, match: *const protocol.ActivitySearchFacts.Match) !void {
    for (match.hits[0..match.count]) |*hit| {
        if (hit.part) |part| try out.print("part {d}: ", .{part});
        try std.json.Stringify.value(hit.snippet.slice(), .{}, out);
        try out.writeByte('\n');
    }
}

fn searchContinuation(out: *std.Io.Writer, session: []const u8, arguments: *const core.ReadTranscript, facts: *const protocol.ActivitySearchFacts) !void {
    if (facts.next) |next| {
        try arguments.writeContinuation(out, session, next.position, next.ordinal);
    } else try out.writeAll("Start of the Session.\n");
}

fn render(store: *storage.Store, arena: std.mem.Allocator, session: []const u8, arguments: *const core.ReadTranscript) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(arena);
    const out = &output.writer;
    if (arguments.query == null and arguments.full == null and arguments.diagnostic == null) {
        const request = try arena.create(protocol.ActivityPage);
        try prepare(request, session, arguments);
        const page = try arena.create(protocol.ActivityFacts);
        try store.activityPage(request, page);
        try writeHeading(out, session, page);
        for (page.items[0..page.count]) |*item| try outline(store, arena, session, item, out);
        try continuation(out, session, arguments, page);
        return output.written();
    }
    const reading = try arena.create(Reading);
    reading.* = .{ .arguments = arguments.* };
    switch (try reading.start(arena, session)) {
        .entry => |entry| {
            store.readActivity(&entry.read) catch |err| {
                if (arguments.diagnostic != null and err == error.ContentNotFound) return no_diagnostic;
                return err;
            };
            if (arguments.diagnostic != null) return explainEntry(arena, session, &entry.read.item);
            try full(store, arena, session, &entry.read.item, reading.previews[0].stored, arguments.offset, out);
        },
        .search => |search| {
            try store.readActivity(&search.read);
            const facts = &search.facts;
            try writeSearchHeading(out, session);
            for (facts.items[0..facts.count], 0..) |*match, i| {
                try outline(store, arena, session, &reading.page.items[i], out);
                try writeHits(out, match);
            }
            try searchContinuation(out, session, arguments, facts);
        },
        .page => unreachable,
    }
    return output.written();
}

fn writeHeading(out: *std.Io.Writer, session: []const u8, page: *const protocol.ActivityFacts) !void {
    if (page.count == 0) {
        try out.print("Session {s}, newest first: empty selection.\n", .{session});
    } else {
        const first = &page.items[0];
        const last = &page.items[page.count - 1];
        try out.print("Session {s}, newest first, entries {d}.{d} to {d}.{d}:\n", .{ session, first.position, first.ordinal, last.position, last.ordinal });
    }
}

fn continuation(out: *std.Io.Writer, session: []const u8, arguments: *const core.ReadTranscript, page: *const protocol.ActivityFacts) !void {
    if (page.more) {
        const last = &page.items[page.count - 1];
        try arguments.writeContinuation(out, session, last.position, last.ordinal);
    } else try out.writeAll("Start of the Session.\n");
}

fn writePreview(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeAll(": ");
    try std.json.Stringify.value(transcript_outline.preview(bytes), .{}, out);
}

const no_diagnostic = "No diagnostic is available for this entry.";

fn explainEntry(arena: std.mem.Allocator, session: []const u8, item: *const protocol.ActivityItem) ![]const u8 {
    const presentation = @import("failure_presentation.zig");
    const explanation = switch (item.value) {
        .turn_ended => |*ended| blk: {
            if (ended.ending.sign() != .failed or !ended.session.eql(session)) return no_diagnostic;
            const context: presentation.Context = .{ .timer_update = ended.timer_update, .chatgpt = ended.chatgpt, .legacy_code = ended.code.slice() };
            break :blk if (ended.diagnostic) |row| presentation.describe(row, context) else presentation.legacy(context);
        },
        .tool_result => |*result| presentation.describe(result.diagnostic orelse return no_diagnostic, .{}),
        else => return no_diagnostic,
    };
    var output: std.Io.Writer.Allocating = .init(arena);
    try explanation.write(&output.writer, .agent);
    return output.written();
}

const Shown = union(enum) {
    text: storage.ContentLocation,
    parts: StoreParts,

    fn open(store: *storage.Store, arena: std.mem.Allocator, session: []const u8, item: *const protocol.ActivityItem, value: content_value.Value) !Shown {
        return switch (value) {
            .text => .{ .text = try store.openActivityContent(try contentRequest(arena, session, item)) },
            .parts => |parts| .{ .parts = try StoreParts.collect(store, arena, session, parts) },
        };
    }

    fn length(self: *Shown) !u64 {
        return switch (self.*) {
            .text => |location| location.reference.length,
            .parts => |*parts| {
                parts.next_index = 0;
                return part_text.length(parts);
            },
        };
    }

    fn read(self: *Shown, arena: std.mem.Allocator, offset: u64, maximum: usize) ![]const u8 {
        switch (self.*) {
            .text => |location| return readLocation(arena, location, offset, maximum),
            .parts => |*parts| {
                const total = try self.length();
                if (offset > total) return error.InvalidOffset;
                var sink: Collect = .{ .bytes = try arena.alloc(u8, @intCast(@min(maximum, total - offset))) };
                parts.next_index = 0;
                _ = try part_text.write(parts, .{ .start = offset, .length = sink.bytes.len }, &sink);
                if (sink.len != sink.bytes.len) return error.ShortCanonicalRead;
                return sink.bytes;
            },
        }
    }

    const Collect = struct {
        bytes: []u8,
        len: usize = 0,

        pub fn feed(self: *Collect, bytes: []const u8) !void {
            @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };
};

const StoreParts = struct {
    store: *storage.Store,
    arena: std.mem.Allocator,
    session: []const u8,
    owner: content_value.Owner,
    parts: []const content_value.Part,
    next_index: usize = 0,

    pub const Stop = void;

    fn collect(store: *storage.Store, arena: std.mem.Allocator, session: []const u8, value: content_value.Value.Parts) !StoreParts {
        var bounded: @FieldType(storage.PublicParts.Reader, "session") = .{};
        try bounded.set(session);
        var reader = try storage.PublicParts.Reader.init(bounded, value.owner);
        defer reader.deinit();
        var parts: std.ArrayList(content_value.Part) = .empty;
        while (true) switch (try store.readPublicParts(&reader)) {
            .pending => {},
            .certified => |certified| if (!std.meta.eql(certified.identity, value.identity)) return error.CorruptStore,
            .part => |part| try parts.append(arena, part),
            .done => break,
        };
        return .{ .store = store, .arena = arena, .session = session, .owner = value.owner, .parts = parts.items };
    }

    fn images(self: *const StoreParts) usize {
        var count: usize = 0;
        for (self.parts) |part| count += @intFromBool(part.kind == .image);
        return count;
    }

    pub fn next(self: *StoreParts) !?content_value.Part {
        if (self.next_index == self.parts.len) return null;
        defer self.next_index += 1;
        return self.parts[self.next_index];
    }

    pub fn text(self: *StoreParts, part: content_value.Part, start: u64, count: u64, sink: anytype) !?void {
        const location = try self.store.openPublicPart(self.session, self.owner, part.ordinal, start);
        if (!std.meta.eql(location.reference, part.reference)) return error.CorruptStore;
        try sink.feed(try readLocation(self.arena, location, start, @intCast(count)));
        return null;
    }
};

fn contentRequest(arena: std.mem.Allocator, session: []const u8, item: *const protocol.ActivityItem) !*protocol.ReadActivityContent {
    const request = try arena.create(protocol.ReadActivityContent);
    request.* = .{ .position = item.position, .ordinal = item.ordinal };
    request.session.set(session) catch unreachable;
    return request;
}

fn readLocation(arena: std.mem.Allocator, location: storage.ContentLocation, offset: u64, maximum: usize) ![]const u8 {
    if (offset > location.reference.length) return error.InvalidOffset;
    const bytes = try arena.alloc(u8, @intCast(@min(maximum, location.reference.length - offset)));
    var reader: storage.ContentReader = undefined;
    reader.openReply(location, false);
    defer reader.close();
    var read: usize = 0;
    while (read < bytes.len) {
        const count = try reader.read(offset + read, bytes[read..]);
        if (count == 0) return error.ShortCanonicalRead;
        read += count;
    }
    return bytes;
}

const unavailable_name = transcript_outline.unavailable_name;
const unavailable_arguments = "(arguments unavailable)";

const CallField = union(enum) {
    saved: protocol.ProposalFieldReference,
    unavailable: []const u8,

    fn of(field: ?protocol.ProposalFieldReference, comptime words: []const u8) CallField {
        return if (field) |saved| .{ .saved = saved } else .{ .unavailable = words };
    }

    fn length(self: CallField) u64 {
        return switch (self) {
            .saved => |saved| saved.length,
            .unavailable => |words| words.len,
        };
    }

    fn read(self: CallField, store: *storage.Store, session: []const u8, arena: std.mem.Allocator, start: u64, max: usize) ![]const u8 {
        return switch (self) {
            .saved => |saved| readLocation(arena, try store.openSessionContent(store.bindToRef(session), .{ .length = saved.length, .digest = saved.digest }), start, max),
            .unavailable => |words| words[@intCast(start)..][0..@min(max, words.len - @as(usize, @intCast(start)))],
        };
    }
};

fn outline(store: *storage.Store, arena: std.mem.Allocator, session: []const u8, item: *const protocol.ActivityItem, out: *std.Io.Writer) !void {
    const note = switch (try transcript_outline.writeHead(out, item)) {
        .done => |note| note,
        .tool => try transcript_outline.writeTool(out, &try readTool(store, arena, session, item)),
    };
    try entry_text.writeFacts(out, item);
    if (item.body() == .value) {
        const value = item.body().value;
        var parts: ?Shown = null;
        switch (value) {
            .text => |reference| try out.print(" {d} bytes", .{reference.length}),
            .parts => {
                parts = try Shown.open(store, arena, session, item, value);
                try out.print(" {d} parts, {d} images", .{ parts.?.parts.parts.len, parts.?.parts.images() });
            },
        }
        if (item.value != .tool_result) {
            var shown = parts orelse try Shown.open(store, arena, session, item, value);
            try writePreview(out, try shown.read(arena, 0, 100));
        }
    } else if (item.body() == .unavailable) try out.writeAll(" content unavailable");
    try transcript_outline.writeEnd(out, note);
}

noinline fn readTool(store: *storage.Store, arena: std.mem.Allocator, session: []const u8, item: *const protocol.ActivityItem) !transcript_outline.Tool {
    const tool = try store.activityTool(try contentRequest(arena, session, item));
    const reference = tool.name orelse return .{ .name = null, .presentation = tool.presentation };
    const location = try store.openSessionContent(store.bindToRef(session), .{ .length = reference.length, .digest = reference.digest });
    return .{ .name = .{ .read = try readLocation(arena, location, 0, protocol.max_tool_name_bytes), .length = reference.length }, .presentation = tool.presentation };
}

fn joinedText(arena: std.mem.Allocator, window: *transcript_read.Window, pieces: anytype) ![]const u8 {
    const bytes = try arena.alloc(u8, window.bytes);
    var filled: usize = 0;
    while (window.next()) |segment| {
        const piece = switch (segment) {
            .piece => |at| try pieces.read(at.index, at.start, at.length),
            .separator => "\n",
        };
        @memcpy(bytes[filled..][0..piece.len], piece);
        filled += piece.len;
    }
    return bytes;
}

const CallPieces = struct {
    store: *storage.Store,
    session: []const u8,
    arena: std.mem.Allocator,
    fields: []const CallField,

    fn read(self: CallPieces, index: usize, start: u64, length: usize) ![]const u8 {
        return self.fields[index].read(self.store, self.session, self.arena, start, length);
    }
};

const HostedPieces = struct {
    store: *storage.Store,
    session: []const u8,
    arena: std.mem.Allocator,
    refs: []const HostedReference,

    fn read(self: HostedPieces, index: usize, start: u64, length: usize) ![]const u8 {
        const reference = self.refs[index];
        return readLocation(self.arena, try self.store.openSessionContent(self.store.bindToRef(self.session), .{ .length = reference.length, .digest = reference.digest }), start, length);
    }
};

fn full(store: *storage.Store, arena: std.mem.Allocator, session: []const u8, item: *const protocol.ActivityItem, stored: ?storage.StoredContent, offset: u64, out: *std.Io.Writer) !void {
    var text: []const u8 = undefined;
    var total: u64 = undefined;
    switch (item.body()) {
        .call => |call| {
            const fields = [_]CallField{ .of(call.name, unavailable_name), .of(call.arguments, unavailable_arguments) };
            const joined: transcript_read.Joined = .{ .lengths = &.{ fields[0].length(), fields[1].length() } };
            total = joined.total();
            var window = try joined.window(offset, window_bytes);
            text = try joinedText(arena, &window, CallPieces{ .store = store, .session = session, .arena = arena, .fields = &fields });
        },
        .value => |value| {
            var shown: Shown = switch (value) {
                .text => .{ .text = store.locate(store.bindToRef(session), stored orelse return error.CorruptStore) },
                .parts => |parts| .{ .parts = try StoreParts.collect(store, arena, session, parts) },
            };
            total = try shown.length();
            text = try shown.read(arena, offset, window_bytes);
        },
        .hosted => |hosted| {
            const refs = hosted.refs();
            var lengths: [max_hosted_texts]u64 = undefined;
            for (refs, lengths[0..refs.len]) |reference, *length| length.* = reference.length;
            const joined: transcript_read.Joined = .{ .lengths = lengths[0..refs.len] };
            total = joined.total();
            var window = try joined.window(offset, window_bytes);
            text = try joinedText(arena, &window, HostedPieces{ .store = store, .session = session, .arena = arena, .refs = refs });
        },
        .report => |report| {
            var line: [outcome_code.max_report_bytes]u8 = undefined;
            const joined = report.joined(&line);
            total = joined.len;
            const window = try transcript_read.Joined.window(.{ .lengths = &.{total} }, offset, window_bytes);
            text = try arena.dupe(u8, joined[@intCast(offset)..][0..window.bytes]);
        },
        .none, .unavailable => {
            if (offset != 0) return error.InvalidOffset;
            return outline(store, arena, session, item, out);
        },
    }
    try writeFull(out, session, item, offset, text, total);
}

fn writeFull(out: *std.Io.Writer, session: []const u8, item: *const protocol.ActivityItem, offset: u64, raw: []const u8, total: u64) !void {
    const text = try transcript_read.wholeText(raw);
    const end = offset + text.len;
    try out.print("Entry {d}.{d} {s}, bytes {d} to {d} of {d}:\n", .{ item.position, item.ordinal, @tagName(item.value), offset, end, total });
    try out.writeAll(text);
    if (end < total) try out.print("\nMore: call read_transcript with {{\"id\":\"{s}\",\"full\":\"{d}.{d}\",\"offset\":{d}}}.\n", .{ session, item.position, item.ordinal, end });
}

fn checkLaneTranscript(database: *storage.Store, caller: []const u8, args: []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var arguments: core.ReadTranscript = .{};
    try std.testing.expect(try core.checkReadTranscript(arena, args, &arguments) == .accepted);
    const session = if (arguments.id) |*id| id.slice() else caller;
    try std.testing.expectEqualStrings(try render(database, arena, session, &arguments), try laneTranscript(database, arena, caller, arguments));
}

fn laneTranscript(database: *storage.Store, arena: std.mem.Allocator, caller: []const u8, arguments: core.ReadTranscript) ![]const u8 {
    return laneTranscriptWithBudget(database, arena, caller, arguments, null);
}

fn laneTranscriptWithBudget(database: *storage.Store, arena: std.mem.Allocator, caller: []const u8, arguments: core.ReadTranscript, budget: ?usize) ![]const u8 {
    const snapshot = try arena.create(Reading);
    snapshot.* = .{ .arguments = arguments };
    const question = try snapshot.start(arena, caller);
    if (budget) |bytes| question.search.state.budget = bytes;
    var unit: storage.LaneUnit = .{ .lane = database.bindToRef(snapshot.request.session.slice()) };
    var active: ?storage.ContentReader = null;
    defer if (active) |*reader| reader.close();
    var request: ?storage.LaneUnit.Request = .{ .transcript = question };
    while (request) |next| {
        try std.testing.expect(try unit.submit(next));
        while (!unit.advance()) unit.awaitForTesting();
        request = try snapshot.acceptRound(arena, unit.completion());
    }
    while (snapshot.nextWindow()) |win| {
        try std.testing.expect(try unit.submit(win.request(database, unit.lane, &active)));
        while (!unit.advance()) unit.awaitForTesting();
        try unit.completion().arguments.result;
    }
    return snapshot.finish(arena);
}

test "read_transcript full validates the addressed entry between damaged answers" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const older = try storage.testingPublicProjection(&database, &tmp, &.{.{ .encoded = "older", .decoded = "older" }});
            const session = older.session.slice();
            try storage.testing.submitTestMessageParts(&database, &tmp, "parts", session, &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
            const binding = (try database.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.testing.settleAnswerTestTurn(&database, &tmp, binding, "middle", &.{.{ .encoded = "intact", .decoded = "intact" }});
            try storage.testing.answerTestTurn(&database, &tmp, session, "later", &.{.{ .encoded = "later", .decoded = "later" }});
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = older.session, .direction = .forward, .kinds = .initOne(.assistant) }, page);
            try std.testing.expectEqual(3, page.count);
            const middle = page.items[1].position;
            const later = page.items[2].position;
            const parts = try storage.testing.queryU64(&database, "SELECT admission_position FROM admission WHERE command_key=?1", .{"parts"});
            const neighbors = [_]u64{ older.position, later };
            for (neighbors) |position| try storage.testing.exec(&database, "DELETE FROM conversation_entry WHERE session_ref=?1 AND session_position=?2 AND entry_kind=3", .{ session, position });

            const intact = try database.openActivityContent(&.{ .session = older.session, .position = middle });
            try std.testing.expectEqualStrings("intact", try readLocation(arena, intact, 0, window_bytes));
            const selected: core.ReadTranscript = .{ .full = .{ .position = middle, .ordinal = 0 } };
            const answer = try std.fmt.allocPrint(arena, "Entry {d}.0 assistant, bytes 0 to 6 of 6:\nintact", .{middle});
            try std.testing.expectEqualStrings(answer, try laneTranscript(&database, arena, session, selected));
            try std.testing.expectEqualStrings(answer, try render(&database, arena, session, &selected));
            try std.testing.expectError(error.SessionNotFound, laneTranscript(&database, arena, "zzzzzz", selected));
            try std.testing.expectError(error.ContentNotFound, laneTranscript(&database, arena, session, .{ .full = .{ .position = middle, .ordinal = 1 } }));
            const multipart: core.ReadTranscript = .{ .full = .{ .position = parts, .ordinal = 0 }, .offset = 5 };
            const tail = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 5 to 12 of 12:\n\nsecond", .{parts});
            try std.testing.expectEqualStrings(tail, try laneTranscript(&database, arena, session, multipart));
            try std.testing.expectEqualStrings(tail, try render(&database, arena, session, &multipart));
            for (neighbors) |position| {
                const damaged: core.ReadTranscript = .{ .full = .{ .position = position, .ordinal = 0 } };
                try std.testing.expectError(error.SessionDamaged, database.openActivityContent(&.{ .session = older.session, .position = position }));
                try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, session, damaged));
                try std.testing.expectError(error.SessionDamaged, render(&database, arena, session, &damaged));
            }
            try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, session, .{ .kinds = .initOne(.assistant) }));
            try std.testing.expect(!database.isFenced());
        }
    }.check);
}

test "read_transcript query checks damage only through the last scanned entry" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const older = try storage.testingPublicProjection(&database, &tmp, &.{.{ .encoded = "lost answer", .decoded = "lost answer" }});
            const session = older.session.slice();
            try storage.testingSubmitMessage(&database, &tmp, "newer", "newer", session, "later match");
            try storage.testing.exec(&database, "DELETE FROM conversation_entry WHERE entry_kind=3", .{});

            var args: core.ReadTranscript = .{};
            try std.testing.expect(try core.checkReadTranscript(arena, "{\"query\":\"later match\",\"limit\":1}", &args) == .accepted);
            const expected = try render(&database, arena, session, &args);
            try std.testing.expect(std.mem.indexOf(u8, expected, "\"later match\"") != null);
            const first = try laneTranscript(&database, arena, session, args);
            try std.testing.expectEqualStrings(expected, first);
            const next = try transcriptContinuation(arena, first);
            try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, session, next));
            try std.testing.expect(!database.isFenced());
        }
    }.check);
}

fn transcriptContinuation(arena: std.mem.Allocator, page: []const u8) !core.ReadTranscript {
    const more = "More: call read_transcript with ";
    const start = (std.mem.lastIndexOf(u8, page, more) orelse return error.MissingContinuation) + more.len;
    var args: core.ReadTranscript = .{};
    try std.testing.expect(try core.checkReadTranscript(arena, page[start .. page.len - 2], &args) == .accepted);
    return args;
}

test "read_transcript assistant search keeps the last cursor only for remaining history" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const earlier = "older match";
            const older = try storage.testingPublicProjection(&database, &tmp, &.{.{ .encoded = earlier, .decoded = earlier }});
            const session = older.session.slice();
            const recent = "later match";
            try storage.testing.answerTestTurn(&database, &tmp, session, "later", &.{.{ .encoded = recent, .decoded = recent }});

            var args: core.ReadTranscript = .{};
            try std.testing.expect(try core.checkReadTranscript(arena, "{\"query\":\"match\",\"kinds\":[\"assistant\"],\"limit\":1}", &args) == .accepted);
            const first = try laneTranscript(&database, arena, session, args);
            try std.testing.expect(std.mem.indexOf(u8, first, "\"later match\"") != null);
            const next = try transcriptContinuation(arena, first);
            const last = try laneTranscript(&database, arena, session, next);
            try std.testing.expect(std.mem.endsWith(u8, last, "\"older match\"\nStart of the Session.\n"));

            var absent = args;
            try absent.query.?.set("absent");
            const empty = try laneTranscriptWithBudget(&database, arena, session, absent, recent.len);
            try std.testing.expect(std.mem.indexOf(u8, empty, " assistant ") == null);
            const after_empty = try transcriptContinuation(arena, empty);
            const end = try laneTranscriptWithBudget(&database, arena, session, after_empty, earlier.len);
            try std.testing.expect(std.mem.endsWith(u8, end, "search matches.\nStart of the Session.\n"));

            try storage.testing.exec(&database, "DELETE FROM conversation_entry WHERE session_ref=?1 AND session_position=?2 AND entry_kind=3", .{ session, older.position });
            try std.testing.expectEqualStrings(first, try laneTranscript(&database, arena, session, args));
            try std.testing.expectEqualStrings(empty, try laneTranscriptWithBudget(&database, arena, session, absent, recent.len));
            try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, session, next));
            try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, session, after_empty));
            try std.testing.expect(!database.isFenced());
        }
    }.check);
}

test "read_transcript query spans a page and a content window" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: storage.Store = undefined;
    try storage.testing.testingSqliteStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    const session = try storage.testing.configureTestSession(&database, "query-window");
    const size = storage.ContentReader.content_window_bytes;
    const text = try std.testing.allocator.alloc(u8, size + 5);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    @memcpy(text[size - 3 ..], "boundary");
    try storage.testingSubmitMessage(&database, &tmp, "window", "window", session.slice(), text);
    for (0..protocol.ActivityPage.items) |i| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "later-{d}", .{i});
        try storage.testingSubmitMessage(&database, &tmp, id, id, session.slice(), "newer");
    }
    try checkLaneTranscript(&database, session.slice(), "{\"query\":\"boundary\",\"kinds\":[\"admission\"]}");
}

test "read_transcript core runner reads other Session outlines before full windows unknown id and self" {
    const Store = storage.Store;
    const testingStore = storage.testing.testingSqliteStore;
    const configureTestSession = storage.testing.configureTestSession;
    const submitTestMessage = storage.testingSubmitMessage;
    const TestingCall = storage.TestingCall;
    const settleCallsForTesting = storage.settleCallsForTesting;
    const ContentReader = storage.ContentReader;
    const testingContentReference = storage.testingContentReference;
    const completeConfiguration = storage.testingCompleteConfiguration;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: Store = undefined;
    try testingStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("transcript-caller", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{"read_transcript"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const caller = (try database.configure(&command, .{})).accepted.session;
    try submitTestMessage(&database, &tmp, "transcript-task", "transcript-task", caller.slice(), "read the public feed");
    const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;

    const other = try configureTestSession(&database, "transcript-other");
    const long = try arena.alloc(u8, 16 * 1024 + 64);
    @memset(long, 'x');
    @memcpy(long[16383..][0..4], "😀");
    try submitTestMessage(&database, &tmp, "transcript-old", "transcript-old", other.slice(), "old message");
    try submitTestMessage(&database, &tmp, "transcript-long", "transcript-long", other.slice(), long);
    try submitTestMessage(&database, &tmp, "transcript-new", "transcript-new", other.slice(), "new message");
    const page = try arena.create(protocol.ActivityFacts);
    try database.activityPage(&.{ .session = other, .direction = .backward }, page);
    try std.testing.expectEqual(@as(usize, 3), page.count);
    const newest = page.items[0].position;
    const middle = page.items[1].position;
    const oldest = page.items[2].position;
    const args = [_][]const u8{
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"limit\":1}}", .{other.slice()}),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"limit\":1,\"before\":\"{d}.0\"}}", .{ other.slice(), newest }),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ other.slice(), middle }),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":16383}}", .{ other.slice(), middle }),
        "{\"id\":\"zzzzzz\"}",
        "{}",
        "{\"limit\":0}",
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"999999.0\"}}", .{other.slice()}),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":16384}}", .{ other.slice(), middle }),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"query\":\"MESSAGE\",\"kinds\":[\"admission\"],\"limit\":1}}", .{other.slice()}),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"query\":\"MESSAGE\",\"before\":\"{d}.0\"}}", .{ other.slice(), newest }),
    };
    var calls: [args.len]TestingCall = undefined;
    for (&calls, args, 0..) |*call, arguments, index| {
        const quoted = try std.json.Stringify.valueAlloc(arena, arguments, .{});
        const id = try std.fmt.allocPrint(arena, "read-{d}", .{index});
        call.* = .{ .item_id = id, .name = "read_transcript", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = arguments };
    }
    try settleCallsForTesting(&database, &tmp, model, "transcript-metadata", &calls);
    try std.testing.expectEqual(@as(u64, args.len), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM action_operation WHERE authorized=1 AND approval_position IS NULL", .{}));
    try std.testing.expect(try database.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{}) == null);
    try std.testing.expectEqual(@as(u64, 8), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM model_output_item WHERE call_subject=?1 AND call_label IS NULL", .{other.slice()}));
    try std.testing.expectEqual(@as(u64, 2), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM model_output_item WHERE call_subject IS NULL AND call_label IS NULL", .{}));
    try std.testing.expectEqual(@as(u64, 1), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM model_output_item WHERE call_subject='zzzzzz'", .{}));

    for (args, 0..) |_, index| {
        const work = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        try std.testing.expect(work.tool == .read_transcript);
        if (index < 4 or index == 5 or index >= 9) try checkLaneTranscript(&database, caller.slice(), args[index]);
        try run(&database, arena, &work, .{});
        const result_id = try storage.testing.sqlite_only.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{work.binding.action_id});
        const reference = try testingContentReference(&database, result_id);
        const bytes = try arena.alloc(u8, @intCast(reference.length));
        var reader: ContentReader = undefined;
        reader.open(try database.openContent(database.bindToRef(work.session.slice()), reference));
        defer reader.close();
        try std.testing.expectEqual(bytes.len, try reader.readRange(0, bytes));
        const succeeded = index < 4 or index == 5 or index >= 9;
        try std.testing.expectEqual(@as(u64, 1), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ work.binding.action_id, if (succeeded) "succeeded" else "failed" }));
        switch (index) {
            0 => {
                const expected = try std.fmt.allocPrint(arena, "{d}.0 admission person", .{newest});
                try std.testing.expect(std.mem.indexOf(u8, bytes, expected) != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "new message") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "old message") == null);
                const more = try std.fmt.allocPrint(arena, "More: call read_transcript with {s}.\n", .{args[1]});
                try std.testing.expect(std.mem.indexOf(u8, bytes, more) != null);
            },
            1 => {
                const expected = try std.fmt.allocPrint(arena, "{d}.0 admission person", .{middle});
                try std.testing.expect(std.mem.indexOf(u8, bytes, expected) != null);
                const excluded = try std.fmt.allocPrint(arena, "{d}.0 admission", .{newest});
                try std.testing.expect(std.mem.indexOf(u8, bytes, excluded) == null);
                const older = try std.fmt.allocPrint(arena, "{d}.0 admission", .{oldest});
                try std.testing.expect(std.mem.indexOf(u8, bytes, older) == null);
            },
            2 => {
                const expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 0 to 16383 of {d}:\n{s}\nMore: call read_transcript with {s}.\n", .{ middle, long.len, long[0..16383], args[3] });
                try std.testing.expectEqualStrings(expected, bytes);
            },
            3 => {
                const expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 16383 to {d} of {d}:\n{s}", .{ middle, long.len, long.len, long[16383..] });
                try std.testing.expectEqualStrings(expected, bytes);
            },
            4 => try std.testing.expectEqualStrings("Rui could not read the transcript: id names an unknown Session.", bytes),
            5 => {
                const heading = try std.fmt.allocPrint(arena, "Session {s}, newest first", .{caller.slice()});
                try std.testing.expect(std.mem.startsWith(u8, bytes, heading));
                try std.testing.expect(std.mem.indexOf(u8, bytes, "read_transcript") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "Read own transcript") != null);
            },
            6 => try std.testing.expectEqualStrings("Rui could not read the transcript: limit must be 1 to 16.", bytes),
            7 => try std.testing.expectEqualStrings("Rui could not read the transcript: full names no public entry.", bytes),
            8 => try std.testing.expect(std.mem.indexOf(u8, bytes, "offset must be within the entry and on a UTF-8 character boundary") != null),
            9 => {
                const expected = try std.fmt.allocPrint(arena, "{d}.0 admission person", .{newest});
                try std.testing.expect(std.mem.indexOf(u8, bytes, expected) != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "\"new message\"\n\"new message\"\n") != null);
                const more = try std.fmt.allocPrint(arena, "More: call read_transcript with {{\"id\":\"{s}\",\"query\":\"MESSAGE\",\"kinds\":[\"admission\"],\"limit\":1,\"before\":\"{d}.0\"}}.", .{ other.slice(), newest });
                try std.testing.expect(std.mem.indexOf(u8, bytes, more) != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "old message") == null);
            },
            10 => {
                try std.testing.expect(std.mem.indexOf(u8, bytes, "\"old message\"\n\"old message\"\n") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "new message") == null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "Start of the Session.") != null);
            },
            else => unreachable,
        }
    }
    try std.testing.expect(try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
}

test "read_transcript accepts only empty text with the empty digest and keeps the other Session readable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: storage.Store = undefined;
    try storage.testing.testingSqliteStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const damaged = try storage.testing.configureTestSession(&database, "damaged");
    const intact = try storage.testing.configureTestSession(&database, "intact");
    try storage.testingSubmitMessage(&database, &tmp, "original", "original", damaged.slice(), "content");
    try storage.testingSubmitMessage(&database, &tmp, "empty", "empty", intact.slice(), "");
    try storage.testing.sqlite_only.exec(&database, "UPDATE content SET byte_length=0,payload=X'' WHERE content_id=(SELECT content_id FROM admission WHERE command_key='original')", .{});
    const position = "SELECT admission_position FROM admission WHERE command_key=?1";
    const bad: core.ReadTranscript = .{ .full = .{ .position = try storage.testing.queryU64(&database, position, .{"original"}), .ordinal = 0 } };
    try std.testing.expectError(error.SessionDamaged, render(&database, arena, damaged.slice(), &bad));
    try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, damaged.slice(), bad));
    const at = try storage.testing.queryU64(&database, position, .{"empty"});
    const good: core.ReadTranscript = .{ .full = .{ .position = at, .ordinal = 0 } };
    const expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 0 to 0 of 0:\n", .{at});
    try std.testing.expectEqualStrings(expected, try render(&database, arena, intact.slice(), &good));
    try std.testing.expectEqualStrings(expected, try laneTranscript(&database, arena, intact.slice(), good));
}

test "read_transcript of a damaged Session fails that call only and leaves the Host running" {
    try checkDamagedTranscript(.private);
    try checkDamagedTranscript(.full);
    try checkDamagedTranscript(.outline);
}

fn checkDamagedTranscript(damage: enum { private, full, outline }) !void {
    const completeConfiguration = storage.testingCompleteConfiguration;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: storage.Store = undefined;
    try storage.testing.testingSqliteStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("damaged-caller", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{"read_transcript"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const caller = (try database.configure(&command, .{})).accepted.session;
    try storage.testingSubmitMessage(&database, &tmp, "damaged-task", "damaged-task", caller.slice(), "read the other Session");
    const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;

    const other = try storage.testing.configureTestSession(&database, "damaged-other");
    try storage.testingSubmitMessage(&database, &tmp, "damaged-input", "damaged-input", other.slice(), "private words");
    if (damage == .private)
        try storage.testing.sqlite_only.exec(&database, "UPDATE content SET private=1 WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1)", .{other.slice()})
    else
        try storage.testing.zeroContent(&database, "SELECT content_id FROM admission WHERE command_key='damaged-input'");

    const arguments = if (damage == .full) blk: {
        const position = try storage.testing.queryU64(&database, "SELECT admission_position FROM admission WHERE command_key='damaged-input'", .{});
        break :blk try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ other.slice(), position });
    } else try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\"}}", .{other.slice()});
    const quoted = try std.json.Stringify.valueAlloc(arena, arguments, .{});
    try storage.settleCallsForTesting(&database, &tmp, model, "damaged-read", &.{.{ .item_id = "read", .name = "read_transcript", .encoded_call_id = "read", .decoded_call_id = "read", .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = arguments }});
    const work = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(work.tool == .read_transcript);
    try run(&database, arena, &work, .{});
    try std.testing.expectEqual(@as(u64, 1), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{work.binding.action_id}));
    try std.testing.expect(!database.isFenced());
    try storage.testingSubmitMessage(&database, &tmp, "next", "next", caller.slice(), "still here");
}

test "EXR-66 read_transcript renders parts entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: storage.Store = undefined;
    try storage.testing.testingSqliteStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try storage.testingCompleteConfiguration("parts-caller", "", try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = try .of(&.{"read_transcript"});
    const caller = (try database.configure(&command, .{})).accepted.session;
    try storage.testingSubmitMessage(&database, &tmp, "parts-task", "parts-task", caller.slice(), "read the parts");
    const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
    const other = try storage.testing.configureTestSession(&database, "parts-other");
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    try storage.testing.submitTestMessageParts(&database, &tmp, "parts-message", other.slice(), &.{
        .{ .bytes = "before" }, .{ .bytes = png, .kind = .{ .image = .{} } }, .{ .bytes = "after text" },
    });
    const display = "before\n[image 1: PNG 1x1, 70 B]\nafter text";
    const page = try arena.create(protocol.ActivityFacts);
    try database.activityPage(&.{ .session = other, .direction = .backward }, page);
    const position = page.items[0].position;
    const long_text = try arena.alloc(u8, window_bytes - 4);
    @memset(long_text, 'a');
    try storage.testing.submitTestMessageParts(&database, &tmp, "parts-long-message", other.slice(), &.{
        .{ .bytes = long_text }, .{ .bytes = png, .kind = .{ .image = .{} } }, .{ .bytes = "tail" },
    });
    try database.activityPage(&.{ .session = other, .direction = .backward }, page);
    const long_position = page.items[0].position;
    const long_display = try std.fmt.allocPrint(arena, "{s}\n[image 1: PNG 1x1, 70 B]\ntail", .{long_text});
    const Case = struct { arguments: []const u8, expected: []const u8, whole: bool = false };
    const cases = [_]Case{
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"limit\":1,\"before\":\"{d}.0\"}}", .{ other.slice(), long_position }), .expected = " 3 parts, 1 images: \"before\"\n" },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"limit\":1,\"before\":\"{d}.0\"}}", .{ other.slice(), long_position }), .expected = try std.fmt.allocPrint(arena, "{d}.0 admission person at=", .{position}) },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ other.slice(), position }), .whole = true, .expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 0 to {d} of {d}:\n{s}", .{ position, display.len, display.len, display }) },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":10}}", .{ other.slice(), position }), .whole = true, .expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 10 to {d} of {d}:\n{s}", .{ position, display.len, display.len, display[10..] }) },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":6}}", .{ other.slice(), position }), .whole = true, .expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 6 to {d} of {d}:\n{s}", .{ position, display.len, display.len, display[6..] }) },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ other.slice(), long_position }), .whole = true, .expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes 0 to {d} of {d}:\n{s}\nMore: call read_transcript with {{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":{d}}}.\n", .{ long_position, window_bytes, long_display.len, long_display[0..window_bytes], other.slice(), long_position, window_bytes }) },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":{d}}}", .{ other.slice(), long_position, window_bytes }), .whole = true, .expected = try std.fmt.allocPrint(arena, "Entry {d}.0 admission, bytes {d} to {d} of {d}:\n{s}", .{ long_position, window_bytes, long_display.len, long_display.len, long_display[window_bytes..] }) },
        .{ .arguments = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"query\":\"AFTER\",\"kinds\":[\"admission\"]}}", .{other.slice()}), .expected = "part 2: \"after text\"\n" },
    };
    var calls: [cases.len]storage.TestingCall = undefined;
    for (&calls, cases, 0..) |*call, case, index| {
        const quoted = try std.json.Stringify.valueAlloc(arena, case.arguments, .{});
        const id = try std.fmt.allocPrint(arena, "parts-read-{d}", .{index});
        call.* = .{ .item_id = id, .name = "read_transcript", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = case.arguments };
    }
    try storage.settleCallsForTesting(&database, &tmp, model, "parts-reads", &calls);
    for (cases) |case| {
        const work = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        try checkLaneTranscript(&database, caller.slice(), case.arguments);
        try run(&database, arena, &work, .{});
        const result_id = try storage.testing.sqlite_only.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{work.binding.action_id});
        const reference = try storage.testingContentReference(&database, result_id);
        const bytes = try arena.alloc(u8, @intCast(reference.length));
        var reader: storage.ContentReader = undefined;
        reader.open(try database.openContent(database.bindToRef(work.session.slice()), reference));
        defer reader.close();
        try std.testing.expectEqual(bytes.len, try reader.readRange(0, bytes));
        if (case.whole) try std.testing.expectEqualStrings(case.expected, bytes) else if (std.mem.indexOf(u8, bytes, case.expected) == null) {
            std.debug.print("missing {s} in {s}\n", .{ case.expected, bytes });
            return error.TestUnexpectedResult;
        }
    }
}

test "read_transcript opens public calls and no-content rows and identifies nonzero result ordinals" {
    const Store = storage.Store;
    const testingStore = storage.testing.testingSqliteStore;
    const completeSessionStop = storage.testingCompleteSessionStop;
    const submitTestMessage = storage.testingSubmitMessage;
    const TestingCall = storage.TestingCall;
    const settleCallsForTesting = storage.settleCallsForTesting;
    const ActionSettlement = storage.ActionSettlement;
    const ContentReader = storage.ContentReader;
    const testingContentReference = storage.testingContentReference;
    const completeConfiguration = storage.testingCompleteConfiguration;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: Store = undefined;
    try testingStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
    var source_command = try completeConfiguration("transcript-source", "", workspace, "model-a");
    source_command.configuration.tools = try .of(&.{ "bash", "message_agent" });
    const source_reply = try database.configure(&source_command, .{});
    try std.testing.expect(source_reply == .accepted);
    const source = source_reply.accepted.session;
    try submitTestMessage(&database, &tmp, "transcript-source-message", "transcript-source-message", source.slice(), "make calls");
    const source_model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
    const source_arguments = "{\"id\":\"zzzzzz\",\"text\":\"hello\"}";
    const quoted = try std.json.Stringify.valueAlloc(arena, source_arguments, .{});
    const sender_arguments = "{\"cmd\":\"true\",\"description\":\"Send peer Messages\",\"timeout_ms\":null}";
    const quoted_sender = try std.json.Stringify.valueAlloc(arena, sender_arguments, .{});
    const source_calls = [_]TestingCall{
        .{ .item_id = "unknown", .name = "not_offered", .encoded_call_id = "unknown", .decoded_call_id = "unknown", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "message", .name = "message_agent", .encoded_call_id = "message", .decoded_call_id = "message", .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = source_arguments },
        .{ .item_id = "sender", .name = "bash", .encoded_call_id = "sender", .decoded_call_id = "sender", .encoded_arguments = quoted_sender[1 .. quoted_sender.len - 1], .decoded_arguments = sender_arguments },
    };
    try settleCallsForTesting(&database, &tmp, source_model, "transcript-source-calls", &source_calls);
    const work = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(try database.sendAgentMessage(work.binding, "zzzzzz", .{}) == .failed);
    try std.testing.expectEqual(0, try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
    const sender_action = (try database.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
    var stop = try completeSessionStop("transcript-source-stop", source.slice());
    try std.testing.expect(database.stopSession(&stop, .{}) == .accepted);
    try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, (try database.settleActionAttempt(sender_action, .cancelled, "Sender stopped.", .{})).outcome);
    const page = try arena.create(protocol.ActivityFacts);
    try database.activityPage(&.{ .session = source, .direction = .backward, .kinds = .initMany(&.{ .call, .stop }) }, page);
    var call_address: u64 = 0;
    var stop_address: u64 = 0;
    for (page.items[0..page.count]) |*item| switch (item.value) {
        .call => |call| if (call.call_ordinal == 1) {
            call_address = item.position;
        },
        .stop => stop_address = item.position,
        else => {},
    };
    try std.testing.expect(call_address != 0 and stop_address != 0);
    var command = try completeConfiguration("transcript-reader", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{"read_transcript"});
    const reader_reply = try database.configure(&command, .{});
    try std.testing.expect(reader_reply == .accepted);
    const reader_session = reader_reply.accepted.session;
    try submitTestMessage(&database, &tmp, "transcript-reader-message", "transcript-reader-message", reader_session.slice(), "read calls");
    const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
    const full_text = "message_agent\n" ++ source_arguments;
    const arguments = [_][]const u8{
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"kinds\":[\"tool_result\"]}}", .{source.slice()}),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ source.slice(), call_address }),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":13}}", .{ source.slice(), call_address }),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ source.slice(), stop_address }),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"kinds\":[\"assistant\"]}}", .{source.slice()}),
        try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"full\":\"{d}.0\",\"offset\":{d}}}", .{ source.slice(), call_address, full_text.len + 1 }),
        "{" ++ @as([4096]u8, @splat(' ')),
        "{",
    };
    var calls: [arguments.len]TestingCall = undefined;
    for (&calls, arguments, 0..) |*call, args, index| {
        const encoded = try std.json.Stringify.valueAlloc(arena, args, .{});
        const id = try std.fmt.allocPrint(arena, "tool-read-{d}", .{index});
        call.* = .{ .item_id = id, .name = "read_transcript", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = args };
    }
    try settleCallsForTesting(&database, &tmp, model, "transcript-reader-calls", &calls);
    for (arguments, 0..) |_, index| {
        const input = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        try run(&database, arena, &input, .{});
        const result_id = try storage.testing.sqlite_only.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{input.binding.action_id});
        const reference = try testingContentReference(&database, result_id);
        var reader: ContentReader = undefined;
        reader.open(try database.openContent(database.bindToRef(input.session.slice()), reference));
        defer reader.close();
        const bytes = try arena.alloc(u8, @intCast(reference.length));
        try std.testing.expectEqual(bytes.len, try reader.readRange(0, bytes));
        try std.testing.expectEqual(@as(u64, 1), try storage.testing.sqlite_only.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ input.binding.action_id, if (index < 5) "succeeded" else "failed" }));
        switch (index) {
            0 => {
                try std.testing.expect(std.mem.indexOf(u8, bytes, ".2 tool_result message_agent at=") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, " code=failed ") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, ".1 tool_result not_offered at=") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, " code=unknown_tool ") != null);
                try std.testing.expect(std.mem.indexOf(u8, bytes, "Message zzzzzz") != null);
            },
            1, 2 => {
                const offset: usize = if (index == 1) 0 else 13;
                const expected = try std.fmt.allocPrint(arena, "Entry {d}.0 call, bytes {d} to {d} of {d}:\n{s}", .{ call_address, offset, full_text.len, full_text.len, full_text[offset..] });
                try std.testing.expectEqualStrings(expected, bytes);
            },
            3 => {
                const line = try outlineLine(arena, bytes, try std.fmt.allocPrint(arena, "{d}.0 stop at=", .{stop_address}));
                for ([_][]const u8{ " key=", " cutoff=", " completion=" }) |token| try std.testing.expect(std.mem.indexOf(u8, line, token) != null);
            },
            4 => try std.testing.expect(std.mem.indexOf(u8, bytes, "empty selection") != null),
            5 => try std.testing.expect(std.mem.indexOf(u8, bytes, "offset must be within") != null),
            6 => try std.testing.expect(std.mem.indexOf(u8, bytes, "more than 4096 bytes") != null),
            7 => try std.testing.expect(std.mem.indexOf(u8, bytes, "not one well-formed JSON object") != null),
            else => unreachable,
        }
    }
    try database.activityPage(&.{ .session = source, .kinds = .initOne(.tool_result) }, page);
    try std.testing.expectEqual(3, page.count);
    const position = page.items[0].position;
    for ([_]u64{ 1, 3 }) |ordinal| {
        const sibling = try database.openActivityContent(&.{ .session = source, .position = position, .ordinal = ordinal });
        try storage.testing.sqlite_only.exec(&database, "UPDATE content SET byte_length=0,payload=X'' WHERE content_id=?1", .{sibling.content_id});
        try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, source.slice(), .{ .full = .{ .position = position, .ordinal = ordinal } }));
    }
    const result: core.ReadTranscript = .{ .full = .{ .position = position, .ordinal = 2 } };
    const response = "No Session zzzzzz in this Store; nothing was sent.";
    const resolved: protocol.ReadActivityContent = .{ .session = source, .position = position, .ordinal = 2 };
    try std.testing.expectEqualStrings(response, try readLocation(arena, try database.openActivityContent(&resolved), 0, window_bytes));
    const result_text = try std.fmt.allocPrint(arena, "Entry {d}.2 tool_result, bytes 0 to {d} of {d}:\n{s}", .{ position, response.len, response.len, response });
    try std.testing.expectEqualStrings(result_text, try laneTranscript(&database, arena, source.slice(), result));
    try std.testing.expectEqualStrings(result_text, try render(&database, arena, source.slice(), &result));

    const request: protocol.ReadActivityContent = .{ .session = source, .position = call_address };
    const location = try database.openActivityContent(&request);
    try storage.testing.sqlite_only.exec(&database, "UPDATE content SET form=1 WHERE content_id=?1", .{location.content_id});
    const damaged: core.ReadTranscript = .{ .full = .{ .position = call_address, .ordinal = 0 } };
    try std.testing.expectError(error.SessionDamaged, database.openActivityContent(&request));
    try std.testing.expectError(error.SessionDamaged, render(&database, arena, source.slice(), &damaged));
    try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, source.slice(), damaged));
    try std.testing.expectError(error.SessionDamaged, database.openActivityContent(&resolved));
    try std.testing.expectError(error.SessionDamaged, laneTranscript(&database, arena, source.slice(), result));
    try submitTestMessage(&database, &tmp, "next", "next", reader_session.slice(), "still here");
}

fn outlineLine(arena: std.mem.Allocator, bytes: []const u8, prefix: []const u8) ![]const u8 {
    _ = arena;
    const start = std.mem.indexOf(u8, bytes, prefix) orelse {
        std.debug.print("missing {s} in {s}\n", .{ prefix, bytes });
        return error.TestUnexpectedResult;
    };
    const rest = bytes[start..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
}

test "searchActivity finds start_agent call names and stored JSON arguments not call IDs" {
    const Store = storage.Store;
    const testingStore = storage.testing.testingSqliteStore;
    const submitTestMessage = storage.testingSubmitMessage;
    const settleCallsForTesting = storage.settleCallsForTesting;
    const ContentReader = storage.ContentReader;
    const testingContentReference = storage.testingContentReference;
    const canonicalCwd = storage.testingCanonicalCwd;
    const completeConfiguration = storage.testingCompleteConfiguration;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var database: Store = undefined;
    try testingStore(&database, &tmp, std.testing.io);
    defer database.close() catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("search-calls", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{ "read_transcript", "start_agent" });
    const session = (try database.configure(&command, .{})).accepted.session;
    try submitTestMessage(&database, &tmp, "search-call-task", "search-call-task", session.slice(), "make calls");
    const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
    const arguments = "{\"text\":\"find\\nthis\"}";
    const quoted = try std.json.Stringify.valueAlloc(arena, arguments, .{});
    const query_args = "{\"kinds\":[\"call\"],\"query\":\"START_AGENT\"}";
    const query_quoted = try std.json.Stringify.valueAlloc(arena, query_args, .{});
    try settleCallsForTesting(&database, &tmp, model, "search-call-metadata", &.{
        .{ .item_id = "start", .name = "start_agent", .encoded_call_id = "hidden-call-identity", .decoded_call_id = "hidden-call-identity", .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = arguments },
        .{ .item_id = "read", .name = "read_transcript", .encoded_call_id = "read", .decoded_call_id = "read", .encoded_arguments = query_quoted[1 .. query_quoted.len - 1], .decoded_arguments = query_args },
    });
    const result = try arena.create(protocol.ActivitySearchFacts);
    try checkLaneTranscript(&database, session.slice(), query_args);
    try checkLaneTranscript(&database, session.slice(), "{\"query\":\"start_agent\",\"kinds\":[\"reasoning\",\"compacted\"]}");
    var request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.call) };
    try request.query.set("start_agent");
    try database.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 2), result.count);
    for (result.items[0..result.count]) |*match| {
        try checkLaneTranscript(&database, session.slice(), try std.fmt.allocPrint(arena, "{{\"full\":\"{d}.{d}\"}}", .{ match.position, match.ordinal }));
    }
    try std.testing.expectEqualStrings("start_agent\n{\"text\":\"find\\nthis\"}", result.items[1].hits[0].snippet.slice());
    try request.query.set("find\\nthis");
    try database.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try request.query.set("find\nthis");
    try database.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try request.query.set("hidden-call-identity");
    try database.searchActivity(&request, result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    const start = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(start.tool == .start_agent);
    _ = try database.failCoreCall(start.binding, "invalid start arguments", .{});
    const read = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try run(&database, arena, &read, .{});
    const id = try storage.testing.sqlite_only.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{read.binding.action_id});
    const reference = try testingContentReference(&database, id);
    const bytes = try arena.alloc(u8, @intCast(reference.length));
    var reader: ContentReader = undefined;
    reader.open(try database.openContent(database.bindToRef(read.session.slice()), reference));
    defer reader.close();
    try std.testing.expectEqual(bytes.len, try reader.readRange(0, bytes));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "call start_agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"start_agent\\n") != null);
    try std.testing.expect(!database.isFenced());
}

test "read_transcript hosted call uses its recorded provider presentation" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const session = try storage.testing.configureTestSession(&database, "hosted-transcript");
            try storage.testingSubmitMessage(&database, &tmp, "hosted-input", "hosted-input", session.slice(), "search");
            const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleAnswerItemsForTesting(&database, &tmp, model, &.{
                "{\"type\":\"web_search_call\",\"id\":\"hosted\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"recorded provider query\",\"queries\":[\"recorded provider query\",\"second\\nline\"]}}",
                "{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}",
            }, "answer");
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = session, .kinds = .initOne(.hosted_call) }, page);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const item = &page.items[0];
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            try outline(&database, arena, session.slice(), item, &output.writer);
            const prefix = try std.fmt.allocPrint(arena, "{d}.0 hosted_call at=", .{item.position});
            try std.testing.expect(std.mem.startsWith(u8, output.written(), prefix));
            try std.testing.expect(std.mem.indexOf(u8, output.written(), " code=succeeded ") != null);
            try std.testing.expect(std.mem.indexOf(u8, output.written(), " action.kind=search action.targets_total=2") != null);
            try std.testing.expect(std.mem.endsWith(u8, output.written(), ": Search “recorded provider query”\n"));
            try checkLaneTranscript(&database, session.slice(), "{\"query\":\"recorded\",\"kinds\":[\"hosted_call\"]}");
            try checkLaneTranscript(&database, session.slice(), try std.fmt.allocPrint(arena, "{{\"full\":\"{d}.0\"}}", .{item.position}));
            const joined = "recorded provider query\nsecond\nline";
            for ([_]u64{ 0, 9, 23, 24 }) |offset| {
                const window = try laneTranscript(&database, arena, session.slice(), .{ .full = .{ .position = item.position, .ordinal = item.ordinal }, .offset = offset });
                const header = try std.fmt.allocPrint(arena, "Entry {d}.0 hosted_call, bytes {d} to {d} of {d}:\n{s}", .{ item.position, offset, joined.len, joined.len, joined[offset..] });
                try std.testing.expectEqualStrings(header, window);
            }
        }
    }.check);
}

test "read_transcript reads a hosted call with nothing to open as its outline, not as an empty text" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const session = try storage.testing.configureTestSession(&database, "hosted-bare-transcript");
            try storage.testingSubmitMessage(&database, &tmp, "hosted-bare-input", "hosted-bare-input", session.slice(), "search");
            const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleAnswerItemsForTesting(&database, &tmp, model, &.{
                "{\"type\":\"web_search_call\",\"id\":\"bare\",\"status\":\"completed\"}",
                "{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}",
            }, "answer");
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = session, .kinds = .initOne(.hosted_call) }, page);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const item = &page.items[0];
            try std.testing.expect(item.value.hosted_call.action.kind == .none);
            try std.testing.expect(item.body() == .none);
            var outlined: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer outlined.deinit();
            try outline(&database, arena, session.slice(), item, &outlined.writer);
            const address: core.TranscriptAddress = .{ .position = item.position, .ordinal = item.ordinal };
            try std.testing.expectEqualStrings(outlined.written(), try laneTranscript(&database, arena, session.slice(), .{ .full = address }));
            try std.testing.expectError(error.InvalidOffset, laneTranscript(&database, arena, session.slice(), .{ .full = address, .offset = 1 }));
        }
    }.check);
}

test "read_transcript reads a Message a database team deleted as its outline, marked content unavailable" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const session = try storage.testing.configureTestSession(&database, "gone-transcript");
            try storage.testingSubmitMessage(&database, &tmp, "gone-transcript-input", "gone-transcript-input", session.slice(), "deleted words");
            try storage.testing.withoutForeignKeys(&database, "DELETE FROM content WHERE content_id=(SELECT content_id FROM admission)", .{});
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = session, .kinds = .initOne(.admission) }, page);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const item = &page.items[0];
            try std.testing.expect(item.body() == .unavailable);
            var outlined: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer outlined.deinit();
            try outline(&database, arena, session.slice(), item, &outlined.writer);
            try std.testing.expect(std.mem.endsWith(u8, outlined.written(), " content unavailable\n"));
            const address: core.TranscriptAddress = .{ .position = item.position, .ordinal = item.ordinal };
            try std.testing.expectEqualStrings(outlined.written(), try laneTranscript(&database, arena, session.slice(), .{ .full = address }));
            try std.testing.expect(!database.isFenced());
        }
    }.check);
}

test "read_transcript lists instruction rows with their text and first line" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try storage.testing.canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try storage.testing.completeConfiguration("instruction-transcript-create", "", workspace, "model-a");
            const session = (try database.configure(&create, .{})).accepted.session;
            const text = "You are the release steward.\nSecond line.";
            var update = try storage.testing.completeConfiguration("instruction-transcript-update", session.slice(), workspace, "model-a");
            update.configuration.instructions = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) };
            try std.testing.expect(try database.configure(&update, .{}) == .accepted);
            try storage.testing.answerTestTurn(&database, &tmp, session.slice(), "instruction-transcript", &.{.{ .encoded = "ok", .decoded = "ok" }});
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = session, .kinds = .initOne(.instruction) }, page);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const item = &page.items[0];
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            try outline(&database, arena, session.slice(), item, &output.writer);
            const line = try outlineLine(arena, output.written(), try std.fmt.allocPrint(arena, "{d}.0 instruction at=", .{item.position}));
            try std.testing.expect(std.mem.indexOf(u8, line, " turn=1 revision=2 ") != null);
            try std.testing.expect(std.mem.endsWith(u8, line, try std.fmt.allocPrint(arena, " {d} bytes: \"You are the release steward.\"", .{text.len})));
        }
    }.check);
}

test "read_transcript lists skill rows with their facts, size and first line" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const session = try storage.testing.configureTestSession(&database, "skill-transcript");
            const text = "# Release notes\nSecond line.";
            try storage.testing.submitTestMessageBound(&database, &tmp, "skill-transcript-input", "skill-transcript-input", session.slice(), "use the skill", .{ .skills = &.{.{ .name = "release-notes", .bytes = text }} });
            _ = (try database.admitNextModelAttempt(.{})).?;
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = session, .kinds = .initOne(.skill) }, page);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const item = &page.items[0];
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            try outline(&database, arena, session.slice(), item, &output.writer);
            const line = try outlineLine(arena, output.written(), try std.fmt.allocPrint(arena, "{d}.0 skill at=", .{item.position}));
            try std.testing.expect(std.mem.indexOf(u8, line, try std.fmt.allocPrint(arena, " admission={d} turn={d} ordinal=1 name=\"release-notes\" ", .{ item.value.skill.admission, item.value.skill.turn })) != null);
            try std.testing.expect(std.mem.endsWith(u8, line, try std.fmt.allocPrint(arena, " {d} bytes: \"# Release notes\"", .{text.len})));
        }
    }.check);
}

test "read_transcript diagnostic omits private report text and refuses descendant evidence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const session = "k7m2qx";
    var item: protocol.ActivityItem = .{ .position = 42, .ordinal = 0, .at = 1, .value = .{ .turn_ended = .{
        .session = try .from(session),
        .turn = 1,
        .operation = 7,
        .ending = .failed,
        .code = try .from("private-sentinel"),
        .report = .ofMessage("private-sentinel"),
        .content = null,
        .timer_update = true,
        .diagnostic = .{ .subject = .{ .model = .{ .operation = 7, .attempt = 1 } }, .observed_at = 1, .evidence = .{ .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded } } },
    } } };
    const result = try explainEntry(arena.allocator(), session, &item);
    try std.testing.expect(std.mem.indexOf(u8, result, "Timer update") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "No model request was sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "private-sentinel") == null);
    try std.testing.expectEqualStrings(no_diagnostic, try explainEntry(arena.allocator(), "v948er", &item));
    const row = &item.value.turn_ended.diagnostic.?;
    row.evidence = .{ .primary = .{ .cause = .{ .provider = .malformed_output }, .effect = .answered, .status = 200 } };
    row.decoder_reason = .MissingProviderField;
    const decoded = try explainEntry(arena.allocator(), session, &item);
    try std.testing.expect(std.mem.indexOf(u8, decoded, "reply (MissingProviderField). HTTP 200.") != null);
    try std.testing.expect(std.mem.indexOf(u8, decoded, "private-sentinel") == null);
    try std.testing.expectEqualStrings(no_diagnostic, try explainEntry(arena.allocator(), "v948er", &item));
    item.value.turn_ended.diagnostic = null;
    const legacy = try explainEntry(arena.allocator(), session, &item);
    try std.testing.expect(std.mem.indexOf(u8, legacy, "private-sentinel") == null);
    try std.testing.expect(std.mem.indexOf(u8, legacy, "No model request was sent") == null);
}

test "read_transcript diagnostic reads only the addressed failure in the caller's Store page" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const session = try storage.testing.configureTestSession(&database, "diagnostic-transcript");
            try storage.testingSubmitMessage(&database, &tmp, "input", "input", session.slice(), "private-sentinel");
            const binding = (try database.admitNextModelAttempt(.{})).?.permit.binding;
            const failure: storage.ModelFailure = .{ .uncorrelated = "provider_authentication_backend_failed" };
            try database.settleModelAttemptFailure(binding, failure.withEvidence(.{ .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded } }), .ordinary, .{});
            const page = try arena.create(protocol.ActivityFacts);
            try database.activityPage(&.{ .session = session, .kinds = .initOne(.turn_ended) }, page);
            try std.testing.expectEqual(1, page.count);
            const entry = &page.items[0];
            try checkLaneTranscript(&database, session.slice(), try std.fmt.allocPrint(arena, "{{\"diagnostic\":\"{d}.{d}\"}}", .{ entry.position, entry.ordinal }));
            var args: core.ReadTranscript = .{ .diagnostic = .{ .position = entry.position, .ordinal = entry.ordinal } };
            const text = try render(&database, arena, session.slice(), &args);
            try std.testing.expect(std.mem.indexOf(u8, text, "No model request was sent") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "private-sentinel") == null);
            args.diagnostic.?.ordinal = entry.ordinal + 1;
            try std.testing.expectEqualStrings(no_diagnostic, try render(&database, arena, session.slice(), &args));
        }
    }.check);
}
