module.exports = async function pruneCaches({github, context, core}) {
  const {actions} = github.rest;
  const caches = await github.paginate(actions.getActionsCacheList, {
    ...context.repo, per_page: 100,
  });
  const candidates = [];
  for (const cache of caches) {
    const pull = /^refs\/pull\/[1-9][0-9]*\/merge$/.test(cache.ref);
    if (!cache.key.startsWith('rui-') || (!pull && cache.ref !== 'refs/heads/main')) continue;
    const created = Date.parse(cache.created_at);
    if (!Number.isFinite(created)) throw new Error('Invalid cache creation time');
    const group = pull ? null : mainGroup(cache.key);
    candidates.push({cache, pull, created, group});
  }

  candidates.sort((a, b) => b.created - a.created || b.cache.id - a.cache.id);
  const retained = new Set();
  const obsolete = [];
  const replacements = new Set(candidates
    .filter(({cache, group}) => (group === 'build/Linux-X64/compiled-unit' && cache.key.startsWith('rui-build-v5-'))
      || (group?.startsWith('runner/') && cache.key.startsWith('rui-runner-v4-')))
    .map(({cache, group}) => `${group}@${toolIdentity(cache.key)}`));
  for (const {cache, pull, group} of candidates) {
    if (pull) {
      obsolete.push(cache);
      continue;
    }
    if (group === null) continue;
    // Each native tool identity keeps its own newest snapshot: while GitHub
    // rolls out a runner image, jobs on either image restore only their own
    // identity.
    const tools = toolIdentity(cache.key);
    const completeGroup = group.replace(/^partial\//, '');
    const legacy = (completeGroup === 'build/Linux-X64/compiled-unit' && cache.key.startsWith('rui-build-v2-'))
      || (completeGroup.startsWith('runner/') && /^rui-runner-v[23]-/.test(cache.key));
    if (legacy && replacements.has(`${completeGroup}@${tools}`)) {
      obsolete.push(cache);
      continue;
    }
    const retentionGroup = tools === null ? group : `${group}@${tools}`;
    if (retained.has(retentionGroup)) obsolete.push(cache);
    retained.add(retentionGroup);
  }
  const deleting = new Set(obsolete.map(cache => cache.id));
  const bytes = {};
  for (const {cache, group} of candidates) {
    if (group === null || deleting.has(cache.id)) continue;
    bytes[group] = (bytes[group] || 0) + cache.size_in_bytes;
  }
  core.info(`Retained main cache bytes by group: ${JSON.stringify(bytes)}`);
  for (const cache of obsolete) {
    try {
      await actions.deleteActionsCacheById({...context.repo, cache_id: cache.id});
      core.info(`Deleted cache ${cache.id} (${cache.ref}, ${cache.size_in_bytes} bytes, key=${cache.key}, version=${cache.version})`);
    } catch (error) {
      if (error.status !== 404) throw error;
      core.info(`Cache ${cache.id} was already removed`);
    }
  }
  // GitHub evicts least-recently-used caches past the repository's limit, and only a push that
  // changes build inputs warms the baseline again, so PRs compiled cold for 36 h on 6-7 Dec.
  // A completed main run rewarms any platform whose baseline is gone.
  const missing = BASELINES.filter(group => !(group in bytes));
  if (missing.length && context.eventName === 'workflow_run') {
    const warming = await Promise.all(['queued', 'in_progress'].map(status => actions.listWorkflowRuns({
      ...context.repo, workflow_id: 'cache-maintenance.yml', event: 'workflow_dispatch', status, per_page: 1,
    })));
    if (warming.some(({data}) => data.total_count > 0)) {
      core.info(`No ${missing.join(', ')} snapshot; a warmup is already running`);
      return;
    }
    core.info(`No ${missing.join(', ')} snapshot; dispatching a baseline warmup`);
    await actions.createWorkflowDispatch({
      ...context.repo, workflow_id: 'cache-maintenance.yml', ref: 'main', inputs: {baseline_only: 'true'},
    });
  }
};

const BASELINES = ['build/Linux-X64/baseline', 'build/macOS-ARM64/baseline'];

// The native tool identity that build and build-runner keys carry after the
// compiler version (.github/actions/setup/caches/action.yml).
function toolIdentity(key) {
  const match = /^rui-(?:build-v[2345]|runner-v[234])-(?:Linux-X64|macOS-ARM64)-0\.17\.[0-9]+-([a-f0-9]{64})-/.exec(key);
  return match ? match[1] : null;
}

function mainGroup(key) {
  const partial = /^(.*)-partial-[1-9][0-9]*-[1-9][0-9]*$/.exec(key);
  if (partial) {
    const complete = mainGroup(partial[1]);
    return complete !== null && /^(build|runner)\//.test(complete) ? `partial/${complete}` : null;
  }
  if (/^rui-build-v4-Linux-X64-0\.17\.[0-9]+-[a-f0-9]{64}-compiled\.[a-f0-9]{64}-[a-f0-9]{64}$/.test(key)) {
    return 'build/Linux-X64/compiled';
  }
  if (/^rui-build-v5-Linux-X64-0\.17\.[0-9]+-[a-f0-9]{64}-compiled-unit\.[a-f0-9]{64}-[a-f0-9]{64}$/.test(key)) {
    return 'build/Linux-X64/compiled-unit';
  }
  // macOS compiled moved to v3 when it began compiling every part in one producer; the
  // leftover v2 macOS snapshot maps to the same group through the reordered rule below.
  if (/^rui-build-v3-macOS-ARM64-0\.17\.[0-9]+-[a-f0-9]{64}-compiled\.[a-f0-9]{64}-[a-f0-9]{64}$/.test(key)) {
    return 'build/macOS-ARM64/compiled';
  }
  const reordered = /^rui-build-v2-(Linux-X64|macOS-ARM64)-0\.17\.[0-9]+-[a-f0-9]{64}-([a-z][a-z0-9-]*)\.[a-f0-9]{64}-[a-f0-9]{64}$/.exec(key);
  if (reordered) return `build/${reordered[1]}/${reordered[2]}`;
  const runner = /^rui-runner-v[234]-(Linux-X64|macOS-ARM64)-0\.17\.[0-9]+-[a-f0-9]{64}-([a-f0-9]{16})-[a-f0-9]{64}$/.exec(key);
  if (runner) return `runner/${runner[1]}/${runner[2]}`;
  const compiler = /^rui-compiler-(Linux-X64|macOS-ARM64)-0\.17\.[0-9]+$/.exec(key);
  if (compiler) return `compiler/${compiler[1]}`;
  if (/^rui-packages-v1-[a-f0-9]{64}$/.test(key)) return 'packages';
  return null;
}
