import asyncio
import unittest
from pathlib import Path

from unittest.mock import patch

from codex_bench import Adapter, validate_cpus


class LedgerTest(unittest.TestCase):
    def setUp(self):
        self.adapter = Adapter(None, Path('.'), None)
        self.adapter.accepted.add('t1')
        self.adapter.completed.add('t1')
        self.calls = [{'response_id': 'r1', 'kind': 'shell', 'proof': 'verified'}, {'response_id': 'r2', 'kind': None}]

    def message(self, key):
        self.adapter.item('agent1', {'id': key, 'type': 'agentMessage', 'text': 'ok'})

    def test_no_text_deltas(self):
        with self.assertRaisesRegex(ValueError, 'streamed message'):
            self.message('r1-m')

    def test_missing_command(self):
        for row in self.calls:
            key = row['response_id'] + '-m'
            self.adapter.deltas[key] = 'ok'
            self.message(key)
        with self.assertRaisesRegex(ValueError, 'tool calls'):
            self.adapter.verify(self.calls)
        self.adapter.item('agent1', {'id': 'r1-call', 'type': 'commandExecution', 'exitCode': 0,
                                     'status': 'completed', 'aggregatedOutput': '000'})
        self.adapter.verify(self.calls)

    def test_transcript_is_scoped_to_thread(self):
        self.adapter.received['agent1'].append('only agent one')
        request = {'tool': 'read_transcript', 'threadId': 'agent2', 'arguments': {'kinds': ['received'], 'limit': 2},
                   'callId': 'r2-call'}
        self.assertNotIn('only agent one', self.adapter.dynamic(request))
        request['threadId'] = 'agent1'
        request['callId'] = 'r3-call'
        self.assertIn('only agent one', self.adapter.dynamic(request))


class CloseTest(unittest.IsolatedAsyncioTestCase):
    async def test_close_is_per_agent(self):
        reader = asyncio.StreamReader()
        reader.feed_data(b'{"type":"close","agent":1}\n{"type":"close","agent":0}\n')
        reader.feed_eof()
        adapter = Adapter(None, Path('.'), None)
        adapter.thread = {0: 'first', 1: 'second'}
        await adapter.serve(reader, None)
        self.assertTrue(reader.at_eof())

    async def test_incomplete_or_duplicate_close(self):
        for extra, error in [(b'', RuntimeError), (b'{"type":"close","agent":1}\n', KeyError)]:
            with self.subTest(extra=extra):
                reader = asyncio.StreamReader()
                reader.feed_data(b'{"type":"close","agent":1}\n' + extra)
                reader.feed_eof()
                adapter = Adapter(None, Path('.'), None)
                adapter.thread = {0: 'first', 1: 'second'}
                with self.assertRaises(ExceptionGroup) as caught:
                    await adapter.serve(reader, None)
                self.assertIsInstance(caught.exception.exceptions[0], error)


class CpuTest(unittest.TestCase):
    @patch('codex_bench.os.sched_getaffinity', return_value=set(range(32)), create=True)
    def test_logical_budget_and_physical_separation(self, _affinity):
        def siblings(path):
            core = int(path.parents[1].name[3:]) % 16
            return f'{core},{core + 16}'

        with patch.object(Path, 'read_text', siblings):
            self.assertEqual(validate_cpus('0-9', '12-15,28-31'), 8)
            self.assertEqual(validate_cpus('0-11', '14,15'), 2)
            for cpus in ('14,30', '16,17', '14,15,32', '14,15,9-8'):
                with self.subTest(cpus=cpus), self.assertRaises(ValueError):
                    validate_cpus('0-9', cpus)
