import unittest
from pathlib import Path

from codex_bench import Adapter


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
