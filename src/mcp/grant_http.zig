const http = @import("http");
const grant = @import("../oauth/grant.zig");

pub fn formFields(form: grant.Form, buffer: *[2]http.Field) []const http.Field {
    buffer[0] = .{ .name = "content-type", .value = grant.content_type };
    const value = form.authorization orelse return buffer[0..1];
    buffer[1] = .{ .name = "authorization", .value = value };
    return buffer[0..2];
}
