const Row = @import("settings_page.zig").Row;

pub const Requests = struct {
    saving: ?Row = null,
    connection_edit: bool = false,
    check_ticket: u64 = 0,
    check: ?u64 = null,
    detail_ticket: u64 = 0,
    detail: ?u64 = null,
    close_editor: bool = false,
};
