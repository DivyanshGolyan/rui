#!/usr/bin/env python3
"""Render and upsert the screenshot comparison comment for a pull request."""
import argparse
import html
import json
import os
import re
from urllib.parse import quote
from urllib.request import Request, urlopen

MARKER = '<!-- rui-screens'
LIMIT = 64999
SIZES = ('140x40', '46x30')


def marker(gen, head):
    return f'{MARKER} gen={gen} head={head} -->'


def shown(body):
    """The (generation, head SHA) a screens comment was rendered for, or None."""
    match = re.search(r'^<!-- rui-screens gen=([0-9]{1,20}) head=([0-9a-f]+) -->$', body, re.M)
    return (int(match[1]), match[2]) if match else None


def text(value):
    return html.escape(str(value), quote=True).replace('|', '&#124;').replace('\n', ' ').replace('\r', ' ')


MEDIA = re.compile(r'https://[A-Za-z0-9.-]+(?:/[A-Za-z0-9._-]+)*')


def image(record, repo, pr, head, gen, label, media=None):
    if not record:
        return '—'
    files = record.get('files', {})
    images = []
    for kind, suffix in (('png', ''), ('gif', ' recording')):
        path = files.get(kind)
        if path:
            root = media or f'https://raw.githubusercontent.com/{repo}/pr-screens/pr-{pr}/{head}/{gen}'
            url = f'{root}/{quote(path, safe="/")}'
            images.append(f'![{label}{suffix}]({url})')
    return '<br>'.join(images) if images else '—'


def commit(repo, sha):
    return f'[`{text(sha[:7])}`](https://github.com/{repo}/commit/{quote(sha)})'


def summary(diff, repo, head, base):
    if not base:
        counts = [f"{len(diff['new'])} captures"]
    else:
        counts = [f"{len(diff[key])} {key}" for key in ('changed', 'new') if diff[key]]
        if diff['same_count']:
            counts.append(f"{diff['same_count']} unchanged")
        if diff['removed']:
            counts.append(f"{len(diff['removed'])} removed")
    if diff['failed']:
        counts.append(f"**{len(diff['failed'])} failed**")
    against = f' against base {commit(repo, base)}' if base else ', no base build to compare'
    return f"{commit(repo, head)}{against}: {', '.join(counts)}.\n"


def grid(title, pairs, shots, cell):
    """One row per state, one column per size, each cell showing the head capture."""
    rows = {}
    for pair in pairs:
        rows.setdefault(pair['name'], {})[pair['size']] = pair['after']
    for shot in shots:
        if shot['name'] in rows:
            rows[shot['name']].setdefault(shot['size'], shot)
    seen = dict.fromkeys(size for sizes in rows.values() for size in sizes)
    columns = [size for size in SIZES if size in seen] + [size for size in seen if size not in SIZES]
    heading = f'\n### {title}\n' if title else ''
    lines = [f'{heading}\n| State |' + ''.join(f' {text(size)} |' for size in columns),
             '\n| --- |' + ' --- |' * len(columns) + '\n']
    for name, sizes in sorted(rows.items()):
        lines.append(f'| {text(name)} | ' + ' | '.join(cell(sizes.get(size)) for size in columns) + ' |\n')
    return lines


def render(diff, repo, pr, head, gen, base, shots=(), media=None):
    """Markdown for the PR's screens comment: what changed first, unchanged screens only as a count."""
    def shown_image(record, label='After'):
        return image(record, repo, pr, head, gen, label, media)
    sections = []
    if diff['failed']:
        sections.append('\n### Failed\n\n')
        for pair in diff['failed']:
            for side in ('before', 'after'):
                record = pair.get(side)
                if record and not record.get('ok', True):
                    which = f' ({side})' if base else ''
                    reason = text(record.get('reason') or 'Capture failed')
                    sections.append(f"- **{text(pair['name'])}** {text(pair['size'])}{which}: {reason}  \n"
                                    f"  {shown_image(record, 'Last frame')}\n")
    if diff['changed']:
        sections.append('\n### Changed\n\n| State | Size | Before | After |\n| --- | --- | --- | --- |\n')
        for pair in sorted(diff['changed'], key=lambda pair: (pair['name'], pair['size'])):
            sections.append(f"| {text(pair['name'])} | {text(pair['size'])} | "
                            f"{shown_image(pair.get('before'), 'Before')} | {shown_image(pair.get('after'))} |\n")
    if diff['new']:
        sections += grid('New' if base else None, diff['new'], shots, shown_image)
    if diff.get('same'):
        sections += grid('Unchanged', diff['same'], (), shown_image)
    if diff['removed']:
        removed = ', '.join(f"{text(pair['name'])} {text(pair['size'])}" for pair in diff['removed'])
        sections.append(f'\n**Removed:** {removed}\n')
    note = '\n\n*Comment truncated; see the screenshot artifact for the full comparison.*\n'
    result = f'{marker(gen, head)}\n## Screens\n\n' + summary(diff, repo, head, base)
    for section in sections:
        if len(result) + len(section) + len(note) > LIMIT:
            return result[:LIMIT - len(note)] + note
        result += section
    return result


def github(method, path, token, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = Request('https://api.github.com/' + path, data=data, method=method,
                      headers={'Authorization': f'Bearer {token}', 'Accept': 'application/vnd.github+json',
                               'Content-Type': 'application/json', 'X-GitHub-Api-Version': '2022-11-28'})
    with urlopen(request) as response:
        return json.load(response)


def upsert(api, repo, pr, head, gen, body):
    login = 'github-actions[bot]'
    page = 1
    target = None
    while True:
        comments = api('GET', f'repos/{repo}/issues/{pr}/comments?per_page=100&page={page}')
        for comment in comments:
            if comment.get('user', {}).get('login') == login and MARKER in (comment.get('body') or ''):
                target = comment
                break
        if target is not None or len(comments) < 100:
            break
        page += 1
    current = api('GET', f'repos/{repo}/pulls/{pr}')
    if (current['state'] != 'open' or current['head']['sha'] != head
            or (current['head'].get('repo') or {}).get('full_name') != repo):
        raise ValueError('pull request closed, head changed, or head is a fork before screenshot comment update')
    if target is not None:
        previous = shown(target.get('body') or '')
        if previous and previous[1] == head and previous[0] > int(gen):
            return None
        return api('PATCH', f"repos/{repo}/issues/comments/{target['id']}", {'body': body})
    return api('POST', f'repos/{repo}/issues/{pr}/comments', {'body': body})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--diff', required=True)
    parser.add_argument('--repo', required=True)
    parser.add_argument('--pr', required=True, type=int)
    parser.add_argument('--head', required=True)
    parser.add_argument('--base', help='base SHA the captures were compared against; empty when none')
    parser.add_argument('--gen', required=True)
    parser.add_argument('--shots', help='merged shots.json for unchanged sizes')
    parser.add_argument('--media', help='public URL holding this generation\'s images; default: the pr-screens branch')
    args = parser.parse_args()
    with open(args.diff, encoding='utf-8') as source:
        diff = json.load(source)
    def load_optional(path):
        if path is None:
            return []
        with open(path, encoding='utf-8') as source:
            return json.load(source)
    if args.media and not MEDIA.fullmatch(args.media):
        parser.error('--media must be a plain https URL')
    body = render(diff, args.repo, args.pr, args.head, args.gen, args.base or None,
                  load_optional(args.shots), args.media or None)
    token = os.environ['GITHUB_TOKEN']
    upsert(lambda method, path, body=None: github(method, path, token, body), args.repo, args.pr, args.head, args.gen, body)


if __name__ == '__main__':
    main()
