import re

ZIG_ESCAPE = re.compile(r"\\(?:x([0-9a-fA-F]{2})|u\{0*([0-9a-fA-F]{1,6})\}|(.?))")
ZIG_SIMPLE = {"n": b"\n", "r": b"\r", "t": b"\t", "\\": b"\\", "'": b"'", '"': b'"'}


def zig_string_bytes(literal):
    decoded, position = bytearray(), 0
    for match in ZIG_ESCAPE.finditer(literal):
        decoded += literal[position:match.start()].encode()
        byte, code, simple = match.groups()
        if byte:
            decoded.append(int(byte, 16))
        elif code:
            decoded += chr(int(code, 16)).encode()
        elif simple in ZIG_SIMPLE:
            decoded += ZIG_SIMPLE[simple]
        else:
            raise ValueError("invalid Zig escape")
        position = match.end()
    decoded += literal[position:].encode()
    return decoded
