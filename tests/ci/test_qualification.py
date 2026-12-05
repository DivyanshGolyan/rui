"""Qualification owns the matrix aliases consumed by red reproduction."""
import unittest

from qualification import (ISOLATED_CLI_TARGETS, isolated_lane, matrix_targets, pack_promotion_callers,
                           pair_promotion_clients, pair_promotion_processes, shards)


class MatrixIdentityTest(unittest.TestCase):
    def test_full_parts_preserve_actual_gate_and_part(self):
        self.assertEqual(matrix_targets("full-execution"), (("check-full", "execution"),))
        self.assertEqual(matrix_targets("full-callers"), (("check-full", "callers"),))
        self.assertEqual(matrix_targets("check-full"), (("check-full", "all"),))
        self.assertEqual(matrix_targets(""), ())

    def test_every_unit_gate_round_trips_standalone_and_packed(self):
        gates = ("test", "test-native", "test-store", "test-full", "test-logic", "test-logic-only",
                 "fuzz-parsers", "test-http", "test-pg", "mysql-wire-integration", "check", "check-full")
        for gate in gates:
            for targets in ([gate], [gate, "test-logic", "test-http", "test-store"]):
                with self.subTest(targets=targets):
                    rows = shards(list(dict.fromkeys(targets)), mysql_suites=set())["include"]
                    for row in rows:
                        self.assertEqual(matrix_targets(row["name"]),
                                         tuple((target, row["part"]) for target in row["targets"]))

    def test_packed_aliases_are_interpreted_by_qualification(self):
        self.assertEqual(matrix_targets("test-native+full-execution+test-logic"),
                         (("test-native", "all"), ("check-full", "execution"), ("test-logic", "all")))
        self.assertEqual(matrix_targets("unknown"), (("unknown", "all"),))

    def test_linux_keeps_full_part_names_and_macos_runs_check_full_in_one_row(self):
        rows = shards(["check-full"], "linux", mysql_suites=set())["include"]
        self.assertEqual([(row["name"], row["targets"], row["part"]) for row in rows],
                         [("full-execution", ["check-full"], "execution"),
                          ("full-callers", ["check-full"], "callers")])
        rows = shards(["check-full"], "macos", mysql_suites=set())["include"]
        self.assertEqual([(row["name"], row["targets"], row["part"]) for row in rows],
                         [("native", ["check-full"], "all")])

    def test_promotion_packs_only_ordinary_caller_groups_without_dropping_checks(self):
        targets = ["check-full", "admission-debug-integration", "deep-modules", "host-status-integration",
                   "mysql-wire-integration", "rsql-table", "test-logic", "test-native", "transport-h2-integration"]
        original = shards(targets, mysql_suites={"host-status-integration", "mysql-wire-integration"})
        result = pack_promotion_callers(original)["include"]
        packed, = [row for row in result if "groups" in row]
        standalone = [row for row in original["include"] if row["name"] not in {group["name"] for group in packed["groups"]}]
        self.assertIn("full-callers", [group["name"] for group in packed["groups"]])
        self.assertIn("full-execution", [row["name"] for row in standalone])
        self.assertEqual(result[:-1], standalone)
        self.assertTrue(all(not row["live_mysql"] and not row["live_postgres"] for row in original["include"]
                            if row not in standalone))
        self.assertCountEqual(matrix_targets(packed["name"]),
                              [(target, group["part"]) for group in packed["groups"] for target in group["targets"]])
        self.assertEqual(pack_promotion_callers({"include": result}), {"include": result})

    def test_macos_emits_one_native_row_beside_resource_rows(self):
        targets = ["check-full", "test-logic", "admission-debug-integration", "measure-repeat-work"]
        rows = shards(targets, "macos", mysql_suites=set())["include"]
        self.assertEqual([(row["name"], row["targets"], row["part"]) for row in rows],
                         [("native", ["check-full", "test-logic", "admission-debug-integration"], "all"),
                          ("measure-repeat-work", ["measure-repeat-work"], "all")])
        self.assertEqual(sum(1 for row in rows if not row["resource"]), 1)
        self.assertEqual(matrix_targets("native"), (("native", "all"),))

    def test_isolation_classifies_only_compatible_work(self):
        for part in ('execution', 'callers', 'all'):
            for targets, admitted_part, lane in (
                (['check-full'], 'execution', 'processes'),
                (['check-full', 'transport-h2-integration'], None, None),
                (['host-status-integration', 'settings-integration'], 'all', 'settings'),
                (['host-status-integration', 'settings-integration', 'transport-h2-integration'], 'all', 'settings'),
                (['host-status-integration', 'settings-integration', 'upgrade-integration'], None, None),
                (['host-status-integration'], None, None),
                (['settings-integration'], None, None),
                (['human-cli-integration'], 'all', 'cli'),
                (['ts-client'], 'all', 'typescript'),
                (['ts-client', 'human-cli-integration'], None, None),
            ):
                with self.subTest(part=part, targets=targets):
                    self.assertEqual(isolated_lane(dict(part=part, targets=targets)),
                                     lane if part == admitted_part else None)

    def test_client_pair_preserves_the_exact_original_suite_and_provisioning(self):
        for companions in ({'human-cli-integration'}, ISOLATED_CLI_TARGETS - {'test-logic', 'measurement-check'},
                           ISOLATED_CLI_TARGETS):
            for extra in ([], ['upgrade-integration']):
                with self.subTest(companions=companions, extra=extra):
                    targets = [*sorted(companions), 'ts-client', *extra]
                    original = shards(targets, limit=1, mysql_suites={'human-cli-integration'})
                    current = pair_promotion_clients(original)
                    if extra:
                        self.assertEqual(current, original)
                        continue
                    row, = current['include']
                    initial, = original['include']
                    self.assertEqual(row['name'], initial['name'])
                    self.assertEqual(row['targets'], initial['targets'])
                    self.assertTrue(row['live_mysql'])
                    self.assertEqual(row['isolated'], 'clients')
                    self.assertEqual([isolated_lane(group) for group in row['groups']], ['cli', 'typescript'])
                    self.assertCountEqual([target for group in row['groups'] for target in group['targets']], targets)
                    self.assertEqual(pack_promotion_callers(current), current)

    def test_promotion_pairs_only_the_proven_live_engine_and_process_lanes(self):
        targets = ["check-full", "host-status-integration", "settings-integration", "transport-h2-integration"]
        for extra, paired in (([], True), (["mysql-wire-integration"], False), (["test-pg"], False),
                              (["upgrade-integration"], False)):
            with self.subTest(extra=extra):
                original = shards([*targets, *extra], limit=2, mysql_suites={"host-status-integration"})
                current = pair_promotion_processes(original)
                if not paired:
                    self.assertEqual(current, original)
                    continue
                callers, engine = current["include"]
                self.assertEqual(callers, original["include"][1])
                self.assertTrue(engine["isolated"])
                self.assertTrue(engine["live_mysql"])
                self.assertFalse(engine["mysql_dialect"])
                self.assertEqual([row["part"] for row in engine["groups"]], ["execution", "all"])
                self.assertEqual(matrix_targets(engine["name"]), tuple(
                    (target, group["part"]) for group in engine["groups"] for target in group["targets"]))

if __name__ == "__main__":
    unittest.main()
