const std = @import("std");
const protocol = @import("protocol.zig");
const search = @import("session_search.zig");
const H = protocol.Hole;

pub const highlight_shape = .{ "{\"offset\":\"", H.decimal, "\",\"length\":\"", H.decimal, "\"}" };
pub const witness_head = .{ "{\"field\":\"", H{ .tag = search.Field }, "\",\"part\":", H.optional_id, ",\"byte_offset\":\"", H.decimal, "\",\"snippet\":", H{ .string = search.max_snippet_bytes }, ",\"highlights\":[" };
pub const hit_head = .{ "{\"session\":", H{ .string = protocol.session_id_bytes }, ",\"position\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\",\"kind\":\"", H{ .tag = search.Kind }, "\",\"session_label\":", H{ .optional_string = protocol.max_label_bytes }, ",\"archived\":", H.boolean, ",\"snippet\":", H{ .string = search.max_snippet_bytes }, ",\"highlights\":[" };
pub const page_head = .{ "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_search\",\"status\":\"", H{ .tag = @FieldType(search.Page, "status") }, "\",\"hits\":[" };
pub const page_tail = .{ "],\"next\":", H{ .optional_string = search.max_cursor_bytes }, ",\"catching_up\":", H.boolean, "}" };
const highlight_bytes = protocol.jsonListBytes(search.max_highlights, protocol.shapeBytes(highlight_shape));
const witness_bytes = protocol.shapeBytes(witness_head) + highlight_bytes + 2;
const hit_bytes = protocol.shapeBytes(hit_head) + highlight_bytes + 17 + protocol.jsonListBytes(search.max_terms, witness_bytes);
pub const max_bytes = protocol.shapeBytes(page_head) + protocol.jsonListBytes(search.max_hits, hit_bytes) + protocol.shapeBytes(page_tail);

fn writeHighlights(out: *std.Io.Writer, highlights: *const search.Highlights) !void {
    for (highlights.slice(), 0..) |highlight, i| {
        if (i != 0) try out.writeByte(',');
        try protocol.writeShape(out, highlight_shape, .{ @as(u64, highlight.offset), @as(u64, highlight.length) });
    }
}

pub fn writePage(out: *std.Io.Writer, page: *const search.Page) !void {
    try protocol.writeShape(out, page_head, .{page.status});
    for (page.hits[0..page.count], 0..) |*hit, i| {
        if (i != 0) try out.writeByte(',');
        const first = &hit.witnesses[0];
        try protocol.writeShape(out, hit_head, .{ hit.session.slice(), hit.position, hit.ordinal, hit.kind, if (hit.session_label) |*label| label.slice() else null, hit.archived, first.snippet.slice() });
        try writeHighlights(out, &first.highlights);
        try out.writeAll("],\"witnesses\":[");
        for (hit.witnesses[0..hit.witness_count], 0..) |*witness, j| {
            if (j != 0) try out.writeByte(',');
            try protocol.writeShape(out, witness_head, .{ witness.field, if (witness.part) |part| @as(?u64, part) else null, witness.byte_offset, witness.snippet.slice() });
            try writeHighlights(out, &witness.highlights);
            try out.writeAll("]}");
        }
        try out.writeAll("]}");
    }
    try protocol.writeShape(out, page_tail, .{ if (page.next) |*next| next.slice() else null, page.catching_up });
}

pub fn render(out: protocol.JsonOut, page: *const search.Page) error{BufferTooLarge}!void {
    writePage(out.writer, page) catch return error.BufferTooLarge;
}
