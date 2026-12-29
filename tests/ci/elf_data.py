import struct
from typing import NamedTuple

MAGIC = b'\x7fELF'
SHT_PROGBITS, SHT_SYMTAB, SHT_STRTAB, SHT_NOBITS, SHT_DYNSYM = 1, 2, 3, 8, 11
STT_OBJECT = 1
SECTION = struct.Struct('<4xIQQQQI12xQ')
SYMBOL = struct.Struct('<IBxHQQ')


class Identity(NamedTuple):
    version: int
    kind: int
    machine: int


class Section(NamedTuple):
    kind: int
    flags: int
    address: int
    offset: int
    size: int
    link: int
    entry_size: int


def identity(binary):
    if binary[:6] != MAGIC + b'\x02\x01':
        return None
    if len(binary) < 64:
        raise ValueError('Truncated ELF header')
    return Identity(*struct.unpack_from('<B9xHH', binary, 6))


def sections(binary):
    table, stride, count = struct.unpack_from('<Q10xHH', binary, 40)
    end = table + stride * count
    if stride != SECTION.size or not count or table < 64 or end > len(binary):
        raise ValueError('Invalid ELF section table')
    result = [Section(*row) for row in SECTION.iter_unpack(binary[table:end])]
    for section in result:
        if section.kind != SHT_NOBITS and section.offset + section.size > len(binary):
            raise ValueError('ELF data section outside executable')
    return result


def symbol_ranges(binary, sections, table, *, object_sections=None, prefix=None):
    if table.entry_size != SYMBOL.size or not table.size or table.size % SYMBOL.size or table.offset < 64:
        raise ValueError('Invalid ELF symbol table')
    count = len(sections)
    if prefix is not None:
        if table.link >= count:
            raise ValueError('Invalid ELF string table link')
        names = sections[table.link]
        names_end = names.offset + names.size
        prefix_size = len(prefix)
        if names.kind != SHT_STRTAB or names.offset < 64 or not names.size or binary[names_end - 1] != 0:
            raise ValueError('Invalid ELF string table')
    for name, info, index, address, size in SYMBOL.iter_unpack(binary[table.offset:table.offset + table.size]):
        if index >= count:
            if index < 0xff00:
                raise ValueError('Invalid ELF symbol section')
            continue
        if object_sections is not None and (info & 15 != STT_OBJECT or index not in object_sections or not size):
            continue
        if not index:
            continue
        if prefix is not None:
            start = names.offset + name
            if start >= names_end:
                raise ValueError('Invalid ELF symbol name')
            end = start + prefix_size
            if end >= names_end or binary[start:end] != prefix:
                continue
        section = sections[index]
        if section.kind == SHT_NOBITS:
            continue
        relative = address - section.address
        if relative < 0 or relative + size > section.size:
            raise ValueError('ELF object outside data section')
        start = section.offset + relative
        yield start, start + size
