import json

from caller_errors import NAME, TOKEN


def field_spans(text):
    tokens = (match for match in TOKEN.finditer(text) if not match[0].startswith("//"))

    def take():
        token = next(tokens, None)
        if token is None:
            raise ValueError("truncated object")
        return token

    def value_span(name):
        first = last = take()
        if first[0] == ".":
            last = take()
            if last[0] == "{":
                depth = 1
                while depth:
                    last = take()
                    depth += (last[0] == "{") - (last[0] == "}")
            elif not NAME.fullmatch(last[0]):
                raise ValueError(f"invalid value for {name}")
        elif first[0].startswith('"'):
            json.loads(first[0])
        elif not first[0].isalnum():
            raise ValueError(f"invalid value for {name}")
        return slice(first.start(), last.end())

    if take()[0] != "." or take()[0] != "{":
        raise ValueError("expected an object")
    spans = {}
    marker = take()[0]
    while marker != "}":
        name = take()[0]
        if marker != "." or not NAME.fullmatch(name) or name in spans or take()[0] != "=":
            raise ValueError("invalid or duplicate field")
        spans[name] = value_span(name)
        marker = take()[0]
        if marker == ",":
            marker = take()[0]
        elif marker != "}":
            raise ValueError(f"expected comma after {name}")
    if next(tokens, None) is not None:
        raise ValueError("unexpected tokens after object")
    return spans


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
            if any(not value.startswith('"') for key, value in fields.items() if key != "lazy"):
                return None
            entries[name] = fields
        return entries
    except ValueError:
        return None


def string_field(fields, name):
    return json.loads(fields[name]) if name in fields else None
