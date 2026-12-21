"""Exercise one real Codex app server with loadgen's synthetic mixed plan on Linux.

Use a private, short, disk-backed TMPDIR and trusted binaries. The generated shell
commands run without approval or sandboxing. Give the adapter separate cores.

    python3 tests/ci/codex_bench.py --codex /path/to/codex --loadgen /path/to/loadgen \
        --catalog /path/to/models.json --agents 1000 --out /path/to/new-run \
        --host-cpus 0-9 --generator-cpus 12-15,28-31

Use codex-rs/models-manager/models.json from the matching Codex tag (tested on
0.179.0). No credentials or online inference required. The app server executes
shell calls. Its client reads the demo skill and last two received tool results.
Private_Dirty covers the server process only, sampled as in loop_cost.py.
"""
import argparse
import asyncio
import collections
import contextlib
import json
import os
from pathlib import Path
import signal
import tempfile

import loop_cost
import mixed_workload as mixed


TOOLS = {
    'skill': {'operation': 'invoke', 'name': 'demo'},
    'read_transcript': {'kinds': ['received'], 'limit': 2},
}


def tool_specs():
    return [{'type': 'function', 'name': name, 'description': f'Benchmark {name}',
             'inputSchema': {'type': 'object', 'required': list(args), 'additionalProperties': False,
                             'properties': {k: {'const': v} for k, v in args.items()}}}
            for name, args in TOOLS.items()]


async def send(writer, **data):
    writer.write(mixed.json_line(data))
    await writer.drain()


async def receive(reader):
    line = await reader.readline()
    if not line:
        raise RuntimeError('unexpected end of protocol stream')
    return json.loads(line)


class Adapter:
    def __init__(self, proc, workspace, demo):
        self.proc, self.workspace, self.demo = proc, workspace, demo
        self.seq = 0
        self.pending = {}
        self.thread = {}
        self.idle = {}
        self.received = collections.defaultdict(lambda: collections.deque(maxlen=2))
        self.deltas = collections.defaultdict(str)
        self.messages = set()
        self.tools = {}
        self.completed = set()
        self.accepted = set()

    async def rpc(self, method, **params):
        self.seq += 1
        result = asyncio.get_running_loop().create_future()
        self.pending[self.seq] = result
        await send(self.proc.stdin, id=self.seq, method=method, params=params)
        return await result

    async def read_server(self):
        while True:
            event = await receive(self.proc.stdout)
            if 'method' not in event:
                if 'error' in event:
                    raise RuntimeError(event['error'])
                self.pending.pop(event['id']).set_result(event['result'])
                continue
            method, params = event['method'], event['params']
            if method == 'item/tool/call':
                text = self.dynamic(params)
                await send(self.proc.stdin, id=event['id'], result={
                    'success': True, 'contentItems': [{'type': 'inputText', 'text': text}]})
            elif 'id' in event or method in ('error', 'model/rerouted'):
                raise RuntimeError(event)
            elif method == 'item/agentMessage/delta':
                self.deltas[params['itemId']] += params['delta']
            elif method == 'item/completed':
                self.item(params['threadId'], params['item'])
            elif method == 'turn/completed':
                turn = params['turn']
                if turn['status'] != 'completed' or turn['id'] in self.completed:
                    raise RuntimeError(turn)
                self.completed.add(turn['id'])
                self.idle[params['threadId']].set()

    def dynamic(self, params):
        name = params['tool']
        if name not in TOOLS or params['arguments'] != TOOLS[name]:
            raise ValueError(params)
        if name == 'skill':
            text = self.demo.read_text()
        else:
            text = json.dumps({'received': list(self.received[params['threadId']])})
        self.tools[params['callId']] = name
        return text

    def item(self, thread, item):
        kind, key = item['type'], item['id']
        if kind == 'agentMessage':
            if self.deltas.pop(key, None) != item['text'] or key in self.messages:
                raise ValueError(f'{key}: missing, duplicate or incomplete streamed message')
            self.messages.add(key)
        elif kind == 'commandExecution':
            if item['status'] != 'completed' or item['exitCode'] != 0:
                raise ValueError(f'{key}: failed command {item["status"]}')
            self.tools[key] = 'shell'
            self.received[thread].append(item['aggregatedOutput'])
        elif kind == 'dynamicToolCall':
            if item['status'] != 'completed':
                raise ValueError(f'{key}: failed dynamic tool')
            self.received[thread].append(json.dumps(item['contentItems'])[:16384])

    async def request(self, message, writer):
        agent = message['agent']
        if message['type'] == 'open':
            result = await self.rpc('thread/start', cwd=str(self.workspace), approvalPolicy='never',
                                    sandbox='danger-full-access', ephemeral=False, dynamicTools=tool_specs())
            if result['sandbox']['type'] != 'dangerFullAccess' or result['approvalPolicy'] != 'never':
                raise ValueError('unexpected sandbox or approval setting')
            thread = result['thread']['id']
            if thread in self.idle or agent in self.thread:
                raise ValueError('agent is not independent')
            self.thread[agent] = thread
            self.idle[thread] = asyncio.Event()
            self.idle[thread].set()
            await send(writer, type='opened', agent=agent)
        elif message['type'] == 'submit':
            thread = self.thread[agent]
            await self.idle[thread].wait()
            self.idle[thread].clear()
            result = await self.rpc('turn/start', threadId=thread, input=[{'type': 'text', 'text': message['text']}])
            self.accepted.add(result['turn']['id'])
            await send(writer, type='accepted', agent=agent, turn=message['turn'])
        else:
            raise ValueError(message)

    async def serve(self, reader, writer):
        async with asyncio.TaskGroup() as group:
            while True:
                message = await receive(reader)
                if message['type'] == 'close':
                    del self.thread[message['agent']]
                    if not self.thread:
                        return
                    continue
                group.create_task(self.request(message, writer))

    def verify(self, calls):
        if any(c['kind'] and c['proof'] != 'verified' for c in calls):
            raise ValueError('unverified tool result')
        if self.completed != self.accepted or len(self.completed) != sum(c['kind'] is None for c in calls):
            raise ValueError('unreconciled Codex turns')
        if self.messages != {c['response_id'] + '-m' for c in calls} or self.deltas:
            raise ValueError('unreconciled Codex messages')
        if self.tools != {c['response_id'] + '-call': c['kind'] for c in calls if c['kind']}:
            raise ValueError('unreconciled Codex tool calls')


def environment(root, listening, catalog):
    catalog_file = root / 'models.json'
    catalog_file.write_bytes(mixed.json_line({'models': [dict(catalog, slug='model-a-served')]}))
    home = root / 'home'
    home.mkdir(mode=0o700)
    (home / 'config.toml').write_text(f'''model = "model-a-served"
model_catalog_json = {json.dumps(str(catalog_file))}
model_provider = "localbench"
check_for_update_on_startup = false
[features]
plugins = false
recommended_plugins = false
[analytics]
enabled = false
[feedback]
enabled = false
[model_providers.localbench]
name = "localbench"
base_url = "{listening['url'].removesuffix('/responses')}"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
request_max_retries = 0
stream_max_retries = 0
''')
    return dict(HOME=str(home), CODEX_HOME=str(home), TMPDIR=str(root), PATH='/usr/bin:/bin', SHELL='/bin/bash',
                CODEX_CA_CERTIFICATE=listening['ca_file'], NO_PROXY='localhost,127.0.0.1',
                HTTPS_PROXY='http://127.0.0.1:1', HTTP_PROXY='http://127.0.0.1:1', RUST_LOG='warn')


@contextlib.asynccontextmanager
async def launch(root, log, cpus, *command, env=None):
    with (root / log).open('wb') as errors:
        proc = await asyncio.create_subprocess_exec('taskset', '-c', cpus, *command, stdin=-1, stdout=-1,
                                                    stderr=errors, limit=8 << 20, cwd=root, env=env,
                                                    start_new_session=True)
        try:
            yield proc
        finally:
            if proc.returncode is None:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    await asyncio.wait_for(proc.communicate(), 10)
                except TimeoutError:
                    os.killpg(proc.pid, signal.SIGKILL)
                    await proc.wait()


async def run(args, header, rows):
    root = args.out.resolve()
    root.mkdir(mode=0o700)
    plan, ledger, workspace = root / 'plan', root / 'ledger', root / 'work'
    plan.mkdir()
    workspace.mkdir()
    demo = workspace / '.agents/skills/demo/SKILL.md'
    demo.parent.mkdir(parents=True)
    demo.write_text('---\nname: demo\ndescription: Demo\n---\nSynthetic check\n')
    digest = mixed.write_plan(plan, header, rows)
    profile = loop_cost.ROOT / 'harness-bench/loadgen/harness/codex.json'
    async with contextlib.AsyncExitStack() as stack:
        gen = await stack.enter_async_context(launch(root, 'generator.log', args.generator_cpus, args.loadgen,
            'run', '--plan', plan, '--out', ledger, '--harness', profile, '--cpus', str(args.generator_count)))

        async def expect(kind):
            message = await receive(gen.stdout)
            if message['type'] != kind:
                raise RuntimeError(message)
            print(kind, flush=True)
            return message

        listening = await expect('listening')
        if listening['plan_digest'] != digest:
            raise ValueError('plan digest mismatch')
        proc = await stack.enter_async_context(launch(root, 'codex.log', args.host_cpus, args.codex,
            'app-server', '--listen', 'stdio://', env=environment(root, listening, args.catalog)))
        memory = loop_cost.MemorySampler(proc.pid).start()
        stack.callback(memory.stop)
        adapter = Adapter(proc, workspace, demo)
        socket = str(Path(stack.enter_context(tempfile.TemporaryDirectory())) / 'users.sock')
        async with asyncio.TaskGroup() as group:
            reader = group.create_task(adapter.read_server())
            await adapter.rpc('initialize', clientInfo={'name': 'bench', 'version': '1.0.0'},
                              capabilities={'experimentalApi': True})
            await send(proc.stdin, method='initialized', params={})
            def connected(rd, wr):
                group.create_task(adapter.serve(rd, wr))
            server = await asyncio.start_unix_server(connected, path=socket)
            async with server:
                await send(gen.stdin, type='attach', users={'socket': socket})
                await expect('prepared')
                await send(gen.stdin, type='go')
                await expect('started')
                await expect('drained')
                async with asyncio.timeout(60):
                    await asyncio.gather(*(event.wait() for event in adapter.idle.values()))
                await send(gen.stdin, type='seal')
                finished = await expect('finished')
                if await gen.wait() or finished['health'] != 'valid':
                    raise RuntimeError(finished)
                reader.cancel()
        private = memory.finish()
        run_info = json.loads((ledger / 'run.json').read_text())
        calls = [json.loads(row) for row in (ledger / 'calls.ndjson').read_text().splitlines()]
        if run_info['health']['verdict'] != 'valid' or run_info['calls'] != len(calls):
            raise ValueError('invalid or incomplete ledger')
        adapter.verify(calls)
        result = dict(plan_digest=digest, agents=len(adapter.idle), turns=len(adapter.completed),
                      calls=len(calls), host_private_dirty_kib=private, health=run_info['health'])
        if header['mode'] == 'timed':
            result['window'] = mixed.reduce(run_info, calls)
        (root / 'summary.json').write_bytes(mixed.json_line(result))
        print(json.dumps(result), flush=True)


def validate_cpus(host, generator):
    siblings = {i: Path(f'/sys/devices/system/cpu/cpu{i}/topology/thread_siblings_list').read_text()
                for i in os.sched_getaffinity(0)}
    return generator_budget(host, generator, siblings)


def generator_budget(host, generator, siblings):
    def cores(mask):
        cpus = set()
        for part in mask.split(','):
            first, separator, last = part.partition('-')
            start, end = int(first), int(last if separator else first)
            if end < start or end > max(siblings):
                raise ValueError(f'invalid CPU range: {part}')
            cpus.update(range(start, end + 1))
        if not cpus or not cpus <= siblings.keys():
            raise ValueError(f'CPUs outside admission mask: {mask}')
        return [siblings[i] for i in cpus]

    workload = cores(generator)
    if len(set(workload)) < 2 or set(workload).intersection(cores(host)):
        raise ValueError('reserve at least two physical cores separate from the app server for loadgen')
    return len(workload)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--codex', required=True, type=Path)
    parser.add_argument('--catalog', required=True, type=Path)
    parser.add_argument('--model', default='gpt-5.5')
    parser.add_argument('--loadgen', required=True, type=Path)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--agents', type=int, default=1)
    parser.add_argument('--host-cpus', required=True)
    parser.add_argument('--generator-cpus', required=True, help='At least two physical cores, e.g. 12-15,28-31')
    args = parser.parse_args()
    args.codex = args.codex.resolve(strict=True)
    args.loadgen = args.loadgen.resolve(strict=True)
    models = json.loads(args.catalog.read_text())['models']
    args.catalog = next((model for model in models if model['slug'] == args.model), None)
    if not args.catalog:
        parser.error(f'{args.model} is absent from the local catalog')
    if args.agents < 1:
        parser.error('agents must be positive')
    try:
        args.generator_count = validate_cpus(args.host_cpus, args.generator_cpus)
    except ValueError as exc:
        parser.error(str(exc))
    os.umask(0o077)
    asyncio.run(asyncio.wait_for(run(args, *mixed.plan(args.agents, 'mixed')), 1800))


if __name__ == '__main__':
    main()
