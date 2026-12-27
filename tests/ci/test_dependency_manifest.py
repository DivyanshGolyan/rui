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
