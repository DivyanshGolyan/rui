import unittest

import model_catalog_refresh as refresh

OLD = '''pub fn entries(comptime Entry: type) []const Entry {
    return &.{
        .{ .id = "a", .context_window = 1, .efforts = .init(.{}), .openai_listed = false },
        .{ .id = "b", .context_window = 2, .efforts = .init(.{}), .openai_listed = true },
    };
}

// Generated projection of models-dev-api-20261205.json; same ID precedence as models_dev.zig.
// Source SHA-256: 00
'''


class ModelCatalogRefreshTest(unittest.TestCase):
    def test_a_new_source_name_and_digest_alone_change_no_facts(self):
        new = OLD.replace("20261205", "20261212").replace("SHA-256: 00", "SHA-256: ff")
        self.assertEqual(refresh.facts(OLD), refresh.facts(new))

    def test_an_added_removed_or_changed_entry_changes_the_facts(self):
        cases = {
            "added": (OLD.replace('    };', '        .{ .id = "c", .context_window = 3, .efforts = .init(.{}), .openai_listed = false },\n    };'), (["c"], [], 0)),
            "removed": (OLD.replace('        .{ .id = "a", .context_window = 1, .efforts = .init(.{}), .openai_listed = false },\n', ''), ([], ["a"], 0)),
            "changed": (OLD.replace('"b", .context_window = 2', '"b", .context_window = 20'), ([], [], 1)),
        }
        for name, (new, expected) in cases.items():
            with self.subTest(name):
                self.assertNotEqual(refresh.facts(OLD), refresh.facts(new))
                self.assertEqual(refresh.summary(OLD, new), expected)


if __name__ == "__main__":
    unittest.main()
