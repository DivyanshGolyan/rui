//! What the Settings dialog has asked of the Host and not yet heard back: a row's save, a
//! connection save, test or read, each named by a ticket so a late answer is told apart. Also the
//! connection form's request to close, carried out once the form's own event has returned. These
//! are effects in flight, kept beside the widget; the person's choices live in the cores.
const Row = @import("settings_page.zig").Row;

pub const Requests = struct {
    /// The row whose save is in flight.
    saving: ?Row = null,
    /// A connection add, edit or removal is being saved.
    connection_edit: bool = false,
    check_ticket: u64 = 0,
    /// The ticket of the connection test in flight.
    check: ?u64 = null,
    detail_ticket: u64 = 0,
    /// The ticket of the saved-connection read in flight.
    detail: ?u64 = null,
    /// The form asked to close from inside its own event; the dialog closes it afterwards.
    close_editor: bool = false,
};
