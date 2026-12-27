import { registerHooks } from 'node:module';

registerHooks({
  resolve(name, context, next) {
    if (name === 'libfx' || name === '@anthropic-ai/claude-agent-sdk') {
      return { url: import.meta.url, shortCircuit: true };
    }
    return next(name, context);
  },
});

function reject(text) {
  if (text === 'empty') throw new Error('');
  if (text === 'blank') throw new Error(' \t\n');
  if (text === 'string') throw 'out of tokens';
  if (text === 'null') throw null;
  if (text === 'normal') throw new Error('model unavailable');
}

export class FxFencedError extends Error {}

export function createFxEngine() {
  return {
    followUp(text) {
      if (text === 'denied') {
        const denied = Promise.reject(new Error(''));
        return Object.assign(denied, { accepted: denied });
      }
      const turn = (async function* () { reject(text); })();
      turn.result = { stopReason: text === 'empty-stop' ? '' : 'end_turn' };
      return Object.assign(Promise.resolve(turn), { accepted: Promise.resolve() });
    },
    close() {},
  };
}

export function query({ prompt }) {
  const stream = (async function* () {
    for await (const item of typeof prompt === 'string' ? [prompt] : prompt) {
      const text = typeof item === 'string' ? item : item.message.content;
      yield { type: 'system', subtype: 'init', session_id: 'local' };
      reject(text);
      if (text === 'missing') return;
      const prefix = 'failed-result:';
      const is_error = text.startsWith(prefix);
      yield { type: 'result', subtype: 'success', is_error, result: is_error ? text.slice(prefix.length) : '' };
      if (text === 'late') throw new Error('');
    }
  })();
  return Object.assign(stream, { initializationResult: async () => ({}), close() {} });
}
