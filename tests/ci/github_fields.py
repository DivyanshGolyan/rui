import hashlib
import json
import sys
from pathlib import Path

REVISION = 'b773c8cab42a20659b8aa3a5f26704a23e7bebb2'
SOURCE = f'https://raw.githubusercontent.com/github/rest-api-description/{REVISION}/descriptions-next/api.github.com/api.github.com.json'
DIGEST = 'e5482955c2776a4ab0bdc61f0fa9b220047fe4b403ea4968d80e22a93084eceb'
OUTPUT = Path(__file__).resolve().parents[2] / 'src/github_fields_generated.zig'
COMMENT = 'comment.id comment.user.login comment.user.type comment.body'
OBSERVED = {
    'check_run': ('created completed', 'check_run.id check_run.name check_run.status check_run.conclusion check_run.head_sha'),
    'workflow_run': ('requested in_progress completed', 'workflow_run.id workflow_run.name workflow_run.head_branch workflow_run.head_sha workflow_run.run_attempt workflow_run.status workflow_run.conclusion'),
    'workflow_job': ('queued in_progress waiting completed', 'workflow_job.id workflow_job.name workflow_job.status workflow_job.conclusion'),
    'status': ('', 'state context sha'),
    'pull_request': ('opened closed edited synchronize ready_for_review converted_to_draft enqueued dequeued', 'pull_request.number pull_request.merged pull_request.draft pull_request.head.sha'),
    'pull_request_review': ('submitted dismissed edited', 'review.id review.user.login review.state review.body'),
    'pull_request_review_thread': ('resolved unresolved', ''),
    'pull_request_review_comment': ('created edited deleted', COMMENT),
    'discussion': ('edited locked unlocked answered unanswered category_changed closed', 'discussion.number discussion.title discussion.state discussion.locked discussion.answer_html_url discussion.body discussion.category.name'),
    'discussion_comment': ('created edited deleted', 'comment.id comment.body comment.user.login comment.parent_id'),
    'issue_comment': ('created edited deleted', COMMENT),
    'issues': ('opened closed edited assigned unassigned', 'issue.number issue.state issue.title'),
    'commit_comment': ('created', COMMENT),
    'reaction': ('created deleted', 'reaction.id reaction.content reaction.user.login'),
    'push': ('', 'ref after before deleted'),
}


def variants(schemas, node):
    if '$ref' in node:
        yield from variants(schemas, schemas[node['$ref'].split('/')[-1]])
    elif 'allOf' in node or 'oneOf' in node or 'anyOf' in node:
        for item in node.get('allOf') or node.get('oneOf') or node['anyOf']:
            yield from variants(schemas, item)
    else:
        yield node


def lookup(schemas, root, path):
    nodes = [root]
    required = True
    for part in path.split('.'):
        parents = [variant for node in nodes for variant in variants(schemas, node)]
        required = required and all(part in parent.get('required', ()) and
                                    'null' not in parent.get('type', ()) for parent in parents)
        nodes = [child for parent in parents if (child := parent.get('properties', {}).get(part))]
    return [leaf for node in nodes for leaf in variants(schemas, node)], required


def field(path, leaves, required=False):
    kinds = set()
    for leaf in leaves:
        kind = leaf['type']
        kinds.update(kind if isinstance(kind, list) else [kind])
    nullable = 'null' in kinds
    kinds.discard('null')
    if len(kinds) != 1 or not kinds <= {'string', 'integer', 'boolean'}:
        raise ValueError((path, kinds))
    result = f'.path = "{path}", .kind = .{kinds.pop()}'
    if nullable:
        result += ', .nullable = true'
    if required:
        result += ', .required = true'
    if all('enum' in leaf for leaf in leaves):
        values = sorted({v for leaf in leaves for v in leaf['enum'] if v is not None})
        if values:
            padding = ' ' if len(values) > 1 else ''
            result += ', .values = &.{' + padding + ', '.join(map(json.dumps, values)) + padding + '}'
    return '        .{ ' + result + ' },'


def generate(document, observed=OBSERVED):
    schemas = document['components']['schemas']
    lines = ['const std = @import("std");', '', 'pub const Field = struct {',
             '    path: []const u8,', '    kind: enum { string, integer, boolean },',
             '    nullable: bool = false,', '    required: bool = false,', '    values: []const []const u8 = &.{},',
             '};', '', 'pub fn fields(event: []const u8) ?[]const Field {']
    for event, (actions, paths) in sorted(observed.items()):
        roots = {}
        if event == 'reaction':
            roots[event] = {'required': ['reaction'], 'properties': {'reaction': schemas['reaction']}}
        else:
            for action in actions.split() or ['']:
                key = (event + ('_' + action if action else '')).replace('_', '-')
                schema = document['webhooks'][key]['post']['requestBody']['content']['application/json']['schema']
                if action and not any(action in x.get('enum', []) for x in lookup(schemas, schema, 'action')[0]):
                    raise ValueError(key)
                roots[key] = schema
        lines.append(f'    if (std.mem.eql(u8, event, "{event}")) return &.{{')
        if actions:
            lines.append(field('action', [{'type': 'string', 'enum': actions.split()}], required=True))
        for path in paths.split():
            leaves = []
            required = True
            for key, root in roots.items():
                matches, present = lookup(schemas, root, path)
                required = required and present
                if not matches:
                    raise ValueError(f'{key} has no field {path}')
                leaves.extend(matches)
            lines.append(field(path, leaves, required))
        lines.append('    };')
    return '\n'.join(lines + ['    return null;', '}', ''])


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit(f'Provide a local copy of {SOURCE}')
    data = Path(sys.argv[1]).read_bytes()
    if hashlib.sha256(data).hexdigest() != DIGEST:
        sys.exit(f'Expected pinned schema from {SOURCE}')
    OUTPUT.write_text(generate(json.loads(data)))
