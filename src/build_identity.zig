const std = @import("std");
const options = @import("transport_options");

extern const rui_build_version: [80]u8;
extern const rui_version_line: [160]u8;
extern const rui_user_agent: [80]u8;

pub fn version() []const u8 {
    if (options.linked_identity) return std.mem.sliceTo(&rui_build_version, 0);
    return options.version;
}

pub fn versionLine() []const u8 {
    if (options.linked_identity) return std.mem.sliceTo(&rui_version_line, 0);
    return "rui " ++ options.version ++ " (" ++ options.revision ++ ")\n";
}

pub fn userAgent() []const u8 {
    if (options.linked_identity) return std.mem.sliceTo(&rui_user_agent, 0);
    return "rui/" ++ options.revision;
}
