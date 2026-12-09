import unittest

import screens_comment as comment


def record(name, ok=True, reason=None):
    return {'ok': ok, 'reason': reason, 'files': {'png': name}}


def pair(name, size, before=None, after=None):
    return {'name': name, 'size': size, 'before': before, 'after': after}


def diff(**overrides):
    return {'changed': [], 'new': [], 'removed': [], 'failed': [], 'same_count': 0, **overrides}


HEAD = 'a' * 40
BASE = 'b' * 40


def url(name, head=HEAD):
    return f'https://raw.githubusercontent.com/o/r/pr-screens/pr-7/{head}/123/{name}'


class RenderTest(unittest.TestCase):
    def test_grid_columns_cover_every_size_with_known_sizes_first(self):
        cases = [
            (['46x30', '140x40'], ['140x40', '46x30']),
            (['100x30'], ['100x30']),
            (['100x30', '46x30', '80x24', '140x40'], ['140x40', '46x30', '100x30', '80x24']),
        ]
        for sizes, expected in cases:
            with self.subTest(sizes=sizes):
                data = diff(new=[pair('screen', size, None, record(f'{size}.png')) for size in sizes]
                            + [pair('partial', sizes[0], None, record('partial.png'))])
                body = comment.render(data, 'o/r', 7, HEAD, '123', None)
                self.assertIn('| State |' + ''.join(f' {size} |' for size in expected), body)
                screen = next(line for line in body.splitlines() if line.startswith('| screen |'))
                self.assertEqual(screen, '| screen | ' + ' | '.join(f'![After]({url(size + ".png")})' for size in expected) + ' |')
                partial = next(line for line in body.splitlines() if line.startswith('| partial |'))
                for size, cell in zip(expected, partial.split(' | ')[1:]):
                    self.assertEqual(cell.rstrip(' |'), f'![After]({url("partial.png")})' if size == sizes[0] else '—')

    def test_head_only_capture_is_one_after_grid_without_empty_before_cells(self):
        data = diff(new=[pair('search-open', size, None, record(f'open@{size}.png')) for size in ('140x40', '46x30')])
        body = comment.render(data, 'o/r', 7, HEAD, '123', None)
        self.assertEqual(comment.shown(body), (123, HEAD))
        self.assertIn(f'[`aaaaaaa`](https://github.com/o/r/commit/{HEAD}), no base build to compare: 2 captures.', body)
        self.assertNotIn('###', body)
        self.assertIn('| search-open | ![After](', body)
        for waste in ('—', 'before', 'Before', 'unchanged', '<details>', 'failed', 'Base'):
            self.assertNotIn(waste, body)

    def test_comparison_orders_failures_first_and_escapes_names(self):
        old, new = record('baseline/old screen.png'), record('new.png')
        data = diff(changed=[pair('view | <main>', '46x30', old, new), pair('view | <main>', '140x40', old, new)],
                    new=[pair('new', '46x30', None, new)],
                    failed=[pair('broken', '140x40', old, record('last.png', False, 'bad | frame\n<oops>'))],
                    removed=[pair('old', '46x30', old, None)], same_count=4)
        body = comment.render(data, 'o/r', 7, HEAD, '123', BASE)
        self.assertIn(f'against base [`bbbbbbb`](https://github.com/o/r/commit/{BASE}): '
                      '2 changed, 1 new, 4 unchanged, 1 removed, **1 failed**.', body)
        self.assertLess(body.index('### Failed'), body.index('### Changed'))
        self.assertLess(body.index('### Changed'), body.index('### New'))
        self.assertIn(f'- **broken** 140x40 (after): bad &#124; frame &lt;oops&gt;  \n  ![Last frame]({url("last.png")})', body)
        changed = [line for line in body.splitlines() if line.startswith('| view &#124; &lt;main&gt; |')]
        self.assertEqual([line.split(' | ')[1] for line in changed], ['140x40', '46x30'])
        self.assertIn(f'![Before]({url("baseline/old%20screen.png")}) | ![After]({url("new.png")}) |', changed[0])
        self.assertIn('| new | ![After](', body)
        self.assertIn('**Removed:** old 46x30', body)
        self.assertNotIn('<details>', body)

    def test_selected_unchanged_screens_show_the_head_capture_and_recording(self):
        before = {'files': {'png': 'baseline/frame.png', 'gif': 'baseline/recording.gif'}}
        after = {'files': {'png': 'frame.png', 'gif': 'recording one.gif'}}
        body = comment.render(diff(same=[pair('screen', '140x40', before, after)], same_count=3),
                              'o/r', 7, HEAD, '123', BASE)
        self.assertIn(': 3 unchanged.', body)
        self.assertIn(f'| screen | ![After]({url("frame.png")})<br>![After recording]({url("recording%20one.gif")}) |', body)
        self.assertNotIn('baseline/', body)

    def test_images_come_from_the_media_store_when_one_is_named(self):
        media = 'https://pub-0123.r2.dev/pr-7/' + HEAD + '/123'
        body = comment.render(diff(new=[pair('screen', '140x40', None, record('screen@140x40.png'))]),
                              'o/r', 7, HEAD, '123', None, media=media)
        self.assertIn(f'![After]({media}/screen%40140x40.png)', body)
        self.assertNotIn('raw.githubusercontent.com', body)
        self.assertTrue(comment.MEDIA.fullmatch(media))
        for bad in ('http://pub.r2.dev/x', 'https://pub.r2.dev/x)![y](z', 'https://pub.r2.dev/x?a=1', 'javascript:x'):
            self.assertIsNone(comment.MEDIA.fullmatch(bad), bad)

    def test_recording_without_png_is_rendered(self):
        body = comment.image({'files': {'gif': 'movie.gif'}}, 'o/r', 7, 'head', '123', 'After')
        self.assertIn('![After recording]', body)
        self.assertIn('/head/123/movie.gif', body)

    def test_failed_capture_without_images_names_the_failure(self):
        body = comment.render(diff(failed=[pair('failed', '46x30', None, {'ok': False, 'reason': None, 'files': {}})]),
                              'o/r', 1, HEAD, '123', None)
        self.assertIn('- **failed** 46x30: Capture failed  \n  —', body)

    def test_both_failed_sides_show_their_own_last_frames(self):
        before = record('baseline/failed.png', False, 'before failed')
        after = record('failed.png', False, 'after failed')
        body = comment.render(diff(failed=[pair('bad', '140x40', before, after)]), 'o/r', 7, HEAD, '123', BASE)
        self.assertIn(f'- **bad** 140x40 (before): before failed  \n  ![Last frame]({url("baseline/failed.png")})', body)
        self.assertIn(f'- **bad** 140x40 (after): after failed  \n  ![Last frame]({url("failed.png")})', body)

    def test_large_table_is_bounded_and_marked(self):
        rows = [pair(f'state-{i}', '140x40', record('a.png'), record('b.png')) for i in range(1000)]
        body = comment.render(diff(changed=rows), 'o/r', 1, HEAD, '123', BASE)
        self.assertLess(len(body), 65000)
        self.assertIn('Comment truncated', body)
        self.assertIn('| state-', body)
        self.assertNotIn('| state-999 |', body)


class UpsertTest(unittest.TestCase):
    def test_paginates_and_updates_existing_comment(self):
        calls = []
        def api(method, path, body=None):
            calls.append((method, path, body))
            if '/pulls/' in path:
                return {'state': 'open', 'head': {'sha': 'head', 'repo': {'full_name': 'o/r'}}}
            if method == 'GET' and path.endswith('&page=1'):
                return [{'id': i, 'body': 'other'} for i in range(100)]
            if method == 'GET':
                return [{'id': 100, 'body': comment.MARKER, 'user': {'login': 'attacker'}},
                        {'id': 101, 'body': comment.MARKER, 'user': {'login': 'github-actions[bot]'}}]
            return {'id': 101}
        self.assertEqual(comment.upsert(api, 'o/r', 7, 'head', '123', 'new'), {'id': 101})
        self.assertEqual(calls[-1], ('PATCH', 'repos/o/r/issues/comments/101', {'body': 'new'}))
        self.assertIn('page=2', calls[1][1])
        self.assertNotIn('user', [path for _, path, _ in calls])

    def test_comment_generation_order_scr_3(self):
        for existing_head, existing_gen, new_gen, updates in [
            (HEAD, 200, '100', False), (HEAD, 100, '200', True), (HEAD, 100, '100', True),
            (BASE, 200, '100', True),
        ]:
            with self.subTest(existing_head=existing_head, existing_gen=existing_gen):
                calls = []
                def api(method, path, body=None):
                    calls.append(method)
                    if '/pulls/' in path:
                        return {'state': 'open', 'head': {'sha': HEAD, 'repo': {'full_name': 'o/r'}}}
                    if method == 'GET':
                        return [{'id': 1, 'user': {'login': 'github-actions[bot]'},
                                 'body': comment.marker(existing_gen, existing_head) + '\n## Screens\n'}]
                    return {'id': 1}
                comment.upsert(api, 'o/r', 7, HEAD, new_gen, 'new')
                self.assertEqual('PATCH' in calls, updates)

    def test_creates_when_no_comment_exists(self):
        calls = []
        def api(method, path, body=None):
            calls.append((method, path, body))
            if '/pulls/' in path:
                return {'state': 'open', 'head': {'sha': 'head', 'repo': {'full_name': 'o/r'}}}
            return [] if method == 'GET' else {'id': 4}
        comment.upsert(api, 'o/r', 7, 'head', '123', 'new')
        self.assertEqual(calls[-1], ('POST', 'repos/o/r/issues/7/comments', {'body': 'new'}))

    def test_refuses_stale_or_closed_pr(self):
        for state, sha, repo in [('closed', 'head', 'o/r'), ('open', 'new-head', 'o/r'), ('open', 'head', 'other/fork'), ('open', 'head', None)]:
            with self.subTest(state=state, sha=sha, repo=repo):
                def api(method, path, body=None):
                    if '/pulls/' in path:
                        return {'state': state, 'head': {'sha': sha, 'repo': {'full_name': repo} if repo else None}}
                    self.assertEqual(method, 'GET')
                    return []
                with self.assertRaises(ValueError):
                    comment.upsert(api, 'o/r', 7, 'head', '123', 'new')


if __name__ == '__main__':
    unittest.main()
