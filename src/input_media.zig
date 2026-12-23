const std = @import("std");

pub const Format = enum(u8) {
    png = 1,
    jpeg = 2,
    gif = 3,
    webp = 4,

    pub const all = std.enums.values(Format);
    pub const original_before_preview = [_]Format{ .gif, .webp, .png, .jpeg };

    pub const max_label_bytes = blk: {
        var size: usize = 0;
        for (all) |format| size = @max(size, format.label().len);
        break :blk size;
    };

    pub fn label(self: Format) []const u8 {
        return switch (self) {
            .png => "PNG",
            .jpeg => "JPEG",
            .gif => "GIF",
            .webp => "WebP",
        };
    }

    pub fn mime(self: Format) []const u8 {
        return switch (self) {
            inline else => |format| "image/" ++ @tagName(format),
        };
    }

    pub fn fromApiMime(text: []const u8) ?Format {
        for (all) |format| if (std.mem.eql(u8, text, format.mime())) return format;
        return null;
    }

    pub fn fromMime(text: []const u8) ?Format {
        for (all) |format| if (std.ascii.eqlIgnoreCase(text, format.mime())) return format;
        return null;
    }
};

pub fn failureReason(err: anyerror) []const u8 {
    return if (err == error.AnimatedImage) "animated images are not supported" else @errorName(err);
}

pub const Metadata = struct {
    format: Format,
    width: u32,
    height: u32,
};

pub const Limits = struct {
    max_bytes: u64 = 384_000_000,
    max_dimension: u32 = std.math.maxInt(u32),
};

pub const Error = error{ AnimatedImage, UnsupportedImage, MalformedImage, TruncatedImage, ImageMimeMismatch, ImageResourceLimit };

pub fn inspect(bytes: []const u8, assertion: ?Format, limits: Limits) Error!Metadata {
    var scanner = try Scanner.init(bytes.len, assertion, limits);
    var allowance = bytes.len;
    _ = try scanner.advance(bytes, &allowance);
    return scanner.finish();
}

pub const Scanner = struct {
    length: u64,
    assertion: ?Format,
    limits: Limits,
    position: u64 = 0,
    metadata: ?Metadata = null,
    state: union(enum) {
        signature: struct { bytes: [12]u8 = undefined, len: u4 = 0 },
        png: Png,
        jpeg: Jpeg,
        gif: Gif,
        webp: Webp,
    } = .{ .signature = .{} },

    pub fn init(length: u64, assertion: ?Format, limits: Limits) Error!Scanner {
        if (length > limits.max_bytes or length > @import("content_string.zig").max_bytes) return error.ImageResourceLimit;
        if (length < 2) return error.TruncatedImage;
        return .{ .length = length, .assertion = assertion, .limits = limits };
    }

    pub fn advance(self: *Scanner, bytes: []const u8, allowance: *usize) Error!usize {
        const count = @min(bytes.len, allowance.*);
        if (count > self.length - self.position) return error.MalformedImage;
        for (bytes[0..count]) |byte| {
            self.position += 1;
            switch (self.state) {
                .signature => |*signature| {
                    signature.bytes[signature.len] = byte;
                    signature.len += 1;
                    if (signature.len == 2 and std.mem.eql(u8, signature.bytes[0..2], "\xff\xd8")) {
                        try self.checkFormat(.jpeg);
                        self.state = .{ .jpeg = .{} };
                    } else if (signature.len == 6 and (std.mem.eql(u8, signature.bytes[0..6], "GIF87a") or std.mem.eql(u8, signature.bytes[0..6], "GIF89a"))) {
                        try self.checkFormat(.gif);
                        self.state = .{ .gif = .{} };
                    } else if (signature.len == 8 and !std.mem.eql(u8, signature.bytes[0..4], "RIFF")) {
                        if (!std.mem.eql(u8, signature.bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.UnsupportedImage;
                        try self.checkFormat(.png);
                        self.state = .{ .png = .{} };
                    } else if (signature.len == 12) {
                        if (!std.mem.eql(u8, signature.bytes[8..12], "WEBP")) return error.UnsupportedImage;
                        try self.checkFormat(.webp);
                        const size = std.mem.readInt(u32, signature.bytes[4..8], .little);
                        if (size < 4 or size & 1 != 0) return error.MalformedImage;
                        self.state = .{ .webp = .{ .remaining = size - 4 } };
                    }
                },
                inline else => |*parser, tag| if (try parser.feed(byte)) |size| {
                    const format = comptime std.meta.stringToEnum(Format, @tagName(tag)).?;
                    try self.dimensions(format, size[0], size[1]);
                },
            }
        }
        allowance.* -= count;
        return count;
    }

    fn checkFormat(self: *const Scanner, actual: Format) Error!void {
        if (self.assertion) |asserted| if (actual != asserted) return error.ImageMimeMismatch;
    }

    fn dimensions(self: *Scanner, format: Format, width: u32, height: u32) Error!void {
        if (width == 0 or height == 0) return error.MalformedImage;
        if (width > self.limits.max_dimension or height > self.limits.max_dimension) return error.ImageResourceLimit;
        _ = std.math.mul(u64, width, height) catch return error.ImageResourceLimit;
        self.metadata = .{ .format = format, .width = width, .height = height };
    }

    pub fn finish(self: *const Scanner) Error!Metadata {
        if (self.position != self.length) return error.TruncatedImage;
        switch (self.state) {
            .signature => return error.TruncatedImage,
            .webp => |webp| {
                if (webp.remaining != 0 or webp.header_len != 0) return error.TruncatedImage;
                if (!webp.image) return error.MalformedImage;
            },
            inline else => |parser| if (parser.stage != .done) return error.TruncatedImage,
        }
        return self.metadata orelse error.MalformedImage;
    }
};

const Gif = struct {
    const Stage = enum { screen, palette, block, extension, descriptor, code_size, size, data, done };

    stage: Stage = .screen,
    header: [9]u8 = undefined,
    at: u8 = 0,
    remaining: u16 = 0,
    screen: [2]u32 = undefined,
    frame: enum { absent, reading, complete } = .absent,
    first: bool = false,
    extension: u8 = 0,

    fn paletteBytes(flags: u8) u16 {
        return if (flags & 0x80 != 0) @as(u16, 6) << @intCast(flags & 7) else 0;
    }

    fn afterPalette(self: *const Gif) Stage {
        return if (self.frame == .reading) .code_size else .block;
    }

    fn feed(self: *Gif, byte: u8) Error!?[2]u32 {
        switch (self.stage) {
            .done => return error.MalformedImage,
            .screen, .descriptor => {
                self.header[self.at] = byte;
                self.at += 1;
                if (self.at < (if (self.stage == .screen) @as(u8, 7) else 9)) return null;
                self.at = 0;
                const x = std.mem.readInt(u16, self.header[0..2], .little);
                const y = std.mem.readInt(u16, self.header[2..4], .little);
                const opening = self.stage == .screen;
                self.remaining = paletteBytes(self.header[if (opening) 4 else 8]);
                self.stage = if (self.remaining > 0) .palette else self.afterPalette();
                if (opening) {
                    self.screen = .{ x, y };
                    return self.screen;
                }
                const width: u32 = std.mem.readInt(u16, self.header[4..6], .little);
                const height: u32 = std.mem.readInt(u16, self.header[6..8], .little);
                if (width == 0 or height == 0 or x + width > self.screen[0] or y + height > self.screen[1]) return error.MalformedImage;
            },
            .palette, .data => {
                self.remaining -= 1;
                if (self.remaining == 0) self.stage = if (self.stage == .data) .size else self.afterPalette();
            },
            .block => switch (byte) {
                0x2c => {
                    if (self.frame == .complete) return error.AnimatedImage;
                    self.frame = .reading;
                    self.stage = .descriptor;
                },
                0x21 => self.stage = .extension,
                0x3b => if (self.frame == .complete) {
                    self.stage = .done;
                } else return error.MalformedImage,
                else => return error.MalformedImage,
            },
            .extension => {
                if (byte == 0x01 and self.frame == .complete) return error.AnimatedImage;
                self.extension = byte;
                self.first = true;
                self.stage = .size;
            },
            .code_size => {
                if (byte < 2 or byte > 8) return error.MalformedImage;
                self.first = true;
                self.stage = .size;
            },
            .size => {
                if (self.frame == .reading) {
                    if (self.first and byte == 0) return error.MalformedImage;
                } else switch (self.extension) {
                    0xf9 => if (byte != (if (self.first) @as(u8, 4) else 0)) return error.MalformedImage,
                    0xff => if (self.first and byte != 11) return error.MalformedImage,
                    0x01 => if (self.first and byte != 12) return error.MalformedImage,
                    else => {},
                }
                self.first = false;
                if (byte == 0) {
                    if (self.frame == .reading or self.extension == 0x01) self.frame = .complete;
                    self.stage = .block;
                } else {
                    self.remaining = byte;
                    self.stage = .data;
                }
            },
        }
        return null;
    }
};

const Webp = struct {
    remaining: u32,
    header: [8]u8 = undefined,
    header_len: u8 = 0,
    prefix: [10]u8 = undefined,
    at: u32 = 0,
    size: u32 = 0,
    canvas: ?[2]u32 = null,
    image: bool = false,

    fn chunk(self: *const Webp, name: *const [4]u8) bool {
        return std.mem.eql(u8, self.header[0..4], name);
    }

    fn feed(self: *Webp, byte: u8) Error!?[2]u32 {
        if (self.remaining == 0) return error.MalformedImage;
        self.remaining -= 1;
        if (self.header_len < 8) {
            self.header[self.header_len] = byte;
            self.header_len += 1;
            if (self.header_len < 8) return null;
            self.size = std.mem.readInt(u32, self.header[4..8], .little);
            if (self.size > self.remaining or self.size + (self.size & 1) > self.remaining) return error.MalformedImage;
            if (self.chunk("VP8X")) {
                if (self.image or self.canvas != null or self.size != 10) return error.MalformedImage;
            } else if (self.chunk("VP8 ") or self.chunk("VP8L")) {
                if (self.image or self.size <= (if (self.chunk("VP8 ")) @as(u32, 10) else 5)) return error.MalformedImage;
            } else if (self.canvas == null and !self.image) return error.MalformedImage;
            self.at = 0;
            if (self.size == 0) self.header_len = 0;
            return null;
        }
        if (self.at == self.size and byte != 0) return error.MalformedImage;
        if (self.at < self.prefix.len) self.prefix[self.at] = byte;
        self.at += 1;
        if (self.at == self.size + (self.size & 1)) self.header_len = 0;
        if (self.at == 10 and self.chunk("VP8X")) {
            if (self.prefix[0] & 2 != 0) return error.AnimatedImage;
            const width = @as(u32, std.mem.readInt(u24, self.prefix[4..7], .little)) + 1;
            const height = @as(u32, std.mem.readInt(u24, self.prefix[7..10], .little)) + 1;
            if (@as(u64, width) * height > std.math.maxInt(u32)) return error.MalformedImage;
            self.canvas = .{ width, height };
            return self.canvas;
        }
        if (self.at == 10 and self.chunk("VP8 ")) {
            const tag = std.mem.readInt(u24, self.prefix[0..3], .little);
            if (tag & 0x19 != 0x10 or tag >> 5 >= self.size - 10 or !std.mem.eql(u8, self.prefix[3..6], "\x9d\x01\x2a")) return error.MalformedImage;
            return self.frame(.{ std.mem.readInt(u16, self.prefix[6..8], .little) & 0x3fff, std.mem.readInt(u16, self.prefix[8..10], .little) & 0x3fff });
        }
        if (self.at == 5 and self.chunk("VP8L")) {
            const bits = std.mem.readInt(u32, self.prefix[1..5], .little);
            if (self.prefix[0] != 0x2f or bits >> 29 != 0) return error.MalformedImage;
            return self.frame(.{ (bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1 });
        }
        return null;
    }

    fn frame(self: *Webp, dimensions: [2]u32) Error!?[2]u32 {
        if (self.canvas) |canvas| if (!std.mem.eql(u32, &canvas, &dimensions)) return error.MalformedImage;
        self.image = true;
        return dimensions;
    }
};

const Png = struct {
    stage: enum { header, payload, crc, done } = .header,
    header: [8]u8 = undefined,
    header_len: u4 = 0,
    length: u32 = 0,
    at: u32 = 0,
    prefix: [13]u8 = undefined,
    crc: u32 = 0xffffffff,
    claimed_crc: u32 = 0,
    crc_len: u3 = 0,
    ihdr: bool = false,
    palette: bool = false,
    idat: bool = false,
    idat_ended: bool = false,
    data_bytes: u64 = 0,
    color: u8 = 0,
    depth: u8 = 0,

    fn chunk(self: *const Png, name: *const [4]u8) bool {
        return std.mem.eql(u8, self.header[4..8], name);
    }

    fn feed(self: *Png, byte: u8) Error!?[2]u32 {
        switch (self.stage) {
            .done => return error.MalformedImage,
            .header => {
                self.header[self.header_len] = byte;
                self.header_len += 1;
                if (self.header_len < 8) return null;
                self.length = std.mem.readInt(u32, self.header[0..4], .big);
                if (self.length > std.math.maxInt(i32)) return error.MalformedImage;
                for (self.header[4..8]) |letter| if (!std.ascii.isAlphabetic(letter)) return error.MalformedImage;
                if (!std.ascii.isUpper(self.header[6])) return error.MalformedImage;
                if (!self.ihdr and !self.chunk("IHDR")) return error.MalformedImage;
                if (self.chunk("acTL") or self.chunk("fcTL") or self.chunk("fdAT")) return error.UnsupportedImage;
                if (self.chunk("IHDR")) {
                    if (self.ihdr or self.length != 13) return error.MalformedImage;
                } else if (self.chunk("PLTE")) {
                    if (self.palette or self.idat or self.length == 0 or self.length % 3 != 0 or self.length > 768 or self.color == 0 or self.color == 4) return error.MalformedImage;
                    if (self.color == 3 and self.length / 3 > @as(u32, 1) << @intCast(self.depth)) return error.MalformedImage;
                    self.palette = true;
                } else if (self.chunk("IDAT")) {
                    if (self.idat_ended or (self.color == 3 and !self.palette)) return error.MalformedImage;
                    self.idat = true;
                    self.data_bytes = std.math.add(u64, self.data_bytes, self.length) catch return error.ImageResourceLimit;
                } else if (self.chunk("IEND")) {
                    if (self.length != 0 or !self.idat or self.data_bytes == 0) return error.MalformedImage;
                } else if (std.ascii.isUpper(self.header[4])) return error.UnsupportedImage;
                if (self.idat and !self.chunk("IDAT")) self.idat_ended = true;
                self.crc = 0xffffffff;
                for (self.header[4..8]) |letter| self.crc = crcByte(self.crc, letter);
                self.at = 0;
                self.crc_len = 0;
                self.claimed_crc = 0;
                self.stage = if (self.length == 0) .crc else .payload;
            },
            .payload => {
                if (self.at < self.prefix.len) self.prefix[self.at] = byte;
                self.crc = crcByte(self.crc, byte);
                self.at += 1;
                if (self.at == self.length) self.stage = .crc;
            },
            .crc => {
                self.claimed_crc = (self.claimed_crc << 8) | byte;
                self.crc_len += 1;
                if (self.crc_len < 4) return null;
                if (self.claimed_crc != ~self.crc) return error.MalformedImage;
                if (self.chunk("IEND")) {
                    self.stage = .done;
                    return null;
                }
                self.stage = .header;
                self.header_len = 0;
                if (self.chunk("IHDR")) {
                    self.ihdr = true;
                    self.depth = self.prefix[8];
                    self.color = self.prefix[9];
                    const valid_depth = switch (self.color) {
                        0 => self.depth == 1 or self.depth == 2 or self.depth == 4 or self.depth == 8 or self.depth == 16,
                        2, 4, 6 => self.depth == 8 or self.depth == 16,
                        3 => self.depth == 1 or self.depth == 2 or self.depth == 4 or self.depth == 8,
                        else => false,
                    };
                    if (!valid_depth or self.prefix[10] != 0 or self.prefix[11] != 0 or self.prefix[12] > 1) return error.MalformedImage;
                    const width = std.mem.readInt(u32, self.prefix[0..4], .big);
                    const height = std.mem.readInt(u32, self.prefix[4..8], .big);
                    if (width > std.math.maxInt(i32) or height > std.math.maxInt(i32)) return error.MalformedImage;
                    return .{ width, height };
                }
            },
        }
        return null;
    }
};

fn crcByte(initial: u32, byte: u8) u32 {
    var crc = initial ^ @as(u32, byte);
    for (0..8) |_| crc = if (crc & 1 == 0) crc >> 1 else (crc >> 1) ^ 0xedb88320;
    return crc;
}

const Jpeg = struct {
    const Stage = enum { marker_start, marker, length_hi, length_lo, payload, entropy, entropy_marker, done };
    const TablePhase = enum { header, quant, counts, symbols };

    const Move = struct {
        stage: Stage,
        phase: TablePhase,
        dimensions: ?[2]u32 = null,
    };

    stage: Stage = .marker_start,
    marker: u8 = 0,
    length: u16 = 0,
    at: u16 = 0,
    prefix: [6]u8 = undefined,
    trailer: [3]u8 = undefined,
    frame: bool = false,
    progressive: bool = false,
    components: u8 = 0,
    component_ids: [32]u8 = @splat(0),
    component_quant: [64]u8 = @splat(0),
    scan_ids: [32]u8 = @splat(0),
    covered_ids: [32]u8 = @splat(0),
    scan_data: bool = false,
    next_restart: u3 = 0,
    scan_quant: u8 = 0,
    scan_dc: u8 = 0,
    scan_ac: u8 = 0,
    scans: u32 = 0,
    scan_bytes: u64 = 0,
    restart_interval: u16 = 0,
    table_phase: TablePhase = .header,
    table_id: u3 = 0,
    table_precision: u1 = 0,
    table_high: u8 = 0,
    table_left: u16 = 0,
    table_symbols: u16 = 0,
    table_slots: u32 = 0,
    symbol_ids: [32]u8 = @splat(0),
    quant_tables: u8 = 0,
    dc_tables: u8 = 0,
    ac_tables: u8 = 0,

    fn has(set: *const [32]u8, id: u8) bool {
        return set[id / 8] & (@as(u8, 1) << @intCast(id % 8)) != 0;
    }

    fn include(set: *[32]u8, id: u8) void {
        set[id / 8] |= @as(u8, 1) << @intCast(id % 8);
    }

    fn moveTo(self: *const Jpeg, stage: Stage) Move {
        return .{ .stage = stage, .phase = self.table_phase };
    }

    fn startMarker(self: *Jpeg, byte: u8) Error!Stage {
        if (byte == 0xff) return .marker;
        if (byte == 0xd9) {
            if (!self.frame or self.scans == 0 or self.scan_bytes == 0 or !std.mem.eql(u8, &self.component_ids, &self.covered_ids)) return error.MalformedImage;
            return .done;
        }
        if (byte == 0x00 or byte == 0xd8 or byte == 0x01 or (byte >= 0xd0 and byte <= 0xd7)) return error.MalformedImage;
        if (!((byte >= 0xe0 and byte <= 0xef) or byte == 0xfe or byte == 0xc0 or byte == 0xc1 or byte == 0xc2 or byte == 0xc4 or byte == 0xdb or byte == 0xda or byte == 0xdd)) return error.UnsupportedImage;
        self.marker = byte;
        return .length_hi;
    }

    fn step(self: *Jpeg, byte: u8) Error!Move {
        switch (self.stage) {
            .done => return error.MalformedImage,
            .marker_start => {
                if (byte != 0xff) return error.MalformedImage;
                return self.moveTo(.marker);
            },
            .marker => return self.moveTo(try self.startMarker(byte)),
            .length_hi => {
                self.length = @as(u16, byte) << 8;
                return self.moveTo(.length_lo);
            },
            .length_lo => {
                self.length |= byte;
                if (self.length < 2) return error.MalformedImage;
                self.length -= 2;
                self.at = 0;
                self.scan_ids = @splat(0);
                self.scan_quant = 0;
                self.scan_dc = 0;
                self.scan_ac = 0;
                if (self.length == 0) return self.endSegment(.header);
                return .{ .stage = .payload, .phase = .header };
            },
            .payload => {
                if (self.at < self.prefix.len) self.prefix[self.at] = byte;
                var phase = self.table_phase;
                if (self.marker == 0xdb or self.marker == 0xc4) phase = try self.tableByte(byte);
                if (self.marker == 0xc0 or self.marker == 0xc1 or self.marker == 0xc2) try self.frameByte(byte);
                if (self.marker == 0xda) try self.scanByte(byte);
                self.at += 1;
                if (self.at == self.length) return self.endSegment(phase);
                return .{ .stage = .payload, .phase = phase };
            },
            .entropy => {
                if (byte == 0xff) return self.moveTo(.entropy_marker);
                self.scan_bytes += 1;
                self.scan_data = true;
                return self.moveTo(.entropy);
            },
            .entropy_marker => {
                if (byte == 0xff) return self.moveTo(.entropy_marker);
                if (byte == 0 or (byte >= 0xd0 and byte <= 0xd7)) {
                    if (byte != 0) {
                        if (self.restart_interval == 0 or byte - 0xd0 != self.next_restart) return error.MalformedImage;
                        self.next_restart +%= 1;
                    } else {
                        self.scan_bytes += 1;
                        self.scan_data = true;
                    }
                    return self.moveTo(.entropy);
                }
                if (!self.scan_data) return error.MalformedImage;
                return self.moveTo(try self.startMarker(byte));
            },
        }
    }

    fn feed(self: *Jpeg, byte: u8) Error!?[2]u32 {
        const move = try self.step(byte);
        self.stage = move.stage;
        self.table_phase = move.phase;
        return move.dimensions;
    }

    fn frameByte(self: *Jpeg, byte: u8) Error!void {
        if (self.at == 5) {
            if (self.frame or byte == 0 or self.length != 6 + @as(u16, 3) * byte) return error.MalformedImage;
            self.components = byte;
        } else if (self.at >= 6) {
            switch ((self.at - 6) % 3) {
                0 => {
                    if (has(&self.component_ids, byte)) return error.MalformedImage;
                    include(&self.component_ids, byte);
                    self.table_high = byte;
                },
                1 => if (byte >> 4 == 0 or byte >> 4 > 4 or byte & 15 == 0 or byte & 15 > 4) return error.MalformedImage,
                2 => {
                    if (byte > 3) return error.MalformedImage;
                    self.component_quant[self.table_high / 4] |= byte << @intCast((self.table_high % 4) * 2);
                },
                else => unreachable,
            }
        }
    }

    fn scanByte(self: *Jpeg, byte: u8) Error!void {
        if (self.at == 0) {
            if (!self.frame or byte == 0 or byte > self.components or self.length != 4 + @as(u16, 2) * byte) return error.MalformedImage;
        } else if (self.at < self.length - 3) {
            if (self.at % 2 == 1) {
                if (!has(&self.component_ids, byte) or has(&self.scan_ids, byte)) return error.MalformedImage;
                include(&self.scan_ids, byte);
                const table = (self.component_quant[byte / 4] >> @intCast((byte % 4) * 2)) & 3;
                self.scan_quant |= @as(u8, 1) << @intCast(table);
            } else {
                if (byte >> 4 > 3 or byte & 15 > 3) return error.MalformedImage;
                self.scan_dc |= @as(u8, 1) << @intCast(byte >> 4);
                self.scan_ac |= @as(u8, 1) << @intCast(byte & 15);
            }
        } else self.trailer[self.at - (self.length - 3)] = byte;
    }

    fn tableByte(self: *Jpeg, byte: u8) Error!TablePhase {
        switch (self.table_phase) {
            .header => {
                if (byte & 15 > 3 or byte >> 4 > 1) return error.MalformedImage;
                self.table_id = @intCast(byte & 15);
                self.table_precision = @intCast(byte >> 4);
                if (self.marker == 0xdb) {
                    self.table_left = @as(u16, 64) << self.table_precision;
                    return .quant;
                }
                self.table_left = 16;
                self.table_symbols = 0;
                self.table_slots = 1;
                self.symbol_ids = @splat(0);
                return .counts;
            },
            .quant => {
                if (self.table_precision == 0) {
                    if (byte == 0) return error.MalformedImage;
                } else if (self.table_left % 2 == 0) {
                    self.table_high = byte;
                } else if (self.table_high == 0 and byte == 0) return error.MalformedImage;
                self.table_left -= 1;
                if (self.table_left != 0) return .quant;
                self.quant_tables |= @as(u8, 1) << self.table_id;
                return .header;
            },
            .counts => {
                self.table_slots *= 2;
                if (byte >= self.table_slots) return error.MalformedImage;
                self.table_slots -= byte;
                self.table_symbols += byte;
                if (self.table_symbols > 256) return error.MalformedImage;
                self.table_left -= 1;
                if (self.table_left != 0) return .counts;
                if (self.table_symbols == 0) return error.MalformedImage;
                self.table_left = self.table_symbols;
                return .symbols;
            },
            .symbols => {
                if (has(&self.symbol_ids, byte)) return error.MalformedImage;
                include(&self.symbol_ids, byte);
                if (self.table_precision == 0 and byte > 15) return error.MalformedImage;
                self.table_left -= 1;
                if (self.table_left != 0) return .symbols;
                if (self.table_precision == 0) self.dc_tables |= @as(u8, 1) << self.table_id else self.ac_tables |= @as(u8, 1) << self.table_id;
                return .header;
            },
        }
    }

    fn endSegment(self: *Jpeg, phase: TablePhase) Error!Move {
        switch (self.marker) {
            0xc0, 0xc1, 0xc2 => {
                if (self.length < 6 or self.components == 0) return error.MalformedImage;
                if (self.prefix[0] != 8 and !(self.marker != 0xc0 and self.prefix[0] == 12)) return error.MalformedImage;
                self.frame = true;
                self.progressive = self.marker == 0xc2;
                return .{
                    .stage = .marker_start,
                    .phase = phase,
                    .dimensions = .{ std.mem.readInt(u16, self.prefix[3..5], .big), std.mem.readInt(u16, self.prefix[1..3], .big) },
                };
            },
            0xda => {
                if (self.length < 4) return error.MalformedImage;
                const spectral = &self.trailer;
                if (spectral[0] > spectral[1] or spectral[1] > 63 or spectral[2] >> 4 > 13 or spectral[2] & 15 > 13) return error.MalformedImage;
                if (!self.progressive and !std.mem.eql(u8, spectral, &.{ 0, 63, 0 })) return error.MalformedImage;
                if (self.progressive and ((spectral[0] == 0 and spectral[1] != 0) or (spectral[0] != 0 and self.prefix[0] != 1))) return error.MalformedImage;
                if (self.progressive and spectral[2] >> 4 != 0 and spectral[2] & 15 != (spectral[2] >> 4) - 1) return error.MalformedImage;
                if (self.scan_quant & ~self.quant_tables != 0) return error.MalformedImage;
                if ((!self.progressive or (spectral[0] == 0 and spectral[2] >> 4 == 0)) and self.scan_dc & ~self.dc_tables != 0) return error.MalformedImage;
                if ((!self.progressive or spectral[0] != 0) and self.scan_ac & ~self.ac_tables != 0) return error.MalformedImage;
                if (spectral[0] == 0 and spectral[2] >> 4 == 0) {
                    for (&self.covered_ids, self.scan_ids) |*covered, scanned| covered.* |= scanned;
                }
                self.scans = std.math.add(u32, self.scans, 1) catch return error.ImageResourceLimit;
                self.scan_data = false;
                self.next_restart = 0;
                return .{ .stage = .entropy, .phase = phase };
            },
            0xdd => {
                if (self.length != 2) return error.MalformedImage;
                self.restart_interval = std.mem.readInt(u16, self.prefix[0..2], .big);
            },
            0xdb => if (self.length < 65 or phase != .header) return error.MalformedImage,
            0xc4 => if (self.length < 18 or phase != .header) return error.MalformedImage,
            else => {},
        }
        return .{ .stage = .marker_start, .phase = phase };
    }
};

pub const png_fixture = "\x89PNG\r\n\x1a\n" ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
    "\x00\x00\x00\x0dIDAT\x08\xd7\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x72\x9c\x52\x67" ++
    "\x00\x00\x00\x00IEND\xae\x42\x60\x82";

const jpeg_tables = "\xff\xdb\x00\x43\x00" ++ "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01" ++
    "\xff\xc4\x00\x26\x00\x01" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x10\x01" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00";
const jpeg_fixture = "\xff\xd8" ++ jpeg_tables ++ "\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++
    "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\x00\x02\xff\xd9";

const JpegRow = struct {
    from: Jpeg.Stage,
    from_phase: Jpeg.TablePhase,
    prefix: []const u8,
    byte: u8,
    err: ?Error = null,
};

const jpeg_frame = "\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00";
const jpeg_sos = "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00";
const jpeg_scanned = jpeg_tables ++ jpeg_frame ++ jpeg_sos;
const jpeg_dht_counts = "\xff\xc4\x00\x26\x00\x01" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

const jpeg_rows = [_]JpegRow{
    .{ .from = .marker_start, .from_phase = .header, .prefix = "", .byte = 0xff },
    .{ .from = .marker_start, .from_phase = .header, .prefix = "", .byte = 0x00, .err = error.MalformedImage },
    .{ .from = .marker, .from_phase = .header, .prefix = "\xff", .byte = 0xdb },
    .{ .from = .marker, .from_phase = .header, .prefix = "\xff", .byte = 0xff },
    .{ .from = .marker, .from_phase = .header, .prefix = "\xff", .byte = 0x02, .err = error.UnsupportedImage },
    .{ .from = .marker, .from_phase = .header, .prefix = "\xff", .byte = 0x00, .err = error.MalformedImage },
    .{ .from = .length_hi, .from_phase = .header, .prefix = "\xff\xdb", .byte = 0x00 },
    .{ .from = .length_lo, .from_phase = .header, .prefix = "\xff\xdb\x00", .byte = 0x43 },
    .{ .from = .length_lo, .from_phase = .header, .prefix = "\xff\xdb\x00", .byte = 0x01, .err = error.MalformedImage },
    .{ .from = .payload, .from_phase = .header, .prefix = "\xff\xdb\x00\x43", .byte = 0x00 },
    .{ .from = .payload, .from_phase = .quant, .prefix = "\xff\xdb\x00\x43\x00", .byte = 0x01 },
    .{ .from = .payload, .from_phase = .quant, .prefix = "\xff\xdb\x00\x43\x00", .byte = 0x00, .err = error.MalformedImage },
    .{ .from = .payload, .from_phase = .quant, .prefix = jpeg_tables[0..68], .byte = jpeg_tables[68] },
    .{ .from = .payload, .from_phase = .header, .prefix = "\xff\xc4\x00\x26", .byte = 0x00 },
    .{ .from = .payload, .from_phase = .counts, .prefix = jpeg_dht_counts[0..20], .byte = jpeg_dht_counts[20] },
    .{ .from = .payload, .from_phase = .counts, .prefix = "\xff\xc4\x00\x26\x00", .byte = 0x02, .err = error.MalformedImage },
    .{ .from = .payload, .from_phase = .symbols, .prefix = jpeg_dht_counts, .byte = 0x00 },
    .{ .from = .payload, .from_phase = .symbols, .prefix = jpeg_dht_counts, .byte = 0x10, .err = error.MalformedImage },
    .{ .from = .payload, .from_phase = .header, .prefix = jpeg_frame[0..9], .byte = 0x00, .err = error.MalformedImage },
    .{ .from = .payload, .from_phase = .header, .prefix = jpeg_frame[0..9], .byte = 0x01 },
    .{ .from = .payload, .from_phase = .header, .prefix = jpeg_frame[0..12], .byte = jpeg_frame[12] },
    .{ .from = .entropy, .from_phase = .header, .prefix = jpeg_scanned, .byte = 0x01 },
    .{ .from = .entropy, .from_phase = .header, .prefix = jpeg_scanned, .byte = 0xff },
    .{ .from = .entropy_marker, .from_phase = .header, .prefix = jpeg_scanned ++ "\xff", .byte = 0x00 },
    .{ .from = .entropy_marker, .from_phase = .header, .prefix = jpeg_scanned ++ "\xff", .byte = 0xff },
    .{ .from = .entropy_marker, .from_phase = .header, .prefix = jpeg_scanned ++ "\xff", .byte = 0xd9, .err = error.MalformedImage },
    .{ .from = .entropy_marker, .from_phase = .header, .prefix = jpeg_scanned ++ "\x01\xff", .byte = 0xd9 },
    .{ .from = .entropy_marker, .from_phase = .header, .prefix = jpeg_scanned ++ "\x01\xff", .byte = 0xc4 },
    .{ .from = .done, .from_phase = .header, .prefix = jpeg_fixture[2..], .byte = 0x00, .err = error.MalformedImage },
};

fn firstError(bytes: []const u8, window: usize) ?Error {
    var scanner = Scanner.init(bytes.len, null, .{}) catch |err| return err;
    var at: usize = 0;
    while (at < bytes.len) {
        var allowance = window;
        at += scanner.advance(bytes[at..], &allowance) catch |err| return err;
    }
    return null;
}

test "CM-82 a JPEG scan accepts or refuses each byte as its row says, one byte at a time or all at once" {
    for (jpeg_rows) |row| {
        var buffer: [512]u8 = undefined;
        const soi = "\xff\xd8";
        @memcpy(buffer[0..soi.len], soi);
        @memcpy(buffer[soi.len..][0..row.prefix.len], row.prefix);
        buffer[soi.len + row.prefix.len] = row.byte;
        const image = buffer[0 .. soi.len + row.prefix.len + 1];
        try std.testing.expectEqual(@as(?Error, null), firstError(image[0 .. image.len - 1], 1));
        for ([_]usize{ 1, image.len }) |window| {
            try std.testing.expectEqual(row.err, firstError(image, window));
        }
    }
}

test "CM-82 coverage: every stage and table phase has a row" {
    for (std.meta.tags(Jpeg.Stage)) |stage| {
        var covered = false;
        for (jpeg_rows) |row| covered = covered or row.from == stage;
        try std.testing.expect(covered);
    }
    for (std.meta.tags(Jpeg.TablePhase)) |phase| {
        var covered = false;
        for (jpeg_rows) |row| covered = covered or row.from_phase == phase;
        try std.testing.expect(covered);
    }
}

fn scan(bytes: []const u8, assertion: ?Format, limits: Limits, window: usize) !Metadata {
    var scanner = try Scanner.init(bytes.len, assertion, limits);
    var at: usize = 0;
    while (at < bytes.len) {
        var allowance = window;
        at += try scanner.advance(bytes[at..], &allowance);
    }
    return scanner.finish();
}

test "static image scanners retain dimensions across every byte boundary" {
    for (1..png_fixture.len + 1) |window| {
        const png = try scan(png_fixture, .png, .{}, window);
        try std.testing.expectEqual(Metadata{ .format = .png, .width = 1, .height = 1 }, png);
        const jpeg = try scan(jpeg_fixture, .jpeg, .{}, window);
        try std.testing.expectEqual(Metadata{ .format = .jpeg, .width = 3, .height = 2 }, jpeg);
    }
}

test "static media admission accepts independently decoded baseline and progressive JPEG originals" {
    for ([_][]const u8{ @embedFile("testing/fixtures/input-baseline.jpg"), @embedFile("testing/fixtures/input-progressive.jpg") }) |fixture| {
        for (1..fixture.len + 1) |window| {
            const actual = try scan(fixture, .jpeg, .{}, window);
            try std.testing.expectEqual(Metadata{ .format = .jpeg, .width = 3, .height = 2 }, actual);
        }
        for (0..fixture.len) |end| {
            if (scan(fixture[0..end], .jpeg, .{}, 7)) |_| return error.AcceptedTruncatedImage else |_| {}
        }
    }
}

test "static image scanners reject every incomplete prefix and trailing bytes" {
    for ([_][]const u8{ png_fixture, jpeg_fixture }) |fixture| {
        for (0..fixture.len) |end| {
            if (scan(fixture[0..end], null, .{}, 1)) |_| return error.AcceptedTruncatedImage else |_| {}
        }
        var scanner = try Scanner.init(fixture.len + 1, null, .{});
        var allowance: usize = fixture.len;
        _ = try scanner.advance(fixture, &allowance);
        allowance = 1;
        try std.testing.expectError(error.MalformedImage, scanner.advance("x", &allowance));
    }
}

test "static image scanners enforce asserted format and parameterized resource bounds" {
    try std.testing.expectError(error.ImageMimeMismatch, scan(png_fixture, .jpeg, .{}, 1));
    try std.testing.expectError(error.ImageMimeMismatch, scan(jpeg_fixture, .png, .{}, 1));
    try std.testing.expectError(error.TruncatedImage, scan("GIF89a00", null, .{}, 1));
    for (0..3) |delta| {
        const max_bytes = png_fixture.len - 1 + delta;
        if (delta == 0) try std.testing.expectError(error.ImageResourceLimit, scan(png_fixture, null, .{ .max_bytes = max_bytes }, 1)) else _ = try scan(png_fixture, null, .{ .max_bytes = max_bytes }, 1);
    }
    try std.testing.expectError(error.ImageResourceLimit, scan(jpeg_fixture, null, .{ .max_dimension = 2 }, 1));
    _ = try scan(jpeg_fixture, null, .{ .max_dimension = 3 }, 1);
    _ = try scan(jpeg_fixture, null, .{ .max_dimension = 4 }, 1);
}

test "static PNG framing requires CRC and valid IHDR and forbids animation" {
    var changed: [png_fixture.len]u8 = undefined;
    @memcpy(&changed, png_fixture);
    changed[45] ^= 1;
    try std.testing.expectError(error.MalformedImage, scan(&changed, null, .{}, 1));
    @memcpy(&changed, png_fixture);
    changed[24] = 3;
    try std.testing.expectError(error.MalformedImage, scan(&changed, null, .{}, 1));
    const animated = png_fixture[0..33] ++ "\x00\x00\x00\x08acTL";
    try std.testing.expectError(error.UnsupportedImage, scan(animated, null, .{}, 1));
}

test "static PNG semantic headers reject zero overflow and invalid depths with valid CRCs" {
    const cases = [_]struct { width: u32, height: u32, depth: u8, color: u8, crc: u32 }{
        .{ .width = 0, .height = 1, .depth = 8, .color = 6, .crc = 0xf0d7afb7 },
        .{ .width = 1, .height = 0, .depth = 8, .color = 6, .crc = 0xd449172c },
        .{ .width = 0x80000000, .height = 1, .depth = 8, .color = 6, .crc = 0x50bd8aa0 },
        .{ .width = 1, .height = 1, .depth = 3, .color = 6, .crc = 0x68c5f598 },
        .{ .width = 1, .height = 1, .depth = 8, .color = 5, .crc = 0x0da06b67 },
    };
    for (cases) |case| {
        var bytes: [png_fixture.len]u8 = undefined;
        @memcpy(&bytes, png_fixture);
        std.mem.writeInt(u32, bytes[16..20], case.width, .big);
        std.mem.writeInt(u32, bytes[20..24], case.height, .big);
        bytes[24] = case.depth;
        bytes[25] = case.color;
        std.mem.writeInt(u32, bytes[29..33], case.crc, .big);
        try std.testing.expectError(error.MalformedImage, scan(&bytes, null, .{}, 1));
    }
}

test "static JPEG framing rejects zero dimensions repeated frames and malformed scans" {
    var changed: [jpeg_fixture.len]u8 = undefined;
    @memcpy(&changed, jpeg_fixture);
    const frame = 2 + jpeg_tables.len;
    changed[frame + 6] = 0;
    try std.testing.expectError(error.MalformedImage, scan(&changed, null, .{}, 1));
    @memcpy(&changed, jpeg_fixture);
    changed[frame + 21] = 64;
    try std.testing.expectError(error.MalformedImage, scan(&changed, null, .{}, 1));
    try std.testing.expectError(error.MalformedImage, scan(jpeg_fixture[0 .. frame + 13] ++ jpeg_fixture[frame..], null, .{}, 1));
}

test "static image scanning honors a zero allowance without reading" {
    var scanner = try Scanner.init(png_fixture.len, null, .{});
    var allowance: usize = 0;
    try std.testing.expectEqual(@as(usize, 0), try scanner.advance(png_fixture, &allowance));
    try std.testing.expectEqual(@as(u64, 0), scanner.position);
    try std.testing.expectError(error.TruncatedImage, scanner.finish());
}

test "real JPEG admission rejects missing tables malformed scans and incomplete component coverage" {
    @setEvalBranchQuota(10_000);
    const baseline = @embedFile("testing/fixtures/input-baseline.jpg");
    const table = comptime std.mem.indexOf(u8, baseline, "\xff\xdb").?;
    const frame = comptime std.mem.indexOf(u8, baseline, "\xff\xc0").?;
    const scan_at = comptime std.mem.indexOf(u8, baseline, "\xff\xda").?;
    var bytes: [baseline.len]u8 = undefined;
    @memcpy(&bytes, baseline);
    bytes[table + 4] = 2;
    try std.testing.expectError(error.MalformedImage, scan(&bytes, .jpeg, .{}, 1));
    @memcpy(&bytes, baseline);
    bytes[scan_at + 4] = 0;
    try std.testing.expectError(error.MalformedImage, scan(&bytes, .jpeg, .{}, 1));
    @memcpy(&bytes, baseline);
    bytes[frame + 4] = 7;
    try std.testing.expectError(error.MalformedImage, scan(&bytes, .jpeg, .{}, 1));
    const without_tables = baseline[0..table] ++ baseline[frame..];
    try std.testing.expectError(error.MalformedImage, scan(without_tables, .jpeg, .{}, 1));
}

test "progressive JPEG refinement requires adjacent approximation levels" {
    const original = @embedFile("testing/fixtures/input-progressive.jpg");
    const approximation = 0x23d;
    try std.testing.expectEqual(@as(u8, 0x10), original[approximation]);
    var malformed = original.*;
    malformed[approximation] = 0x11;
    try std.testing.expectError(error.MalformedImage, scan(&malformed, .jpeg, .{}, 1));
    for (1..14) |high| {
        for (0..14) |low| {
            if (low == high - 1) continue;
            malformed[approximation] = @as(u8, @intCast(high)) << 4 | @as(u8, @intCast(low));
            try std.testing.expectError(error.MalformedImage, scan(&malformed, .jpeg, .{}, 1));
        }
    }
}

// OpenAI image input guide: https://developers.openai.com/api/docs/guides/images-vision
// The guide leaves integer rounding of the initial dimension cap unspecified.
pub const ImageEstimate = union(enum) { tokens: u64, impossible, unknown };

pub fn astraAuto(width: u32, height: u32) ImageEstimate {
    if (width == 0 or height == 0) return .unknown;
    const longest: u64 = @max(width, height);
    if (longest <= 65535) return patchEstimate(width, height);
    const w = @as(u64, width) * 65535;
    const h = @as(u64, height) * 65535;
    const low = patchEstimate(@max(1, w / longest), @max(1, h / longest));
    const high = patchEstimate((w + longest - 1) / longest, (h + longest - 1) / longest);
    return if (std.meta.activeTag(low) == .impossible and std.meta.activeTag(high) == .impossible) .impossible else if (low == .tokens and high == .tokens and low.tokens == high.tokens) low else .unknown;
}

fn patchEstimate(width: u64, height: u64) ImageEstimate {
    const patches = ((width + 31) / 32) * ((height + 31) / 32);
    if (patches > 30000) return .impossible;
    return .{ .tokens = (patches * 6 + 4) / 5 };
}

pub fn gpt41Auto(width: u32, height: u32) ImageEstimate {
    if (width == 0 or height == 0) return .unknown;
    const longest: u64 = @max(width, height);
    if (longest <= 2048) return .{ .tokens = tileTokens(width, height) };
    const w: u64 = @as(u64, width) * 2048;
    const h: u64 = @as(u64, height) * 2048;
    const low = tileTokens(@max(1, w / longest), @max(1, h / longest));
    const high_w = (w + longest - 1) / longest;
    const high_h = (h + longest - 1) / longest;
    const low_w = @max(1, w / longest);
    const low_h = @max(1, h / longest);
    return if (low == tileTokens(high_w, high_h) and low == tileTokens(low_w, high_h) and low == tileTokens(high_w, low_h)) .{ .tokens = low } else .unknown;
}

fn tileTokens(width: u64, height: u64) u64 {
    var w = width;
    var h = height;
    const shortest = @min(w, h);
    if (shortest > 768) {
        w = @max(1, w * 768 / shortest);
        h = @max(1, h * 768 / shortest);
    }
    return 85 + 170 * ((w + 511) / 512) * ((h + 511) / 512);
}

test "auto image estimates use model sizing and patch refusal" {
    try std.testing.expectEqual(ImageEstimate{ .tokens = 1229 }, astraAuto(1024, 1024));
    try std.testing.expectEqual(ImageEstimate.impossible, astraAuto(65535, 65535));
    try std.testing.expectEqual(ImageEstimate{ .tokens = 2458 }, astraAuto(65536, 1));
    try std.testing.expectEqual(ImageEstimate{ .tokens = 765 }, gpt41Auto(1024, 1024));
    try std.testing.expectEqual(ImageEstimate{ .tokens = 255 }, gpt41Auto(1, 1));
}

pub fn fixtureBase64(comptime bytes: []const u8) *const [std.base64.standard.Encoder.calcSize(bytes.len)]u8 {
    return comptime blk: {
        var text: [std.base64.standard.Encoder.calcSize(bytes.len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&text, bytes);
        const final = text;
        break :blk &final;
    };
}

pub const webp_fixture = @embedFile("testing/fixtures/input-vp8.webp");
const lossless_webp = @embedFile("testing/fixtures/input-vp8l.webp");
const extended_webp = @embedFile("testing/fixtures/input-vp8x.webp");
pub const animated_webp = @embedFile("testing/fixtures/input-animated.webp");
const gif_screen = "\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff";
const gif_frame = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00";
pub const gif_fixture = "GIF87a" ++ gif_screen ++ gif_frame ++ ";";
const gif_control = "\x21\xf9\x04\x01\x05\x00\x00\x00";
const gif89 = "GIF89a" ++ gif_screen ++ gif_control ++ gif_frame;
pub const animated_gif = gif89 ++ gif_control ++ gif_frame ++ ";";

test "still image formats count image and plain text graphics but skip GIF comments" {
    const text = "\x21\x01\x0c\x00\x00\x00\x00\x01\x00\x01\x00\x01\x01\x01\x00\x01X\x00";
    const comment = "\x21\xfe\x03\x2c\x3b\x21\x00";
    const header = "GIF89a" ++ gif_screen ++ gif_control;
    inline for (.{ gif_frame, text }) |first| {
        _ = try scan(header ++ first ++ comment ++ ";", null, .{}, 1);
        inline for (.{ gif_frame, text }) |second| {
            try std.testing.expectError(error.AnimatedImage, scan(header ++ first ++ gif_control ++ second ++ ";", null, .{}, 1));
        }
    }
}

test "still image formats retain dimensions, MIME and framing across input windows" {
    const ignored_anim = "RIFF\x6c\x00\x00\x00" ++ extended_webp[8..30] ++ animated_webp[30..44] ++ extended_webp[30..];
    const Row = struct { bytes: []const u8, mime: []const u8, width: u32, height: u32 };
    for ([_]Row{
        .{ .bytes = png_fixture, .mime = "image/png", .width = 1, .height = 1 },
        .{ .bytes = jpeg_fixture, .mime = "image/jpeg", .width = 3, .height = 2 },
        .{ .bytes = gif_fixture, .mime = "image/gif", .width = 1, .height = 1 },
        .{ .bytes = gif89 ++ ";", .mime = "image/gif", .width = 1, .height = 1 },
        .{ .bytes = webp_fixture, .mime = "image/webp", .width = 3, .height = 2 },
        .{ .bytes = lossless_webp, .mime = "image/webp", .width = 3, .height = 2 },
        .{ .bytes = ignored_anim, .mime = "image/webp", .width = 3, .height = 2 },
        .{ .bytes = extended_webp, .mime = "image/webp", .width = 3, .height = 2 },
    }) |row| {
        for (1..row.bytes.len + 1) |window| {
            const actual = try scan(row.bytes, null, .{}, window);
            try std.testing.expectEqualStrings(row.mime, actual.format.mime());
            try std.testing.expectEqual(row.width, actual.width);
            try std.testing.expectEqual(row.height, actual.height);
        }
    }
}

test "still image formats reject animations, false headers and incomplete containers" {
    const Row = struct { bytes: []const u8, err: anyerror = error.MalformedImage };
    for ([_]Row{
        .{ .bytes = animated_gif, .err = error.AnimatedImage },
        .{ .bytes = animated_webp, .err = error.AnimatedImage },
        .{ .bytes = animated_webp[0..20] ++ "\x00" ++ animated_webp[21..] },
        .{ .bytes = "GIF88a" ++ gif_screen ++ gif_frame ++ ";", .err = error.UnsupportedImage },
        .{ .bytes = gif_fixture[0..6] ++ "\x00" ++ gif_fixture[7..] },
        .{ .bytes = gif_fixture[0..20] ++ "\x01" ++ gif_fixture[21..] },
        .{ .bytes = gif_fixture[0..24] ++ "\x00" ++ gif_fixture[25..] },
        .{ .bytes = "GIF89a" ++ gif_screen ++ ";" },
        .{ .bytes = gif_fixture ++ "x" },
        .{ .bytes = webp_fixture[0..8] ++ "WAVE" ++ webp_fixture[12..], .err = error.UnsupportedImage },
        .{ .bytes = webp_fixture[0..4] ++ "\x08" ++ webp_fixture[5..] },
        .{ .bytes = webp_fixture[0..16] ++ "\xff\xff\xff\xff" ++ webp_fixture[20..] },
        .{ .bytes = webp_fixture[0..23] ++ "\x00" ++ webp_fixture[24..] },
        .{ .bytes = webp_fixture[0..26] ++ "\x00" ++ webp_fixture[27..] },
        .{ .bytes = lossless_webp[0..20] ++ "\x00" ++ lossless_webp[21..] },
        .{ .bytes = lossless_webp[0..24] ++ "\x20" ++ lossless_webp[25..] },
        .{ .bytes = extended_webp[0..24] ++ "\x03" ++ extended_webp[25..] },
        .{ .bytes = extended_webp[0..4] ++ "\x16" ++ extended_webp[5..30] },
    }) |row| try std.testing.expectError(row.err, scan(row.bytes, null, .{}, 1));
    for ([_][]const u8{ gif_fixture, gif89 ++ ";", webp_fixture, lossless_webp, extended_webp }) |bytes| {
        for (0..bytes.len) |end| {
            if (scan(bytes[0..end], null, .{}, 1)) |_| return error.AcceptedTruncatedImage else |_| {}
        }
        try std.testing.expectError(error.ImageMimeMismatch, scan(bytes, .png, .{}, 1));
        const actual = try scan(bytes, null, .{ .max_bytes = bytes.len }, 1);
        _ = try scan(bytes, actual.format, .{ .max_dimension = actual.width }, 1);
        try std.testing.expectError(error.ImageResourceLimit, scan(bytes, null, .{ .max_dimension = actual.width - 1 }, 1));
        try std.testing.expectError(error.ImageResourceLimit, scan(bytes, null, .{ .max_bytes = bytes.len - 1 }, 1));
    }
}

test "still image formats keep canonical wire MIME and accept case-insensitive assertions" {
    const rows = [_]struct { format: Format, mime: []const u8, mixed: []const u8 }{
        .{ .format = .png, .mime = "image/png", .mixed = "IMAGE/PNG" },
        .{ .format = .jpeg, .mime = "image/jpeg", .mixed = "image/JPEG" },
        .{ .format = .gif, .mime = "image/gif", .mixed = "Image/gIf" },
        .{ .format = .webp, .mime = "image/webp", .mixed = "iMaGe/WeBP" },
    };
    try std.testing.expectEqual(Format.all.len, rows.len);
    try std.testing.expectEqual(Format.all.len, std.enums.EnumSet(Format).initMany(&Format.original_before_preview).count());
    for (rows) |row| {
        try std.testing.expectEqualStrings(row.mime, row.format.mime());
        try std.testing.expectEqual(row.format, Format.fromMime(row.mime));
        try std.testing.expectEqual(row.format, Format.fromMime(row.mixed));
        try std.testing.expectEqual(row.format, Format.fromApiMime(row.mime));
        try std.testing.expectEqual(null, Format.fromApiMime(row.mixed));
    }
    for ([_][]const u8{ "image/jpg", "image/pngx", "image/", "text/gif", "image/bmp" }) |mime| {
        try std.testing.expectEqual(null, Format.fromMime(mime));
    }
}
