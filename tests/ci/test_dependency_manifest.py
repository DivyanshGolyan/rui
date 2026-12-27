import unittest

from dependency_manifest import dependency_entries
from dependency_replay import change_version, repin


class DependencyManifestTest(unittest.TestCase):
    def test_only_the_root_dependency_object_supplies_entries(self):
        text = '''.{
            // .dependencies = .{ .wrong = .{ .url = "outside" } },
            .dependencies = .{
                .local = .{ .path = "../{vendor}", .lazy = true },
                .remote = .{ .hash = "shared", .url = "https://example.invalid/a}b" },
            },
            .paths = .{ "build.zig.zon" },
        }'''
        self.assertEqual(dependency_entries(text), {
            "local": {"path": '"../{vendor}"', "lazy": "true"},
            "remote": {"hash": '"shared"', "url": '"https://example.invalid/a}b"'},
        })
        self.assertEqual(dependency_entries('.{ .name = .sample }'), {})
        self.assertIsNone(dependency_entries('.{ .dependencies = .{'))

    def test_quoted_field_names_refer_to_the_same_entry(self):
        text = r'.{ .@"dependenc\x69es" = .{ .@"some-lib" = .{ .@"url" = "one" } } }'
        self.assertEqual(dependency_entries(text), {"some-lib": {"url": '"one"'}})
        self.assertEqual(repin(text, "some-lib", "url"), text.replace('"one"', '"one-edited"'))
        self.assertIsNone(dependency_entries(text.replace('"one"', '"one", .url = "two"')))

    def test_invalid_dependency_strings_make_the_manifest_unreadable(self):
        for value in ('"one" "two"', r'"\b"', r'"\x1"', r'"\u1234"', r'"\u{d800}"', r'"\u{ffffffff}"', '"line\nbreak"'):
            with self.subTest(value=value):
                self.assertIsNone(dependency_entries('.{ .dependencies = .{ .a = .{ .url = ' + value + ' } } }'))

    def test_replay_changes_the_value_even_if_the_original_uses_escapes(self):
        original = r'.{ .version = "0.0.\x30", .dependencies = .{ .a = .{ .url = "\u{e9}" } } }'
        self.assertEqual(change_version(original), original.replace(r'"0.0.\x30"', '"0.0.1"'))
        self.assertEqual(repin(original, 'a', 'url'), original.replace(r'\u{e9}', r'\u{e9}-edited'))

    def test_replay_edits_only_the_named_occurrence_even_when_values_repeat(self):
        prefix = '.{ .version="0.0.0", .dependencies=.{ .a=.{.hash="same"}, .b=.{.hash='
        suffix = ', .lazy=false, .url="same"} } }'
        original = prefix + '"same"' + suffix
        changed = repin(original, "b", "hash")
        self.assertNotEqual(changed, original)
        self.assertTrue(changed.startswith(prefix) and changed.endswith(suffix), changed)
        outside = change_version(original)
        self.assertNotEqual(outside, original)
        self.assertEqual(outside.split(',', 1)[1], original.split(',', 1)[1])
