import mmap
import struct
import tempfile
import unittest

from rsql_collector_fixture import elf
from rsql_table import elf_records
from unread_schema import linked_strings

STRTAB = 64 + 64
SYMTAB = 64 + 2 * 64
DATA = 64 + 3 * 64


def executable(*records):
    image = elf(*records)
    image[6] = 1
    struct.pack_into('<HH', image, 16, 2, 62)
    struct.pack_into('<Q', image, DATA + 8, 2)
    symbols, = struct.unpack_from('<Q', image, SYMTAB + 24)
    return image, symbols


class ElfDataTest(unittest.TestCase):
    def test_exports_use_names_and_schema_reads_use_allocated_objects(self):
        named, unnamed, both = b'SELECT 0\0', b'SELECT 1\0', b'SELECT 2\0\0'
        image, symbols = executable(named, unnamed, both)
        struct.pack_into('<IB', image, symbols + 24, 0, 0x11)
        image[symbols + 48 + 4] = 0x11
        with tempfile.TemporaryFile() as file:
            file.write(image)
            file.flush()
            with mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as binary:
                self.assertEqual(list(linked_strings(binary)), [b'SELECT 1', b'SELECT 2'])
                self.assertEqual(elf_records(binary), [named, both])
        for flags in (0, 6):
            with self.subTest(flags=flags):
                struct.pack_into('<Q', image, DATA + 8, flags)
                self.assertEqual(list(linked_strings(image)), [])
                self.assertEqual(elf_records(bytes(image)), [named, both])

    def test_only_schema_reads_require_a_supported_executable(self):
        record = b'SELECT 1\0'
        image, symbols = executable(record)
        image[symbols + 4] = 0x11
        struct.pack_into('<HH', image, 16, 3, 183)
        self.assertEqual(list(linked_strings(image)), [b'SELECT 1'])
        for version, kind, machine in ((0, 2, 62), (1, 1, 62), (1, 2, 0)):
            with self.subTest(version=version, kind=kind, machine=machine):
                image[6] = version
                struct.pack_into('<HH', image, 16, kind, machine)
                self.assertEqual(elf_records(bytes(image)), [record])
                with self.assertRaises(ValueError):
                    list(linked_strings(image))

    def test_dynamic_exports_keep_their_full_bytes_but_cannot_supply_schema_reads(self):
        record = b'SELECT 1\0'
        image, symbols = executable(record)
        struct.pack_into('<I', image, SYMTAB + 4, 11)
        image[symbols + 4] = 0x11
        self.assertEqual(elf_records(bytes(image)), [record])
        self.assertEqual(list(linked_strings(image)), [])
        for index in (0, 0xfff1):
            with self.subTest(index=index):
                struct.pack_into('<H', image, symbols + 6, index)
                self.assertEqual(elf_records(bytes(image)), [])
        struct.pack_into('<H', image, symbols + 6, 3)
        struct.pack_into('<I', image, DATA + 4, 8)
        self.assertEqual(elf_records(bytes(image)), [])

    def test_corrupt_symbol_extents_cannot_read_another_section_or_padding(self):
        image, symbols = executable(b'SELECT 1\0')
        image[symbols + 4] = 0x11
        image.extend(b'SELECT 2\0')
        for field, at, value in (('section index', symbols + 6, 4), ('address', symbols + 8, 4095),
                                 ('size', symbols + 16, 18), ('entry size', SYMTAB + 56, 23)):
            with self.subTest(field):
                broken = bytearray(image)
                struct.pack_into('<H', broken, at, value)
                with self.assertRaises(ValueError):
                    list(linked_strings(broken))
                with self.assertRaises(ValueError):
                    elf_records(bytes(broken))

    def test_export_names_must_fit_the_linked_string_table(self):
        image, symbols = executable(b'export\x1c')
        for field, at, value in (('string table index', SYMTAB + 40, 4), ('string table size', STRTAB + 32, 2),
                                 ('name offset', symbols, len(image))):
            with self.subTest(field):
                broken = bytearray(image)
                struct.pack_into('<I', broken, at, value)
                with self.assertRaises(ValueError):
                    elf_records(bytes(broken))


if __name__ == '__main__':
    unittest.main()
