import hashlib
import json
from pathlib import Path


def json_line(value):
    return (json.dumps(value, separators=(',', ':')) + '\n').encode()


def write_plan(directory, header, rows):
    directory = Path(directory)
    plan_bytes = json_line(header)
    digest = hashlib.sha256(plan_bytes)
    (directory / 'plan.json').write_bytes(plan_bytes)
    with (directory / 'steps.ndjson').open('wb') as steps:
        for row in rows:
            line = json_line(row)
            digest.update(line)
            steps.write(line)
    return digest.hexdigest()
