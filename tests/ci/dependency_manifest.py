from caller_errors import NAME, TOKEN
from zig_strings import zig_string_bytes


def field_spans(text):
    tokens = (match for match in TOKEN.finditer(text) if not match[0].startswith("//"))

    def take():
        token = next(tokens, None)
        if token is None:
            raise ValueError("truncated object")
        return token

    def value_span():
        first = last = take()
        if first[0] in (",", "}"):
            raise ValueError("missing field value")
        depth = 0
        while True:
            if not depth and last[0] == "=":
                raise ValueError("missing comma between fields")
            depth += (last[0] == "{") - (last[0] == "}")
            following = take()
            if not depth and following[0] in (",", "}"):
                return slice(first.start(), last.end()), following[0]
            last = following

    if take()[0] != "." or take()[0] != "{":
        raise ValueError("expected an object")
    spans = {}
    marker = take()[0]
    while marker != "}":
        name = take()[0]
        if name.startswith('@"'):
            name = quoted_string(name[1:])
        elif not NAME.fullmatch(name):
            raise ValueError("expected a field name")
        if marker != "." or name in spans or take()[0] != "=":
            raise ValueError("invalid or duplicate field")
        spans[name], marker = value_span()
        if marker == ",":
            marker = take()[0]
    if next(tokens, None) is not None:
        raise ValueError("unexpected tokens after object")
    return spans


def quoted_string(value):
    if len(value) < 2 or not value.startswith('"') or "\n" in value or not TOKEN.fullmatch(value):
        raise ValueError("expected a quoted string")
    return zig_string_bytes(value[1:-1]).decode()


def dependency_entries(text):
    if text is None:
        return None
    try:
        root = field_spans(text)
        if "dependencies" not in root:
            return {}
        section = text[root["dependencies"]]
        entries = {}
        for name, span in field_spans(section).items():
            block = section[span]
            fields = {key: block[value] for key, value in field_spans(block).items()}
            if not fields:
                return None
            if "lazy" in fields and fields["lazy"] not in ("true", "false"):
                return None
            for key, value in fields.items():
                if key != "lazy":
                    quoted_string(value)
            entries[name] = fields
        return entries
    except ValueError:
        return None


def string_field(fields, name):
    return quoted_string(fields[name]) if name in fields else None
