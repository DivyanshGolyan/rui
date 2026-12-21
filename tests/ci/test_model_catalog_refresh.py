import unittest

import model_catalog_refresh as refresh

OLD = '''pub fn records(comptime Record: type) []const Record {
    return &.{
        .{ .model = .{ .provider = "a", .id = "shared", .context_window = 1, .output_limit = null, .efforts = .init(.{}) }, .image = .supported, .chat = true },
        .{ .model = .{ .provider = "b", .id = "shared", .context_window = 2, .output_limit = 1, .efforts = .init(.{}) }, .image = .unsupported, .chat = false },
    };
}

// Generated projection of models-dev-api-20261205.json
// Source SHA-256: 00
'''


class ModelCatalogRefreshTest(unittest.TestCase):
    def test_a_new_source_name_and_digest_alone_change_no_facts(self):
        new = OLD.replace("20261205", "20261212").replace("SHA-256: 00", "SHA-256: ff")
        self.assertEqual(refresh.facts(OLD), refresh.facts(new))
        self.assertEqual(refresh.summary(OLD, new), ([], [], 0))

    def test_each_owner_of_a_shared_id_is_a_separate_fact(self):
        moved = OLD.replace('.provider = "a"', '.provider = "wafer.ai"')
        self.assertEqual(refresh.summary(OLD, moved), ([("wafer.ai", "shared")], [("a", "shared")], 0))
        for old, new in ((".context_window = 2", ".context_window = 20"), (".output_limit = null", ".output_limit = 1"),
                         (".unsupported", ".unknown"), (".chat = true", ".chat = false")):
            with self.subTest(old):
                changed = OLD.replace(old, new)
                self.assertNotEqual(refresh.facts(OLD), refresh.facts(changed))
                self.assertEqual(refresh.summary(OLD, changed), ([], [], 1))

    def test_quotes_and_separators_are_part_of_each_key_component(self):
        escaped = OLD.replace('.provider = "a", .id = "shared"', r'.provider = "a/b", .id = "c\"d"')
        moved = escaped.replace(r'.provider = "a/b", .id = "c\"d"', r'.provider = "a", .id = "b/c\"d"')
        self.assertEqual(refresh.summary(escaped, moved), ([('a', 'b/c"d')], [('a/b', 'c"d')], 0))


if __name__ == "__main__":
    unittest.main()
