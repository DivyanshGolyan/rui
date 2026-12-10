pub const max_bytes = 96;

pub const max_report_part_bytes = 256;
pub const max_report_bytes = 2 * max_report_part_bytes + ": ".len + 2 * @import("first_line.zig").ellipsis.len;
