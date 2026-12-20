import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';

const root = new URL('../../../', import.meta.url).pathname;
const helper = path.join(root, 'scripts/ci/require-ios-ci.mjs');
const sha = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
const repo = 'figelwump/toastty';
const workflow = 340799440;
const run = { id: 123, run_number: 10, run_attempt: 2, workflow_id: workflow,
  path: '.github/workflows/mobile-ios.yml', head_sha: sha, head_branch: 'main',
  event: 'workflow_dispatch', status: 'completed', conclusion: 'success',
  repository: { full_name: repo }, head_repository: { full_name: repo } };
const gate = { name: 'CI gate', run_id: run.id, run_attempt: run.run_attempt, head_sha: sha,
  status: 'completed', conclusion: 'success' };

const requiredNames = JSON.parse(readFileSync(path.join(root, '.github/ios-release-ci-jobs.json'), 'utf8'));
const fullJobs = requiredNames.map((name) => ({ ...gate, name }));

function invoke({ runs = [run], current = run, final = current, jobs = fullJobs,
  total = runs.length, jobTotal = jobs.length, errorAt, malformedAt, source = sha,
  repository = repo, overrideReason, script = helper, sourceRoot } = {}) {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'toastty-ci-gate-'));
  try {
    const bin = path.join(dir, 'bin');
    mkdirSync(bin);
    const responses = [
      { endpoint: `repos/${repo}/actions/workflows/${workflow}/runs?branch=main&head_sha=${sha}&event=workflow_dispatch&per_page=100`,
        body: { total_count: total, workflow_runs: runs } },
      { endpoint: `repos/${repo}/actions/runs/${current.id}`, body: current },
      { endpoint: `repos/${repo}/actions/runs/${current.id}/attempts/${current.run_attempt}/jobs?per_page=100`,
        body: { total_count: jobTotal, jobs } },
      { endpoint: `repos/${repo}/actions/runs/${current.id}`, body: final },
    ];
    writeFileSync(path.join(dir, 'fixture.json'), JSON.stringify({ responses, errorAt, malformedAt }));
    writeFileSync(path.join(bin, 'gh'), `#!${process.execPath}\n
import fs from 'node:fs';
const file = process.env.CI_FIXTURE;
const fixture = JSON.parse(fs.readFileSync(file, 'utf8'));
const index = fixture.index ?? 0;
const response = fixture.responses[index];
fixture.index = index + 1;
fs.writeFileSync(file, JSON.stringify(fixture));
if (fixture.errorAt === index) process.exit(1);
if (fixture.malformedAt === index) { console.log('{bad json'); process.exit(0); }
if (JSON.stringify(process.argv.slice(2)) !== JSON.stringify(['api', '--hostname', 'github.com', response.endpoint])) {
  console.error('Unexpected API request'); process.exit(2);
}
console.log(JSON.stringify(response.body));
`, { mode: 0o755 });
    const evidence = path.join(dir, 'evidence.json');
    const output = path.join(dir, 'output');
    const summary = path.join(dir, 'summary');
    const args = [script, '--sha', source, '--output', evidence];
    // Same form as the workflow, so a reason that starts with a dash stays a value.
    if (overrideReason !== undefined) args.push(`--override-reason=${overrideReason}`);
    if (sourceRoot !== undefined) args.push('--source', sourceRoot);
    const result = spawnSync(process.execPath, args, {
      cwd: root, encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}`,
        CI_FIXTURE: path.join(dir, 'fixture.json'), GITHUB_REPOSITORY: repository, GITHUB_OUTPUT: output,
        GITHUB_STEP_SUMMARY: summary, GITHUB_ACTOR: 'release-owner', GITHUB_RUN_ID: '777' },
    });
    const apiCalls = JSON.parse(readFileSync(path.join(dir, 'fixture.json'), 'utf8')).index ?? 0;
    return { ...result, apiCalls, evidence: existsSync(evidence) ? JSON.parse(readFileSync(evidence)) : null,
      output: existsSync(output) ? readFileSync(output, 'utf8') : '',
      summary: existsSync(summary) ? readFileSync(summary, 'utf8') : '' };
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

function rejected(options) {
  const result = invoke(options);
  assert.notEqual(result.status, 0);
  assert.equal(result.evidence, null);
  assert.equal(result.output, '');
  assert.match(result.stderr, /CI evidence rejected/);
}

for (const event of ['workflow_dispatch']) {
  test(`accepts trusted ${event} and retains exact run evidence`, () => {
    const trusted = { ...run, event };
    const result = invoke({ runs: [trusted], current: trusted });
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.evidence, { repository: repo, gate: 'full-ci', workflow_id: workflow, workflow_path: run.path,
      run_id: run.id, run_url: `https://github.com/${repo}/actions/runs/${run.id}/attempts/2`,
      run_attempt: 2, head_sha: sha, head_branch: 'main', event, status: 'completed', conclusion: 'success', required_jobs: requiredNames });
    assert.equal(result.output, `verified_sha=${sha}\ngate=full-ci\n`);
    assert.match(result.summary, /Full CI verified/);
  });
}

test('accepts the newest completed run with failed Linux jobs and records its overall conclusion', () => {
  const older = { ...run, id: 100, run_number: 9 };
  const failed = { ...run, conclusion: 'failure' };
  const linux = { ...gate, name: 'Linux build, tests and smoke (ubuntu-26.04)', conclusion: 'failure' };
  const result = invoke({ runs: [older, failed], current: failed, jobs: [...fullJobs, linux] });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.evidence.gate, 'full-ci');
  assert.equal(result.evidence.conclusion, 'failure');
  assert.deepEqual(result.evidence.required_jobs, requiredNames);
});

for (const patch of [
  { head_sha: '0'.repeat(40) }, { workflow_id: 42 }, { path: '.github/workflows/other.yml' },
  { head_branch: 'feature' }, { event: 'push' }, { event: 'pull_request' }, { event: 'pull_request_target' },
  { repository: { full_name: 'other/repo' } }, { head_repository: { full_name: 'fork/toastty' } },
]) {
  test(`rejects untrusted identity ${JSON.stringify(patch)}`, () => {
    const invalid = { ...run, ...patch };
    rejected({ runs: [invalid], current: invalid });
    rejected({ current: invalid });
  });
}
for (const conclusion of ['failure', 'skipped', 'cancelled', 'abandoned', 'neutral', 'timed_out', null]) {
  test(`rejects required gate result ${conclusion}`, () => {
    rejected({ jobs: fullJobs.map((job) => job.name === gate.name ? { ...job, conclusion } : job) });
  });
}
for (const status of ['queued', 'in_progress', 'waiting', 'requested']) {
  test(`rejects pending ${status} even with stale success conclusion`, () => {
    rejected({ current: { ...run, status } });
    rejected({ jobs: [{ ...gate, status }] });
  });
}

test('rejects missing, duplicate or mismatched gate evidence', () => {
  rejected({ runs: [] });
  rejected({ jobs: [] });
  rejected({ jobs: [gate, gate] });
  for (const patch of [{ run_id: 9 }, { run_attempt: 1 }, { head_sha: '0'.repeat(40) }]) {
    rejected({ jobs: [{ ...gate, ...patch }] });
  }
});
test('does not use older green runs or historical attempts', () => {
  const older = { ...run, id: 100, run_number: 9 };
  rejected({ runs: [older, run], current: { ...run, status: 'queued', conclusion: null } });
  rejected({ runs: [older, run], current: { ...run, conclusion: 'failure' },
    jobs: fullJobs.filter((job) => job.name !== gate.name) });
  rejected({ final: { ...run, run_attempt: 3, status: 'queued', conclusion: null } });
  rejected({ final: { ...run, run_attempt: 3 } });
  rejected({ final: { ...run, status: 'in_progress' } });
});
test('fails closed for unavailable, malformed or incomplete API results', () => {
  for (let i = 0; i < 4; i++) { rejected({ errorAt: i }); rejected({ malformedAt: i }); }
  rejected({ total: 101 });
  rejected({ jobTotal: 101 });
  rejected({ total: 0 });
});
test('requires exact checked-out source and repository', () => {
  rejected({ source: '0'.repeat(40) });
  rejected({ source: 'main' });
  rejected({ repository: 'fork/toastty' });
});

test('ignores a newer PR run even when its source SHA and branch match', () => {
  const result = invoke({ runs: [{ ...run, id: 999, run_number: 99, event: 'pull_request' }, run] });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.evidence.run_id, run.id);
});

// A green lightweight PR gate or legacy workflow must not authorize signing.
test('requires every full-coverage job to pass in the same completed run attempt', () => {
  rejected({ jobs: [gate] });
  for (const name of requiredNames) {
    rejected({ jobs: fullJobs.filter((job) => job.name !== name) });
    rejected({ jobs: [...fullJobs, { ...gate, name }] });
    for (const patch of [
      { conclusion: 'skipped' }, { conclusion: 'failure' }, { conclusion: 'cancelled' },
      { conclusion: 'abandoned' }, { status: 'in_progress' },
      { run_id: 9 }, { run_attempt: 1 }, { head_sha: '0'.repeat(40) },
    ]) {
      rejected({ jobs: fullJobs.map((job) => job.name === name ? { ...job, ...patch } : job) });
    }
  }
});

test('ignores legacy push runs when selecting the latest full manual validation', () => {
  const result = invoke({ runs: [{ ...run, id: 999, run_number: 99, event: 'push' }, run] });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.evidence.run_id, run.id);
});

// The emergency override skips CI evidence but still binds the record to the exact source.
test('override records the reason and reads no CI evidence', () => {
  const result = invoke({ overrideReason: '  CI runner outage; Mac-only change since run 120  ', errorAt: 0 });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.apiCalls, 0);
  assert.deepEqual(result.evidence, { repository: repo, gate: 'override', head_sha: sha,
    override_reason: 'CI runner outage; Mac-only change since run 120', actor: 'release-owner',
    workflow_run_url: `https://github.com/${repo}/actions/runs/777` });
  assert.equal(result.output, `verified_sha=${sha}\ngate=override\n`);
  assert.match(result.stdout, /^::warning title=Full CI check skipped::CI runner outage/m);
  assert.match(result.summary, /Full CI check skipped[\s\S]*release-owner: CI runner outage/);
});
test('override reason stays one warning and literal summary text', () => {
  const result = invoke({ overrideReason: '- 100% Mac-only ##[error]quoted <!-- runner log -->' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.evidence.override_reason, '- 100% Mac-only ##[error]quoted <!-- runner log -->');
  const lines = result.stdout.split('\n').filter((line) => line.includes('Mac-only'));
  assert.deepEqual(lines, ['::warning title=Full CI check skipped::- 100%25 Mac-only ##[error]quoted <!-- runner log -->']);
  assert.match(result.summary, /- 100% Mac-only ##\[error\]quoted &lt;!-- runner log --&gt;/);
});
// The workflow runs the dispatched commit's gate against another checkout.
test('a gate copy outside the source verifies the given source checkout', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'toastty-gate-copy-'));
  try {
    mkdirSync(path.join(dir, 'scripts/ci'), { recursive: true });
    mkdirSync(path.join(dir, '.github'));
    writeFileSync(path.join(dir, 'scripts/ci/require-ios-ci.mjs'), readFileSync(helper));
    writeFileSync(path.join(dir, '.github/ios-release-ci-jobs.json'), JSON.stringify(requiredNames));
    const script = path.join(dir, 'scripts/ci/require-ios-ci.mjs');
    const result = invoke({ script, sourceRoot: root });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.evidence.head_sha, sha);
    rejected({ script, sourceRoot: root, source: '0'.repeat(40) });
    rejected({ script, sourceRoot: dir });
    writeFileSync(path.join(dir, '.github/ios-release-ci-jobs.json'), JSON.stringify([...requiredNames, 'New job']));
    rejected({ script, sourceRoot: root });
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('an empty override reason runs the full CI check', () => {
  const result = invoke({ overrideReason: '' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.evidence.gate, 'full-ci');
  rejected({ overrideReason: '', runs: [] });
});
test('rejects blank, multi-line or long override reasons', () => {
  for (const overrideReason of ['   ', 'line one\nline two', 'tab\there', 'x'.repeat(301)]) {
    rejected({ overrideReason });
  }
});
test('override still requires the exact checked-out source and repository', () => {
  rejected({ overrideReason: 'outage', source: '0'.repeat(40) });
  rejected({ overrideReason: 'outage', repository: 'fork/toastty' });
});
