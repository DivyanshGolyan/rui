import codecs
import collections
import ctypes
import itertools
import os
import pathlib
import re
import unicodedata
import weakref


HORIZONTAL_RULE = "─"
VERTICAL_DIVIDER = "│"
# Rules and dividers drawn before the solid glyphs; old recipes and frames still carry them.
LEGACY_HORIZONTAL_RULE = "┄"
# The composer is a closed line box: its top rule starts with ╭ and ends in ╮, its bottom rule starts with ╰ and ends in ╯,
# its rows are closed by │ on both sides with text from two cells in, and its footer sits on the bottom rule.
BOX_TOP_LEFT = "╭"
BOX_TOP_RIGHT = "╮"
BOX_BOTTOM_LEFT = "╰"
BOX_BOTTOM_RIGHT = "╯"
LEGACY_VERTICAL_DIVIDER = "┆"
RULE_GLYPHS = (HORIZONTAL_RULE, LEGACY_HORIZONTAL_RULE, "-")
DIVIDER_GLYPHS = (VERTICAL_DIVIDER, LEGACY_VERTICAL_DIVIDER, "|")
RULE_PATTERN = "[" + re.escape("".join(RULE_GLYPHS)) + "]"
DIVIDER_PATTERN = "[" + re.escape("".join(DIVIDER_GLYPHS)) + "]"

PANE_COLUMN = 40
JUNCTION_GLYPHS = ("┼", "┤", "+")
# The sidebar is a closed card: every row starts with its left side or corner in column 0 and ends with its right side or
# corner in the column before PANE_COLUMN, which is page ground between the card and the chat.
LIST_TABS = "Chats  Archived"
CARD_LEFT_GLYPHS = ("│", "╭", "╰", "|", "+")
CARD_RIGHT_GLYPHS = ("│", "╮", "╯", "|", "+")
# The overview tab row's New button icon on a Unicode terminal, read from its one owner so a relabel moves the tests too.
NEW_ICON = re.search(r'^pub const new_icon = "([^"]+)";$',
                     (pathlib.Path(__file__).resolve().parents[2] / "src/overview_view.zig").read_text(encoding="utf-8"),
                     re.MULTILINE).group(1)


def split_pane_row(row, column=None):
    if column is None and row.startswith((" ›", " >")):
        return "", "", row
    card = _split_card_row(row)
    if card is not None:
        return card
    at = PANE_COLUMN if column is None else column
    offset = 0
    for index, char in enumerate(row):
        if offset == at:
            left = row[:index]
            joins_rule = len(left) >= 2 and set(left) <= set(RULE_GLYPHS)
            if char in DIVIDER_GLYPHS or (char in JUNCTION_GLYPHS and (column is not None or joins_rule)):
                return left, char, row[index + 1:]
            break
        offset += 0 if unicodedata.combining(char) else 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
        if offset > at:
            break
    return "", "", row


def _split_card_row(row):
    """A row beside the sidebar card: (the card's row without its right edge, that edge and the ground after it, the chat
    pane's row), or None when the row is not a card row."""
    if not row.startswith(CARD_LEFT_GLYPHS):
        return None
    offset = 0
    for index, char in enumerate(row):
        if offset == PANE_COLUMN - 1:
            # The ground after the edge tells the card from a box that merely starts in column 0 and is 40 cells wide.
            if char in CARD_RIGHT_GLYPHS and row[index + 1:index + 2] == " ":
                return row[:index], row[index:index + 2], row[index + 2:]
            return None
        offset += 0 if unicodedata.combining(char) else 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
        if offset > PANE_COLUMN - 1:
            return None
    return None


def card_inside(line):
    """A full-width list row with the card's sides taken off and trailing ground trimmed; other lines unchanged."""
    if line.startswith(CARD_LEFT_GLYPHS) and line.rstrip().endswith(CARD_RIGHT_GLYPHS):
        return line.rstrip()[1:-1].rstrip()
    return line


def pane_content(row):
    return split_pane_row(row)[2]


def composer_line(screen, y):
    lines = screen.split("\n")
    return pane_content(lines[y]) if y < len(lines) else ""


def cell_width(text):
    return sum(0 if unicodedata.combining(char) else 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
               for char in text)


BOX_TOP_CORNERS = (BOX_TOP_RIGHT, "+")
BOX_BOTTOM_CORNERS = (BOX_BOTTOM_RIGHT, "+")
BOX_TOP_LEFT_CORNERS = (BOX_TOP_LEFT, "+")
BOX_BOTTOM_LEFT_CORNERS = (BOX_BOTTOM_LEFT, "+")
BOX_SIDES = (VERTICAL_DIVIDER, "|")
# Text starts this many cells in from the box's left edge: the side line and one cell of ground.
BOX_TEXT_INSET = 2
LEGACY_PROMPTS = ("›", ">")
PLACEHOLDER = "What shall we work on?"


class ComposerBox(collections.namedtuple("ComposerBox", "top bottom column rows boxed")):
    """The composer as drawn: `top` and `bottom` are its rule rows, `column` the screen column where typing starts (two
    cells in from the box's left edge, after the │ and one cell of ground), and `rows` each row between the rules read
    from that column with both sides dropped. `boxed` is False for plain rules: a permission card in the box's place,
    or a build from before the box."""
    __slots__ = ()

    def row(self, y):
        """The text on screen row `y` inside the box, or None when `y` is not between its rules."""
        return self.rows[y - self.top - 1] if self.top < y < self.bottom else None


def box_rule(pane, corners=BOX_TOP_CORNERS + BOX_BOTTOM_CORNERS):
    """A rule row of the composer box: it closes in ─ and a corner. A name sits inline on the top rule and the footer
    on the bottom one, which a panel's footer may start at the box's edge."""
    body = pane.strip(" ")
    return len(body) >= 2 and body[-2] in RULE_GLYPHS and body[-1] in corners


def _uniform_rule(pane):
    pane = pane.strip()
    return bool(pane) and len(set(pane)) == 1 and pane[0] in RULE_GLYPHS


def composer_box(screen):
    """The composer, found by its closed line box: a top rule starting with ╭ and closing in ╮ (+ in ASCII), rows closed
    by │ (|) on both edges, and a bottom rule starting with ╰ and closing in ╯ (+) that carries the footer. The lowest such
    box on screen is the composer; the session list's card, whose top edge carries the tabs, is not. A box open on the left (a build before the box closed) is read from its left edge. Without the corners (a permission card, or a build before the box) the last two
    uniform rule rows bound it."""
    lines = screen.split("\n")
    for bottom in range(len(lines) - 1, 0, -1):
        sidebar, divider, pane = split_pane_row(lines[bottom])
        pane = pane.rstrip()
        if not box_rule(pane, BOX_BOTTOM_CORNERS):
            continue
        split, right, rows = cell_width(sidebar) if divider else None, cell_width(pane), []
        for y in range(bottom - 1, -1, -1):
            _, found, text = split_pane_row(lines[y], split) if split is not None else ("", "", lines[y])
            text = text.rstrip()
            if (split is not None and not found) or cell_width(text) != right:
                break
            if box_rule(text, BOX_TOP_CORNERS):
                if LIST_TABS in text:
                    # The session list's card is drawn with the same box and carries its tabs on the top edge.
                    break
                # The box's left edge is the column of ╭ on the top rule and ╰ on the bottom one; every row between
                # draws │ there too. A name or footer padded with spaces never shifts it: the leading spaces are the edge.
                edge = len(text) - len(text.lstrip(" "))
                corners = text[edge:edge + 1] in BOX_TOP_LEFT_CORNERS and pane[edge:edge + 1] in BOX_BOTTOM_LEFT_CORNERS
                if corners and all(row[edge:edge + 1] in BOX_SIDES for row in rows):
                    return ComposerBox(y, bottom, cell_width(sidebar) + len(divider) + edge + BOX_TEXT_INSET,
                                       tuple(row[edge + BOX_TEXT_INSET:-1].rstrip() for row in reversed(rows)), True)
                if not corners:
                    # The open-left box (the before side of a frame comparison): text starts at the left edge, where one
                    # of the two rules starts unless a name or footer padded with a space starts there instead.
                    edge = min(len(rule) - len(rule.lstrip(" ")) for rule in (text, pane))
                    if all(not row[:edge].strip() for row in rows):
                        return ComposerBox(y, bottom, cell_width(sidebar) + len(divider) + edge,
                                           tuple(row[edge:-1].rstrip() for row in reversed(rows)), True)
                break
            if text[-1] not in BOX_SIDES:
                break
            rows.append(text)
    rules = [index for index in range(len(lines)) if _uniform_rule(composer_line(screen, index))]
    if len(rules) < 2:
        return None
    top, bottom = rules[-2:]
    sidebar, divider, _ = split_pane_row(lines[top])
    return ComposerBox(top, bottom, cell_width(sidebar) + len(divider),
                       tuple(_legacy_row(composer_line(screen, index)) for index in range(top + 1, bottom)), False)


def _legacy_row(pane):
    # Builds before the open box (the before side of a frame comparison) led the draft with a › prompt (> in ASCII).
    text = pane.strip()
    return "" if text in LEGACY_PROMPTS else text.removeprefix("› ").removeprefix("> ")


def composer_drawing(width, rows=("",), footer="", right=""):
    """The composer box `width` cells wide as Rui draws it, with `rows` between its rules and the footer's `footer` and
    `right` ends on the bottom rule: the frame an oracle's own test feeds it. Each row is │, one cell of ground, the text
    from two cells in, ground, and │."""
    lead = HORIZONTAL_RULE * 1 + (f" {footer} " if footer else "")
    tail = f" {right} {HORIZONTAL_RULE}" if right else ""
    inner = width - 2 * BOX_TEXT_INSET
    return [BOX_TOP_LEFT + HORIZONTAL_RULE * (width - 2) + BOX_TOP_RIGHT,
            *(VERTICAL_DIVIDER + " " + row + " " * (inner - cell_width(row)) + " " + VERTICAL_DIVIDER for row in rows),
            BOX_BOTTOM_LEFT + lead + HORIZONTAL_RULE * (width - 2 - cell_width(lead) - cell_width(tail)) + tail + BOX_BOTTOM_RIGHT]


def composer_shown(screen):
    """The open composer box is on screen: a chat, or the overview's launch chat, takes typing."""
    box = composer_box(screen)
    return box is not None and box.boxed


def composer_bounds(screen):
    """Rows of the composer's top and bottom rules, or None when no composer is on screen."""
    box = composer_box(screen)
    return None if box is None else (box.top, box.bottom)


def composer_text(screen):
    """The composer's rows between its rules as a reader sees them, or None when no composer is on screen."""
    box = composer_box(screen)
    return None if box is None else "\n".join(box.rows)


def composer_ready(screen, x, y):
    """The chat takes typing: the composer is drawn, not opening, and the cursor is on one of its rows."""
    box = composer_box(screen)
    return "Opening…" not in screen and box is not None and box.row(y) is not None and x >= box.column


def composer_empty(screen, y):
    """The composer row `y` shows no draft: blank, or the placeholder."""
    box = composer_box(screen)
    return box is not None and box.row(y) in ("", PLACEHOLDER)


def chat_footer_row(screen):
    bounds = composer_bounds(screen)
    assert bounds is not None, ("composer rules", screen)
    # The footer sits on the box's bottom rule. Below a plain rule, or a bare box bottom (the draft inside a permission
    # card), the footer keeps its own row.
    line = composer_line(screen, bounds[1]).strip()
    inline = line.endswith(BOX_BOTTOM_CORNERS) and line.strip("".join(RULE_GLYPHS + BOX_BOTTOM_CORNERS + BOX_BOTTOM_LEFT_CORNERS) + " ")
    return bounds[1] if inline else bounds[1] + 1


def footer_text(screen):
    """The composer's inline footer as a reader sees it: the lead rule, the ╰ at its left edge and the closing ─╯ dropped,
    rule gaps as spaces. In ASCII a gap is a run of - between spaces, so a - inside a model name stays."""
    inline = composer_line(screen, chat_footer_row(screen)).rstrip()
    inline = inline[:-1] if inline.endswith(BOX_BOTTOM_CORNERS) else inline
    inline = re.sub(HORIZONTAL_RULE + "+|(?<= )-+(?= )", lambda match: " " * len(match.group()),
                    inline.strip(" -" + HORIZONTAL_RULE + "".join(BOX_BOTTOM_LEFT_CORNERS)))
    return inline


LIMIT = 1024 * 1024
RESIZE_RESET = b"\x1b[H\x1b[m\x1b[J\x1b[?25l"
BOUNDARY = re.compile(rb"\x1b\[\?2026([hl])|" + re.escape(RESIZE_RESET))
MARKS = (b"\x1b[?2026h", b"\x1b[?2026l", RESIZE_RESET)
ALTERNATE = re.compile(r"(\x1b\[\?1049[hl])")
PLAIN_CONTROL = re.compile(r"\x1b\[[0-9;?$]*[A-Za-z~]|\x1b[()][A-Z0-9]|\r(?!\n)")
PLAIN_UNFINISHED = re.compile(r"\x1b(?:\[[0-9;?$]*|[()])?")
RESTORE = b"\x1b[?2026l\x1b[0m\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[?1049l"

Cell = collections.namedtuple(
    "Cell", "data fg bold reverse bg italic faint underline strike invisible blink overline fg_rgb underline_rgb",
    defaults=(False, None, False, False, 0, False, False, False, False, None, None))
Cursor = collections.namedtuple("Cursor", "x y")
Screen = collections.namedtuple("Screen", "columns lines cursor display")

BACKGROUND = (0x28, 0x2c, 0x34)


Placement = collections.namedtuple("Placement", "x y columns rows png")
# The cell size in pixels the capture's terminal has; a pty that reports pixels to Rui must report this one.
CELL_PIXELS = (8, 16)
GRAPHICS_START = b"\x1b_G"


class Frame(collections.namedtuple("Frame", "columns lines cursor visible cells background foreground cursor_color images",
                                   defaults=((),))):
    __slots__ = ()

    @property
    def text(self):
        return "\n".join("".join(cell.data for cell in row).rstrip() for row in self.cells)

    def colors(self, cell):
        fg, bg = cell.fg_rgb or self.foreground, cell.bg or self.background
        return (bg, fg) if cell.reverse else (fg, bg)


def names_chat(title, label):
    return title == f"{label} · rui" or title.startswith(f"{label} · rui · ")


def chat_footer_shown(frame):
    """A chat's composer is on screen with its footer on the bottom rule."""
    return composer_bounds(frame) is not None and footer_text(frame) != ""


def overview_selected(capture, label):
    """Whether the overview's selection is on `label`. A row's selection is the tint alone (never bold), so the
    label's first cell must be painted unlike the gap after the Chats tab; a control on the tab row (a tab or the
    `✚` New button) shows the keyboard cursor as an underline instead. A label on the tab row is read there; any
    other label is its first drawn match."""
    for row, cells in zip(capture.completed.splitlines(), capture.completed_cells):
        start = row.find("Chats")
        if start < 0 or "Archived" not in row:
            continue
        ground = cells[start + len("Chats")]
        assert ground.data == " ", "overview tab gap was not rendered"
        at = row.rfind(label)
        cell = cells[at] if at >= 0 else capture.style(label)
        return cell is not None and ((cell.bg, cell.reverse) != (ground.bg, ground.reverse) or cell.underline != 0)
    return False


def shown(text, screen):
    pattern = "(?:\n *)?".join("(?: |\n *)" if c == " " else re.escape(c) for c in text)
    return re.search(pattern, screen) is not None


Handle = ctypes.c_void_p
WRITE_PTY = ctypes.CFUNCTYPE(None, Handle, Handle, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t)
COLOR_SCHEME = ctypes.CFUNCTYPE(ctypes.c_bool, Handle, Handle, ctypes.POINTER(ctypes.c_int))
OPT_USERDATA, OPT_WRITE_PTY, OPT_COLOR_SCHEME, OPT_COLOR_FOREGROUND, OPT_COLOR_BACKGROUND = 1, 2, 8, 12, 13
DATA_CURSOR_X, DATA_CURSOR_Y, DATA_TITLE = 3, 4, 12
STATE_DIRTY, STATE_ROW_ITERATOR = 3, 4
ROW_DIRTY, ROW_CELLS = 1, 3
CELL_RAW, CELL_STYLE, CELL_GRAPHEMES_UTF8 = 1, 2, 9
CELL_WIDE, WIDE_SPACER_TAIL = 3, 2
COLOR_PALETTE, COLOR_RGB = 1, 2
STYLE_BOLD, STYLE_INVERSE = 1, 1 << 4
OUT_OF_SPACE = -3


class String(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("len", ctypes.c_size_t)]


class Rgb(ctypes.Structure):
    _fields_ = [("r", ctypes.c_uint8), ("g", ctypes.c_uint8), ("b", ctypes.c_uint8)]


class MousePosition(ctypes.Structure):
    _fields_ = [("x", ctypes.c_float), ("y", ctypes.c_float)]


class MouseSize(ctypes.Structure):
    _fields_ = [("size", ctypes.c_size_t)] + [(name, ctypes.c_uint32) for name in
                ("width", "height", "cell_width", "cell_height", "top", "bottom", "right", "left")]


class StyleColor(ctypes.Structure):
    _fields_ = [("tag", ctypes.c_uint8), ("value", ctypes.c_uint8 * 3)]


class Style(ctypes.Structure):
    _fields_ = [("fg", StyleColor), ("bg", StyleColor), ("underline", StyleColor),
                ("flags", ctypes.c_uint16), ("reserved", ctypes.c_uint16)]


class Buffer(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("cap", ctypes.c_size_t), ("len", ctypes.c_size_t)]


_library = None


def library():
    global _library
    if _library is None:
        path = os.environ.get("RUI_TEST_GHOSTTY_VT")
        assert path, "RUI_TEST_GHOSTTY_VT names no libghostty-vt; run the fixture through its zig build step"
        lib = ctypes.CDLL(path)
        for name, arguments, result in (
                ("ghostty_terminal_new", [Handle, ctypes.POINTER(Handle), ctypes.c_uint16, ctypes.c_uint16], ctypes.c_int),
                ("ghostty_terminal_free", [Handle], None),
                ("ghostty_terminal_set", [Handle, ctypes.c_int, ctypes.c_void_p], ctypes.c_int),
                ("ghostty_terminal_get", [Handle, ctypes.c_int, ctypes.c_void_p], ctypes.c_int),
                ("ghostty_terminal_vt_write", [Handle, ctypes.c_char_p, ctypes.c_size_t], None),
                ("ghostty_terminal_resize", [Handle, ctypes.c_uint16, ctypes.c_uint16, ctypes.c_uint32, ctypes.c_uint32], ctypes.c_int),
                ("ghostty_render_state_new", [Handle, ctypes.POINTER(Handle)], ctypes.c_int),
                ("ghostty_render_state_free", [Handle], None),
                ("ghostty_render_state_update", [Handle, Handle], ctypes.c_int),
                ("ghostty_render_state_get", [Handle, ctypes.c_int, ctypes.c_void_p], ctypes.c_int),
                ("ghostty_render_state_clean", [Handle], ctypes.c_int),
                ("ghostty_render_state_row_iterator_new", [Handle, ctypes.POINTER(Handle)], ctypes.c_int),
                ("ghostty_render_state_row_iterator_free", [Handle], None),
                ("ghostty_render_state_row_iterator_next", [Handle], ctypes.c_bool),
                ("ghostty_render_state_row_get", [Handle, ctypes.c_int, ctypes.c_void_p], ctypes.c_int),
                ("ghostty_render_state_row_cells_new", [Handle, ctypes.POINTER(Handle)], ctypes.c_int),
                ("ghostty_render_state_row_cells_free", [Handle], None),
                ("ghostty_render_state_row_cells_next", [Handle], ctypes.c_bool),
                ("ghostty_render_state_row_cells_get", [Handle, ctypes.c_int, ctypes.c_void_p], ctypes.c_int),
                ("ghostty_cell_get", [ctypes.c_uint64, ctypes.c_int, ctypes.c_void_p], ctypes.c_int),
                ("ghostty_mouse_encoder_new", [Handle, ctypes.POINTER(Handle)], ctypes.c_int),
                ("ghostty_mouse_encoder_free", [Handle], None),
                ("ghostty_mouse_encoder_set", [Handle, ctypes.c_int, Handle], ctypes.c_int),
                ("ghostty_mouse_encoder_set_from_terminal", [Handle, Handle], ctypes.c_int),
                ("ghostty_mouse_encoder_encode", [Handle, Handle, Handle, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)], ctypes.c_int),
                ("ghostty_mouse_event_new", [Handle, ctypes.POINTER(Handle)], ctypes.c_int),
                ("ghostty_mouse_event_free", [Handle], None),
                ("ghostty_mouse_event_set_action", [Handle, ctypes.c_int], ctypes.c_int),
                ("ghostty_mouse_event_set_button", [Handle, ctypes.c_int], ctypes.c_int),
                ("ghostty_mouse_event_set_position", [Handle, MousePosition], ctypes.c_int)):
            function = getattr(lib, name)
            function.argtypes, function.restype = arguments, result
        _library = lib
    return _library


_terminals = weakref.WeakValueDictionary()
_keys = itertools.count(1)


def _free(lib, terminal, state, rows_iterator, row_cells):
    lib.ghostty_render_state_row_cells_free(row_cells)
    lib.ghostty_render_state_row_iterator_free(rows_iterator)
    lib.ghostty_render_state_free(state)
    lib.ghostty_terminal_free(terminal)


@WRITE_PTY
def _write_pty(terminal, userdata, data, length):
    _terminals[userdata].replies.append(ctypes.string_at(data, length))


@COLOR_SCHEME
def _color_scheme(terminal, userdata, scheme):
    scheme[0] = _terminals[userdata].color_scheme
    return True


SETTLED_PREFIX = b"\x1b]7777;rui-settled;"
SETTLED = re.compile(re.escape(SETTLED_PREFIX) + rb"(\d+)\x1b\\")
FENCE_BASE = 0xF0000
FENCES = 0xFFFE


# Esc as an unambiguous key: a bare ESC byte followed by the fence would read as Alt+fence.
ESCAPE = b"\x1b[27u"


def fence_key(fence):
    """A key no terminal sends; the TUI reports it settled once it has handled every key before it."""
    return f"\x1b[{FENCE_BASE + fence}u".encode()


class KittyGraphics:
    """The kitty graphics a terminal holds: PNG uploads by id and the placements drawn at the cursor.

    libghostty-vt answers the graphics query but exposes no images, so the capture reads the APC commands itself
    and draws each placement over the cells. Only what Rui sends is modelled: PNG (f=100) uploads, chunked with
    m=1, placements (a=p) with c and r, and deletes (a=d, all placements or one image with d=i/I)."""

    def __init__(self):
        self.images, self.placements = {}, []
        self.loading = None

    def command(self, control, payload, cursor):
        keys = dict(part.split("=", 1) for part in control.split(",") if "=" in part)
        action = keys.get("a", "t")
        if self.loading is not None and action == "t" and "i" not in keys:
            identifier, chunks = self.loading
        else:
            identifier, chunks = keys.get("i"), []
        if action in ("t", "T"):
            if keys.get("f", "100" if self.loading else None) != "100" or identifier is None:
                self.loading = None
                return
            chunks.append(payload)
            if keys.get("m") == "1":
                self.loading = identifier, chunks
            else:
                self.loading = None
                self.images[identifier] = "".join(chunks)
        elif action == "p" and identifier in self.images:
            self.placements.append(Placement(cursor.x, cursor.y, int(keys.get("c", 0)), int(keys.get("r", 0)), identifier))
        elif action == "d":
            target = keys.get("d", "a")
            if target in ("a", "A"):
                self.placements = []
            elif target in ("i", "I"):
                self.placements = [p for p in self.placements if p.png != identifier]
                if target == "I":
                    self.images.pop(identifier, None)

    def shown(self):
        return tuple(p._replace(png=self.images[p.png]) for p in self.placements if p.png in self.images)


class ScreenCapture:

    def __init__(self, columns=80, rows=24, *, reply=None, background=None, foreground=None, color_scheme="dark"):
        if color_scheme not in ("dark", "light"):
            raise ValueError("color_scheme must be dark or light")
        self.color_scheme = 1 if color_scheme == "dark" else 0
        lib = library()
        self.terminal, self.state = Handle(), Handle()
        self.rows_iterator, self.row_cells = Handle(), Handle()
        assert lib.ghostty_terminal_new(None, ctypes.byref(self.terminal), columns, rows) == 0
        # The cell pixel size a resize gives, so in-band size reports carry pixels from the first frame.
        assert lib.ghostty_terminal_resize(self.terminal, columns, rows, *CELL_PIXELS) == 0
        for create, handle in ((lib.ghostty_render_state_new, self.state),
                               (lib.ghostty_render_state_row_iterator_new, self.rows_iterator),
                               (lib.ghostty_render_state_row_cells_new, self.row_cells)):
            assert create(None, ctypes.byref(handle)) == 0
        self.free = weakref.finalize(self, _free, lib, self.terminal, self.state, self.rows_iterator, self.row_cells)
        self.key = next(_keys)
        _terminals[self.key] = self
        assert lib.ghostty_terminal_set(self.terminal, OPT_USERDATA, self.key) == 0
        assert lib.ghostty_terminal_set(self.terminal, OPT_WRITE_PTY, ctypes.cast(_write_pty, ctypes.c_void_p)) == 0
        assert lib.ghostty_terminal_set(self.terminal, OPT_COLOR_SCHEME, ctypes.cast(_color_scheme, ctypes.c_void_p)) == 0
        assert lib.ghostty_terminal_set(self.terminal, OPT_COLOR_BACKGROUND, ctypes.byref(Rgb(*(BACKGROUND if background is None else background)))) == 0
        if foreground is not None:
            assert lib.ghostty_terminal_set(self.terminal, OPT_COLOR_FOREGROUND, ctypes.byref(Rgb(*foreground))) == 0
        self.reply = reply
        self.replies = []
        self.grapheme = ctypes.create_string_buffer(64)
        self.columns, self.lines = columns, rows
        self.cells_by_row = [()] * rows
        self.view = None
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.pending = b""
        self.text = ""
        self.completed = ""
        self.completed_cells = []
        self.frame = None
        self.synchronized = False
        self.generation = 0
        self.reset_generation = 0
        self.frame_reset_generation = 0
        self.listener = None
        self.received_bytes = 0
        self.alternate = False
        self.plain = ""
        self.plain_total = 0
        self.clipboard = []
        self.clipboard_pending = b""
        self.settle_pending = b""
        self.settled = None
        self.settled_frame = None
        self.graphics = KittyGraphics()
        self.graphics_pending = b""

    @property
    def title(self):
        value = String()
        assert library().ghostty_terminal_get(self.terminal, DATA_TITLE, ctypes.byref(value)) == 0
        return ctypes.string_at(value.ptr, value.len).decode("utf-8", "replace") if value.len else ""

    @property
    def screen(self):
        if self.view is None:
            self.view = self.snapshot()
        return self.view

    def snapshot(self):
        lib = library()
        assert lib.ghostty_render_state_update(self.state, self.terminal) == 0
        dirty = ctypes.c_int()
        assert lib.ghostty_render_state_get(self.state, STATE_DIRTY, ctypes.byref(dirty)) == 0
        if dirty.value or () in self.cells_by_row:
            assert lib.ghostty_render_state_get(self.state, STATE_ROW_ITERATOR, ctypes.byref(self.rows_iterator)) == 0
            changed, y = ctypes.c_bool(), 0
            while lib.ghostty_render_state_row_iterator_next(self.rows_iterator):
                assert lib.ghostty_render_state_row_get(self.rows_iterator, ROW_DIRTY, ctypes.byref(changed)) == 0
                if changed.value or not self.cells_by_row[y]:
                    assert lib.ghostty_render_state_row_get(self.rows_iterator, ROW_CELLS, ctypes.byref(self.row_cells)) == 0
                    self.cells_by_row[y] = self.row()
                y += 1
            assert y == self.lines, (y, self.lines)
            assert lib.ghostty_render_state_clean(self.state) == 0
        x, y = ctypes.c_uint16(), ctypes.c_uint16()
        assert lib.ghostty_terminal_get(self.terminal, DATA_CURSOR_X, ctypes.byref(x)) == 0
        assert lib.ghostty_terminal_get(self.terminal, DATA_CURSOR_Y, ctypes.byref(y)) == 0
        display = ["".join(cell.data for cell in row) for row in self.cells_by_row]
        return Screen(self.columns, self.lines, Cursor(x.value, y.value), display)

    def row(self):
        lib = library()
        get = lib.ghostty_render_state_row_cells_get
        cells, style, raw, wide = [], Style(), ctypes.c_uint64(), ctypes.c_int()
        def resolved(option):
            rgb = Rgb()
            result = get(self.row_cells, option, ctypes.byref(rgb))
            assert result in (0, -4), result
            return bytes(rgb).hex() if result == 0 else None

        while lib.ghostty_render_state_row_cells_next(self.row_cells):
            text = Buffer(ctypes.cast(self.grapheme, ctypes.c_void_p), len(self.grapheme), 0)
            result = get(self.row_cells, CELL_GRAPHEMES_UTF8, ctypes.byref(text))
            if result == OUT_OF_SPACE:
                self.grapheme = ctypes.create_string_buffer(text.len)
                text = Buffer(ctypes.cast(self.grapheme, ctypes.c_void_p), len(self.grapheme), 0)
                result = get(self.row_cells, CELL_GRAPHEMES_UTF8, ctypes.byref(text))
            assert result == 0, result
            if text.len:
                data = unicodedata.normalize("NFC", self.grapheme.raw[:text.len].decode())
            else:
                assert get(self.row_cells, CELL_RAW, ctypes.byref(raw)) == 0
                assert lib.ghostty_cell_get(raw.value, CELL_WIDE, ctypes.byref(wide)) == 0
                data = "" if wide.value == WIDE_SPACER_TAIL else " "
            assert get(self.row_cells, CELL_STYLE, ctypes.byref(style)) == 0
            colour = style.fg
            fg = (colour.value[0] if colour.tag == COLOR_PALETTE
                  else bytes(colour.value).hex() if colour.tag == COLOR_RGB else None)
            underline = style.underline
            if underline.tag == COLOR_PALETTE:
                palette = (Rgb * 256)()
                assert lib.ghostty_render_state_get(self.state, 9, ctypes.byref(palette)) == 0
                underline_rgb = bytes(palette[underline.value[0]]).hex()
            else:
                underline_rgb = bytes(underline.value).hex() if underline.tag == COLOR_RGB else None
            flags = style.flags
            cells.append(Cell(data, fg, bool(flags & STYLE_BOLD), bool(flags & STYLE_INVERSE),
                              resolved(5), bool(flags & 2), bool(flags & 4), (flags >> 8) & 7,
                              bool(flags & 64), bool(flags & 32), bool(flags & 8), bool(flags & 128),
                              resolved(6), underline_rgb))
        assert len(cells) == self.columns, (len(cells), self.columns)
        return tuple(cells)

    def plain_since(self, total):
        return self.plain[max(0, len(self.plain) - (self.plain_total - total)):]

    def resize(self, columns, rows):
        assert 0 < columns <= 4096 and 0 < rows <= 512
        assert library().ghostty_terminal_resize(self.terminal, columns, rows, *CELL_PIXELS) == 0
        self.columns, self.lines = columns, rows
        self.cells_by_row = [()] * rows
        self.view = None
        self.answer()

    def answer(self):
        replies, self.replies = self.replies, []
        if self.reply is not None:
            for data in replies:
                self.reply(data)

    def cells(self, data):
        """Writes data to the terminal, reading each kitty graphics command at the cursor it was sent at."""
        data, self.graphics_pending = self.graphics_pending + data, b""
        while (start := data.find(GRAPHICS_START)) >= 0:
            end = data.find(b"\x1b\\", start)
            if end < 0:
                self.graphics_pending = data[start:]
                assert len(self.graphics_pending) < 64 * LIMIT, "unbounded graphics command"
                data = data[:start]
                break
            self.write_cells(data[:start])
            control, _, payload = data[start + 3:end].decode("ascii", "replace").partition(";")
            x, y = ctypes.c_uint16(), ctypes.c_uint16()
            assert library().ghostty_terminal_get(self.terminal, DATA_CURSOR_X, ctypes.byref(x)) == 0
            assert library().ghostty_terminal_get(self.terminal, DATA_CURSOR_Y, ctypes.byref(y)) == 0
            self.graphics.command(control, payload, Cursor(x.value, y.value))
            self.write_cells(data[start:end + 2])
            data = data[end + 2:]
        else:
            # Hold back a command start cut by the read, so the next read finds it whole.
            held = next((length for length in range(min(len(GRAPHICS_START) - 1, len(data)), 0, -1)
                         if data.endswith(GRAPHICS_START[:length])), 0)
            if held:
                data, self.graphics_pending = data[:-held], data[-held:]
        self.write_cells(data)

    def write_cells(self, data):
        if not data:
            return
        library().ghostty_terminal_vt_write(self.terminal, data, len(data))
        if not self.synchronized:
            self.view = None
        self.answer()
        self.text += self.decoder.decode(data)
        cut = self.text.rfind("\x1b")
        if cut < 0 or not PLAIN_UNFINISHED.fullmatch(self.text[cut:]):
            cut = len(self.text)
        text, self.text = self.text[:cut], self.text[cut:]
        for part in ALTERNATE.split(text):
            if part == "\x1b[?1049h":
                self.completed = ""
                self.alternate = True
            elif part == "\x1b[?1049l":
                self.alternate = False
            elif not self.alternate:
                visible = PLAIN_CONTROL.sub("", part).replace("\r\n", "\n")
                self.plain = (self.plain + visible)[-LIMIT // 4:]
                self.plain_total += len(visible)

    def collect_clipboard(self, data):
        self.clipboard_pending += data
        while True:
            start = self.clipboard_pending.find(b"\x1b]52;")
            if start < 0:
                self.clipboard_pending = self.clipboard_pending[-4:]
                return
            end = self.clipboard_pending.find(b"\x1b\\", start)
            if end < 0:
                self.clipboard_pending = self.clipboard_pending[start:]
                assert len(self.clipboard_pending) < LIMIT, "unbounded clipboard sequence"
                return
            self.clipboard.append(self.clipboard_pending[start:end + 2].decode())
            self.clipboard_pending = self.clipboard_pending[end + 2:]

    def feed(self, data):
        for _frame in self.feed_frames(data):
            pass

    def feed_frames(self, data):
        """Frames in data; a settled report records the frame drawn before it and is not shown."""
        self.settle_pending += data
        while (match := SETTLED.search(self.settle_pending)) is not None:
            yield from self._feed_frames(self.settle_pending[:match.start()])
            self.settled, self.settled_frame = int(match[1]), self.completed
            self.settle_pending = self.settle_pending[match.end():]
        # Hold back a report that has not fully arrived, or the start of one.
        pending = self.settle_pending
        cut = pending.rfind(SETTLED_PREFIX)
        if cut < 0:
            cut = next((len(pending) - length for length in range(min(len(SETTLED_PREFIX) - 1, len(pending)), 0, -1)
                        if pending.endswith(SETTLED_PREFIX[:length])), len(pending))
        assert len(self.settle_pending) - cut < LIMIT, "unbounded settled report"
        ready, self.settle_pending = self.settle_pending[:cut], self.settle_pending[cut:]
        yield from self._feed_frames(ready)

    def _feed_frames(self, data):
        self.received_bytes += len(data)
        self.collect_clipboard(data)
        self.pending += data
        assert len(self.pending) < LIMIT, "unbounded terminal output"
        while True:
            match = BOUNDARY.search(self.pending)
            if match is None:
                held = max((length for mark in MARKS for length in range(1, min(len(mark), len(self.pending)) + 1)
                            if self.pending.endswith(mark[:length])), default=0)
                cut = len(self.pending) - held
                self.cells(self.pending[:cut])
                self.pending = self.pending[cut:]
                return
            if match[0] == RESIZE_RESET:
                self.cells(self.pending[:match.end()])
                self.pending = self.pending[match.end():]
                self.reset_generation += 1
                continue
            if match[1] == b"l" and not self.synchronized:
                suffix = self.pending[match.start():]
                if RESTORE.startswith(suffix) and len(suffix) < len(RESTORE):
                    self.cells(self.pending[:match.start()])
                    self.pending = suffix
                    return
                assert suffix.startswith(RESTORE), "frame end without frame start"
                self.cells(self.pending[:match.start() + len(RESTORE)])
                self.pending = suffix[len(RESTORE):]
                self.completed = ""
                continue
            self.cells(self.pending[:match.end()])
            self.pending = self.pending[match.end():]
            if match[1] == b"h":
                assert not self.synchronized, "nested synchronized frame"
                self.view = self.snapshot()
                self.synchronized = True
            else:
                self.synchronized = False
                self.commit()
                yield self.frame

    def commit(self):
        assert not self.synchronized, "cannot commit an incomplete synchronized update"
        self.view = self.snapshot()
        lib = library()
        visible, background, foreground, cursor = ctypes.c_bool(), Rgb(), Rgb(), Rgb()
        assert lib.ghostty_render_state_get(self.state, 11, ctypes.byref(visible)) == 0
        assert lib.ghostty_render_state_get(self.state, 5, ctypes.byref(background)) == 0
        assert lib.ghostty_render_state_get(self.state, 6, ctypes.byref(foreground)) == 0
        result = lib.ghostty_render_state_get(self.state, 7, ctypes.byref(cursor))
        assert result in (0, -4), result
        self.frame = Frame(self.columns, self.lines, self.view.cursor, visible.value, tuple(self.cells_by_row),
                           bytes(background).hex(), bytes(foreground).hex(),
                           bytes(cursor).hex() if result == 0 else bytes(foreground).hex(), self.graphics.shown())
        self.frame_reset_generation = self.reset_generation
        self.generation += 1
        self.completed = self.frame.text
        self.completed_cells = list(self.frame.cells)
        assert len(self.completed.encode()) < LIMIT
        if self.listener is not None:
            self.listener(self.completed, self.view.cursor.x, self.view.cursor.y)

    def mouse(self, action, col, row, button="left", *, pressed=False):
        lib, encoder, event = library(), Handle(), Handle()
        width, height = CELL_PIXELS
        assert lib.ghostty_mouse_encoder_new(None, ctypes.byref(encoder)) == 0
        try:
            assert lib.ghostty_mouse_event_new(None, ctypes.byref(event)) == 0
            assert lib.ghostty_mouse_encoder_set_from_terminal(encoder, self.terminal) == 0
            geometry = MouseSize(ctypes.sizeof(MouseSize), self.columns * width, self.lines * height, width, height, 0, 0, 0, 0)
            assert lib.ghostty_mouse_encoder_set(encoder, 3, ctypes.byref(geometry)) == 0
            held = ctypes.c_bool(pressed)
            assert lib.ghostty_mouse_encoder_set(encoder, 4, ctypes.byref(held)) == 0
            assert lib.ghostty_mouse_event_set_position(event, MousePosition(col * width + width // 2, row * height + height // 2)) == 0
            assert lib.ghostty_mouse_event_set_action(event, {"press": 0, "release": 1, "move": 2,
                                                            "wheel-up": 0, "wheel-down": 0}[action]) == 0
            identity = {"left": 1, "right": 2, "middle": 3}[button]
            if action.startswith("wheel-"):
                identity = 4 if action == "wheel-up" else 5
            if action != "move" or pressed:
                assert lib.ghostty_mouse_event_set_button(event, identity) == 0
            buf, length = ctypes.create_string_buffer(128), ctypes.c_size_t()
            assert lib.ghostty_mouse_encoder_encode(encoder, event, buf, len(buf), ctypes.byref(length)) == 0
            return buf.raw[:length.value]
        finally:
            lib.ghostty_mouse_event_free(event)
            lib.ghostty_mouse_encoder_free(encoder)

    def style(self, text, offset=0):
        text = unicodedata.normalize("NFC", text)
        for row in self.completed_cells:
            drawn = [cell for cell in row if cell.data]
            starts, position = {}, 0
            for cell in drawn:
                starts[position] = cell
                position += len(cell.data)
            line = "".join(cell.data for cell in drawn)
            index = line.find(text)
            while index >= 0:
                if index in starts:
                    cell = starts[index]
                    for _ in range(offset):
                        index += len(cell.data)
                        cell = starts[index]
                    return cell
                index = line.find(text, index + 1)
        return None

    def reached(self, marker):
        return (not self.synchronized and self.generation > 0
                and unicodedata.normalize("NFC", marker) in self.completed)

    def draft(self, text, caret):
        """The composer's cursor row shows exactly `text` from the box's left edge, with the cursor `caret` cells along.
        Empty text matches a blank row or the placeholder, drawn quieter than the row's own ink so typed text cannot
        pass for it."""
        if self.synchronized or self.generation == 0 or "Opening…" in self.completed:
            return False
        cursor = self.screen.cursor
        box = composer_box(self.completed)
        line = None if box is None else box.row(cursor.y)
        if line is None or cursor.x - box.column != caret or (not text and caret != 0):
            return False
        if text or line != PLACEHOLDER:
            return line == unicodedata.normalize("NFC", text).rstrip()
        # One cell per column; the padding after the placeholder carries the ink typed text is drawn in.
        cells = self.completed_cells[cursor.y][box.column:]
        placeholder, ink = cells[:len(PLACEHOLDER)], cells[len(PLACEHOLDER)]
        return all((cell.fg, cell.fg_rgb, cell.faint) != (ink.fg, ink.fg_rgb, ink.faint) for cell in placeholder)
