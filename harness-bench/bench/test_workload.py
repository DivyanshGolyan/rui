import collections
import shutil
import subprocess
import unittest

from bench import workload
from bench.ledger import NS

SEED = 'round-1-a'


def built(levels=(4, 6), seed=SEED):
    header, rows = workload.plan(list(levels), seed)
    return header, list(rows)


def by_agent(rows):
    grouped = collections.defaultdict(list)
    for row in rows:
        grouped[row['agent']].append(row)
    return grouped


def ledger_row(row, proof):
    action = row['action']
    return {'agent': row['agent'], 'turn': row['turn'], 'call': row['call'],
            'kind': action['kind'] if action else None, 'proof': proof}


class WorkloadTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.header, cls.rows = built()

    def test_header(self):
        self.assertEqual(self.header, {
            'version': 2, 'profile': 'round-1', 'seed': SEED, 'agents': 6, 'mode': 'levels', 'levels': [4, 6],
            'settle_ns': 20 * NS, 'window_ns': 40 * NS, 'min_calls': 500, 'max_window_ns': 300 * NS,
            'delay_limit_ns': NS,
            'turn_timeout_ns': 600 * NS, 'drain_ns': 120 * NS, 'cutoff_reply_bytes': 128,
            'reply_line': workload.REPLY_LINE, 'trailer': 'immediate', 'history_turns_parallel': 32})

    def test_levels_must_increase(self):
        for levels in ([], [0], [3, 3], [5, 4]):
            with self.subTest(levels=levels), self.assertRaisesRegex(ValueError, 'increasing'):
                workload.plan(levels, SEED)

    def test_earlier_agents_get_rows_for_every_level_still_to_come(self):
        horizons = workload.horizons_s([100, 150, 225], 20, 40, 500, 300)
        self.assertEqual(horizons, sorted(horizons, reverse=True))
        self.assertGreater(horizons[-1], 3 * (20 + 500 / (workload.CALLS_PER_AGENT_S * 225)))
        for agent, rows in by_agent(self.rows).items():
            with self.subTest(agent=agent):
                timed = [row for row in rows if not row.get('history')]
                total = timed[0]['offset_ns'] + sum(
                    row['finish_ns'] + (row['action']['sleep_ns'] if row['action'] else 0) for row in timed)
                expected = workload.horizons_s([4, 6], 20, 40, 500, 300)[agent >= 4]
                self.assertGreaterEqual(total, round(expected * NS))

    def test_rows_are_made_as_they_are_read(self):
        header, rows = workload.plan([100_000, 1_000_000], SEED)
        self.assertEqual(next(rows)['agent'], 0)

    def test_a_seed_fixes_the_plan_and_another_changes_it(self):
        self.assertEqual(built(), (self.header, self.rows))
        self.assertNotEqual(built(seed='round-1-b')[1], self.rows)

    def test_history_comes_first_and_timed_turns_continue_its_numbers(self):
        for agent, rows in by_agent(self.rows).items():
            with self.subTest(agent=agent):
                history = [row for row in rows if row.get('history')]
                timed = rows[len(history):]
                self.assertIn(len(history), (2, 4, 8, 16))
                for turn, row in enumerate(history):
                    self.assertEqual((row['turn'], row['call'], row['first_ns'], row['finish_ns'],
                                      row['reply_bytes'], row['action'], 'offset_ns' in row),
                                     (turn, 0, 0, 0, 128, None, False))
                    self.assertEqual(len(row['prompt'].encode('ascii')), 8192)
                self.assertEqual((timed[0]['turn'], timed[0]['call']), (len(history), 0))
                self.assertEqual(['offset_ns' in row for row in timed], [True] + [False] * (len(timed) - 1))
                self.assertIsNone(timed[-1]['action'])
                for before, row in zip(timed, timed[1:]):
                    expected = ((before['turn'] + 1, 0) if before['action'] is None
                                else (before['turn'], before['call'] + 1))
                    self.assertEqual((row['turn'], row['call']), expected)

    def test_prompts_are_unique_and_none_begins_another(self):
        prompts = [row['prompt'] for row in self.rows if 'prompt' in row]
        heads = [prompt.split(':', 1)[0] + ':' for prompt in prompts]
        self.assertEqual(len(set(heads)), len(prompts))

    def test_actions_carry_their_keys_and_proofs(self):
        shapes = {'shell': {'kind', 'command', 'description', 'sleep_ns', 'output_bytes', 'proof'},
                  'read': {'kind', 'path', 'sleep_ns', 'output_bytes', 'proof'},
                  'edit': {'kind', 'path', 'old', 'new', 'sleep_ns', 'output_bytes'}}
        actions = [row['action'] for row in self.rows if row['action']]
        self.assertEqual({action['kind'] for action in actions}, set(shapes))
        for action in actions:
            self.assertEqual(set(action), shapes[action['kind']])
        fresh = [action.get('new') or action['proof'] for action in actions if action['kind'] != 'read']
        self.assertEqual(len(set(fresh)), len(fresh))

    def test_reads_and_edits_follow_the_file_as_it_changes(self):
        contents = {(agent, path): data for agent, path, data in workload.files(6, SEED)}
        self.assertEqual(len(contents), 48)
        for data in contents.values():
            self.assertTrue(4096 <= len(data) <= 16384, len(data))
        for row in self.rows:
            action = row['action']
            if not action or action['kind'] == 'shell':
                continue
            data = contents[row['agent'], action['path']]
            if action['kind'] == 'read':
                self.assertEqual((action['proof'], action['output_bytes']), (workload.first_line(data), len(data)))
            else:
                self.assertEqual(data.count(action['old'].encode()), 1)
                contents[row['agent'], action['path']] = data.replace(action['old'].encode(), action['new'].encode())

    @unittest.skipUnless(shutil.which('sh'), 'needs a shell')
    def test_shell_commands_print_the_proof_then_the_padding(self):
        shells = [row['action'] for row in self.rows if row['action'] and row['action']['kind'] == 'shell']
        for sleeps in (False, True):
            with self.subTest(sleeps=sleeps):
                action = next(a for a in shells if bool(a['sleep_ns']) == sleeps)
                command = action['command']
                if sleeps:
                    prefix = f"sleep {action['sleep_ns'] // NS} && "
                    self.assertTrue(command.startswith(prefix + '{ '))
                    command = command.replace(prefix, 'false && ', 1)
                    self.assertEqual(subprocess.run(['sh', '-c', command], capture_output=True).stdout, b'')
                    command = command.removeprefix('false && ')
                output = subprocess.check_output(['sh', '-c', command])
                self.assertEqual(len(output), action['output_bytes'])
                self.assertEqual(output.split(b'\n')[0].decode(), action['proof'])

    def test_final_files_expects_only_the_edits_whose_result_came_back(self):
        edits = [row for row in self.rows if row['action'] and row['action']['kind'] == 'edit']
        per_file = collections.defaultdict(list)
        for row in edits:
            per_file[row['agent'], row['action']['path']].append(row)
        first, later = next(found for found in per_file.values() if len(found) > 1)[:2]
        place = first['agent'], first['action']['path']
        original = {(agent, path): data for agent, path, data in workload.files(6, SEED)}
        history = by_agent(self.rows)[first['agent']]
        start, end = history.index(first), history.index(later)
        cases = (
            ('nothing ran', [], {}, first['action']['old']),
            ('proposed, no result', history[:start + 1], {start: 'none'}, first['action']['old']),
            ('one ran', history[:end + 1], {start: 'unproven', end: 'none'}, first['action']['new']),
            ('both ran', history[:end + 1], {}, later['action']['new']),
        )
        for name, steps, proofs, expected in cases:
            with self.subTest(name):
                noted = {}
                self.assertEqual(list(workload.noting_edits(self.rows, noted)), self.rows)
                calls = []
                wanted = original.copy()
                for number, step in enumerate(steps):
                    action = step['action']
                    calls.append(ledger_row(step, proofs.get(number, 'verified' if action else 'none')))
                    if action and action['kind'] == 'edit' and action['path'] != place[1]:
                        key = step['agent'], action['path']
                        wanted[key] = wanted[key].replace(action['old'].encode(), action['new'].encode(), 1)
                latest = workload.latest_edits(noted, reversed(calls))
                found = {(agent, path): data for agent, path, data in workload.files(6, SEED, latest)}
                wanted[place] = original[place].replace(first['action']['old'].encode(), expected.encode(), 1)
                self.assertEqual(found, wanted)


if __name__ == '__main__':
    unittest.main()
