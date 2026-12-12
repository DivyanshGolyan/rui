pub const Colour = enum {
    strong,
    ink,
    normal,
    quiet,
    mark,
    rule,
    attention,
    failure,
    on_band,
};

pub const Background = enum { ground, bar, input_surface, user_message, selection, hover, band, well };

pub const Style = struct {
    colour: Colour = .normal,
    background: Background = .ground,
    session_title: bool = false,
    dim: bool = false,
    bold: bool = false,
    reverse: bool = false,
    underline: bool = false,
};

pub const Segment = struct {
    text: []const u8,
    style: Style,
};
