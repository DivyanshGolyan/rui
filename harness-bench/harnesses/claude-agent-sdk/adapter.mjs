import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import readline from 'node:readline';
import { parseArgs } from 'node:util';
import { query } from '@anthropic-ai/claude-agent-sdk';

const EXIT_WAIT_MS = 10_000;

const { values } = parseArgs({ options: { config: { type: 'string' }, mode: { type: 'string', default: 'persistent' } } });
if (!['persistent', 'resume'].includes(values.mode)) throw new Error(`unknown --mode ${values.mode}`);
const persistent = values.mode === 'persistent';
const config = JSON.parse(fs.readFileSync(values.config, 'utf8'));

const home = path.resolve(config.state_dir, 'home');
const tmp = path.resolve(config.state_dir, 'tmp');
const claudeDir = path.resolve(config.state_dir, 'claude');
for (const dir of [home, tmp, claudeDir]) fs.mkdirSync(dir, { recursive: true, mode: 0o700 });

for (const key of Object.keys(process.env)) if (/^(CLAUDE|ANTHROPIC)/.test(key)) delete process.env[key];
Object.assign(process.env, { HOME: home, CLAUDE_CONFIG_DIR: claudeDir });

const env = {
  PATH: '/usr/local/bin:/usr/bin:/bin',
  SHELL: '/bin/bash',
  LANG: 'C.UTF-8',
  HOME: home,
  TMPDIR: tmp,
  CLAUDE_CONFIG_DIR: claudeDir,
  ANTHROPIC_API_KEY: 'sk-ant-bench-dummy',
  ANTHROPIC_BASE_URL: config.model_url.replace(/\/(v1(\/messages)?)?\/?$/, ''),
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1',
  DISABLE_TELEMETRY: '1',
  DISABLE_ERROR_REPORTING: '1',
  DISABLE_AUTOUPDATER: '1',
  CLAUDE_CODE_DISABLE_AUTO_MEMORY: '1',
  CLAUDE_CODE_MAX_RETRIES: '0',
  CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK: '1',
};
if (config.ca_file) env.NODE_EXTRA_CA_CERTS = path.resolve(config.ca_file);
if (process.getuid() === 0) env.IS_SANDBOX = '1';

const agents = new Map();
let users;

const send = (message) => users.write(`${JSON.stringify(message)}\n`);
const log = (agent, text) => process.stderr.write(`claude-agent-sdk: agent ${agent}: ${text}\n`);

function options(agent) {
  return {
    cwd: path.resolve(config.work_dir, `agent-${agent}`),
    env,
    model: config.model,
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    tools: ['Bash', 'Read', 'Edit'],
    permissionMode: 'bypassPermissions',
    allowDangerouslySkipPermissions: true,
    settingSources: [],
    stderr: (data) => log(agent, data.trimEnd()),
  };
}

function accept(a) {
  if (!a.turn || a.turn.accepted) return;
  a.turn.accepted = true;
  send({ type: 'accepted', agent: a.id, turn: a.turn.number });
}

function settle(a, outcome) {
  if (!a.turn) return;
  accept(a);
  const { number } = a.turn;
  a.turn = null;
  send({ type: 'settled', agent: a.id, turn: number, ...outcome });
}

function diagnostic(detail, fallback) {
  return typeof detail === 'string' && detail.trim() ? detail : fallback;
}

function receive(a, message) {
  if (message.type === 'system' && message.subtype === 'init') {
    a.session = message.session_id;
    accept(a);
  } else if (message.type === 'result') {
    if (message.subtype !== 'success') {
      const reason = `${message.subtype}: ${(message.errors ?? []).join('; ')}`;
      settle(a, { status: 'failed', reason });
    } else if (message.is_error) {
      const reason = diagnostic(String(message.result ?? ''), 'is_error');
      settle(a, { status: 'failed', reason });
    } else {
      settle(a, { status: 'done' });
    }
  }
}

async function consume(a, stream) {
  const resumedTurn = a.turn;
  let reason;
  try {
    for await (const message of stream) receive(a, message);
  } catch (error) {
    reason = diagnostic(error?.message ?? error, 'the SDK stream failed');
    log(a.id, reason);
  }
  if (!persistent && a.turn !== resumedTurn) return;
  reason ??= a.turn ? 'the SDK stream ended without a result' : 'the SDK stream ended';
  if (persistent) a.ended = { reason };
  if (a.turn) settle(a, { status: 'failed', reason });
}

async function* inbox(a) {
  while (!a.closed) {
    const text = a.queued ?? (await new Promise((resolve) => (a.wake = resolve)));
    a.queued = a.wake = null;
    if (text === null) return;
    yield { type: 'user', message: { role: 'user', content: text }, parent_tool_use_id: null };
  }
}

function deliver(a, text) {
  if (a.wake) a.wake(text);
  else a.queued = text;
}

async function open(id) {
  const a = { id, turn: null, session: null, queued: null, wake: null, closed: false };
  agents.set(id, a);
  if (persistent) {
    a.query = query({ prompt: inbox(a), options: options(id) });
    a.done = consume(a, a.query);
    await a.query.initializationResult();
  }
  send({ type: 'opened', agent: id });
}

async function submit({ agent, turn, text }) {
  const a = agents.get(agent);
  if (!a || a.turn) throw new Error(`submit for agent ${agent}, which is not open and idle`);
  if (a.ended) return send({ type: 'error', agent, turn, reason: a.ended.reason });
  a.turn = { number: turn, accepted: false };
  if (persistent) return deliver(a, text);
  const resume = a.session ? { resume: a.session } : {};
  a.done = consume(a, query({ prompt: text, options: { ...options(agent), ...resume } }));
}

async function close(id) {
  const a = agents.get(id);
  if (!a) throw new Error(`close of agent ${id}, which is not open`);
  agents.delete(id);
  a.closed = true;
  a.wake?.(null);
  let timer;
  await Promise.race([a.done, new Promise((resolve) => (timer = setTimeout(resolve, EXIT_WAIT_MS)))]);
  clearTimeout(timer);
  a.query?.close();
}

const closing = [];

function fatal(error) {
  process.stderr.write(`claude-agent-sdk: ${error.stack ?? error}\n`);
  process.exit(1);
}

function handle(line) {
  const message = JSON.parse(line);
  if (message.type === 'open') open(message.agent).catch(fatal);
  else if (message.type === 'submit') submit(message).catch(fatal);
  else if (message.type === 'close') {
    closing.push(close(message.agent).catch(fatal));
    if (agents.size === 0) Promise.all(closing).then(() => process.exit(0));
  } else throw new Error(`unknown line type ${message.type}`);
}

const server = net.createServer((socket) => {
  users = socket;
  server.close();
  readline.createInterface({ input: socket }).on('line', handle).on('close', () => {
    if (agents.size) fatal(new Error('generator socket closed'));
  });
});
server.listen(config.socket, () => process.stdout.write('{"type":"ready"}\n'));
