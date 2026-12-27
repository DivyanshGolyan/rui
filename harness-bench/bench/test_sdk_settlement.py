import json
import queue
import shutil
import socket
import tempfile
import unittest
from contextlib import contextmanager
from pathlib import Path

from bench import run


class SettlementTest(unittest.TestCase):
    @contextmanager
    def adapter(self, mode):
        harness = 'fx' if mode == 'fx' else 'claude-agent-sdk'
        adapter = run.ROOT / 'harnesses' / harness / 'adapter.mjs'
        fake = Path(__file__).with_name('fake_sdk.mjs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            address = str(root / 'socket')
            config = root / 'config.json'
            config.write_text(json.dumps(dict(socket=address, work_dir=directory, state_dir=directory,
                                              model='local', model_url='http://local.invalid', agents=1)))
            command = [shutil.which('node'), '--import', str(fake), str(adapter), '--config', str(config)]
            if mode != 'fx':
                command.extend(['--mode', mode])
            events = queue.Queue()
            log = root / 'adapter.log'
            child = run.Child('adapter', command, events, log, root, env={})
            try:
                self.assertEqual(events.get(timeout=5), ('adapter', {'type': 'ready'}), log.read_text())
                with socket.socket(socket.AF_UNIX) as sock:
                    sock.settimeout(5)
                    sock.connect(address)
                    yield sock
                self.assertEqual(child.wait(5), 0, log.read_text())
            finally:
                child.stop()

    def check_turn(self, mode, text, status, *, reason=None, follow='done'):
        with self.adapter(mode) as sock, sock.makefile('r') as replies:
            def send(kind, **fields):
                sock.sendall((json.dumps(dict(type=kind, agent=0, **fields)) + '\n').encode())

            send('open')
            self.assertEqual(json.loads(replies.readline()), dict(type='opened', agent=0))
            send('submit', turn=0, text=text)
            self.check_reply(replies, 0, status, reason)
            send('submit', turn=1, text='next')
            self.check_reply(replies, 1, follow, None)
            send('close')
            self.assertEqual(replies.readline(), '')

    def check_reply(self, replies, turn, status, reason):
        if status == 'error':
            expected = dict(type='error', agent=0, turn=turn)
        else:
            self.assertEqual(json.loads(replies.readline()), dict(type='accepted', agent=0, turn=turn))
            expected = dict(type='settled', agent=0, turn=turn, status=status)
        reply = json.loads(replies.readline())
        detail = reply.pop('reason', '') if status != 'done' else None
        self.assertEqual(reply, expected)
        if status != 'done':
            self.assertTrue(detail.strip(), reply)
            if reason is not None:
                self.assertEqual(detail, reason)

    def test_only_a_persistent_agent_rejects_the_next_submit_after_stream_failure(self):
        for mode in ('fx', 'persistent', 'resume'):
            for text, reason in [('empty', None), ('blank', None), ('null', None),
                                 ('string', 'out of tokens'), ('normal', 'model unavailable')]:
                with self.subTest(mode=mode, text=text):
                    self.check_turn(mode, text, 'failed', reason=reason,
                                    follow='error' if mode == 'persistent' else 'done')

    def test_fx_rejects_before_acceptance_and_fails_any_stop_except_end_turn(self):
        for text, status in [('denied', 'error'), ('empty-stop', 'failed'), ('success', 'done')]:
            with self.subTest(text=text):
                self.check_turn('fx', text, status)

    def test_claude_error_result_preserves_nonblank_text_and_allows_the_next_turn(self):
        useful = '  model unavailable\n'
        for mode in ('persistent', 'resume'):
            for detail, reason in [('', 'is_error'), (' \t\n', 'is_error'), (useful, useful)]:
                with self.subTest(mode=mode, detail=detail):
                    self.check_turn(mode, 'failed-result:' + detail, 'failed', reason=reason)

    def test_claude_turn_outcome_and_stream_end_are_independent(self):
        for mode in ('persistent', 'resume'):
            for text, status in [('success', 'done'), ('missing', 'failed'), ('late', 'done')]:
                with self.subTest(mode=mode, text=text):
                    ended = text in ('missing', 'late') and mode == 'persistent'
                    self.check_turn(mode, text, status, follow='error' if ended else 'done')
