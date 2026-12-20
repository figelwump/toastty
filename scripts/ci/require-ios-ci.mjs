#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { appendFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { fileURLToPath } from 'node:url';

const repository = 'figelwump/toastty';
const workflowID = 340799440;
const workflowPath = '.github/workflows/mobile-ios.yml';
const trustedEvents = ['workflow_dispatch'];
const requiredJobs = JSON.parse(readFileSync(new URL('../../.github/ios-release-ci-jobs.json', import.meta.url), 'utf8'));
const root = fileURLToPath(new URL('../../', import.meta.url));
const positiveInteger = (value) => Number.isSafeInteger(value) && value > 0;
function requireEvidence(condition, message) {
  if (!condition) throw new Error(message);
}
function api(endpoint) {
  try {
    return JSON.parse(execFileSync('gh', ['api', '--hostname', 'github.com', endpoint], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 30_000,
    }));
  } catch {
    // Do not print authentication or raw API output in release logs.
    throw new Error('GitHub Actions API is unavailable or returned invalid JSON.');
  }
}
function completeList(response, key) {
  requireEvidence(Array.isArray(response?.[key]) && Number.isSafeInteger(response.total_count)
    && response.total_count === response[key].length && response.total_count <= 100,
  `Incomplete ${key} evidence; refusing a truncated result.`);
  return response[key];
}
function validateRun(run, sha) {
  requireEvidence(run?.workflow_id === workflowID && run.path === workflowPath
    && run.repository?.full_name === repository && run.head_repository?.full_name === repository
    && run.head_sha === sha && run.head_branch === 'main' && trustedEvents.includes(run.event)
    && positiveInteger(run.id) && positiveInteger(run.run_number) && positiveInteger(run.run_attempt),
  'Run identity does not match trusted Toastty CI on main at the checked-out SHA.');
}
function overrideReason(value) {
  if (value === undefined || value === '') return null;
  const reason = value.trim();
  requireEvidence(reason.length > 0 && reason.length <= 300 && !/[\u0000-\u001f\u007f]/.test(value),
    'An override reason must be one line of 1 to 300 characters.');
  return reason;
}
function writeResult(output, evidence, summary) {
  mkdirSync(path.dirname(output), { recursive: true });
  writeFileSync(output, `${JSON.stringify(evidence, null, 2)}\n`);
  if (process.env.GITHUB_OUTPUT) {
    appendFileSync(process.env.GITHUB_OUTPUT, `verified_sha=${evidence.head_sha}\ngate=${evidence.gate}\n`);
  }
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${summary}\n`);
}
// Emergency path: no CI evidence is read, so the record names who skipped the check and why.
const escapeHTML = (text) => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
function recordOverride(head, reason, output) {
  const runID = process.env.GITHUB_RUN_ID;
  const evidence = {
    repository, gate: 'override', head_sha: head, override_reason: reason,
    actor: process.env.GITHUB_ACTOR || 'unknown',
    workflow_run_url: runID ? `https://github.com/${repository}/actions/runs/${runID}` : null,
  };
  writeResult(output, evidence,
    `### Full CI check skipped\n\nSource \`${head}\`. Reason, from ${evidence.actor}: ${escapeHTML(reason)}`);
  // The reason appears only as this command's data, so it cannot start another workflow command.
  console.log(`::warning title=Full CI check skipped::${reason.replaceAll('%', '%25')}`);
}
function verifyFullCI(head, output) {
  const prefix = `repos/${repository}/actions`;
  // Select the newest run even if its required evidence is still pending or failed.
  const runs = completeList(api(`${prefix}/workflows/${workflowID}/runs?branch=main&head_sha=${head}&event=workflow_dispatch&per_page=100`), 'workflow_runs')
    .filter((run) => trustedEvents.includes(run.event));
  requireEvidence(runs.length > 0, 'No trusted main CI run exists for this source.');
  for (const run of runs) validateRun(run, head);
  runs.sort((left, right) => right.run_number - left.run_number);
  const selected = runs[0];
  const endpoint = `${prefix}/runs/${selected.id}`;
  const current = api(endpoint);
  validateRun(current, head);
  requireEvidence(current.id === selected.id && current.run_number === selected.run_number,
    'Current run differs from the selected run.');
  // The overall conclusion includes Linux jobs outside the release job list.
  requireEvidence(current.status === 'completed', 'The latest full CI run must be completed.');
  const jobs = completeList(api(`${endpoint}/attempts/${current.run_attempt}/jobs?per_page=100`), 'jobs');
  // A successful lightweight PR gate or legacy run is not release evidence.
  for (const name of requiredJobs) {
    const matches = jobs.filter((job) => job.name === name);
    requireEvidence(matches.length === 1 && matches[0].run_id === current.id
      && matches[0].run_attempt === current.run_attempt && matches[0].head_sha === head,
    `Missing or mismatched ${name} for the current full run attempt.`);
    requireEvidence(matches[0].status === 'completed' && matches[0].conclusion === 'success',
      `${name} must be completed/success.`);
  }
  const latest = api(endpoint);
  validateRun(latest, head);
  requireEvidence(latest.id === current.id && latest.run_attempt === current.run_attempt && latest.status === 'completed',
    'CI was rerun while checking evidence; retry after it finishes.');
  const evidence = {
    repository, gate: 'full-ci', workflow_id: workflowID, workflow_path: workflowPath,
    run_id: current.id,
    run_url: `https://github.com/${repository}/actions/runs/${current.id}/attempts/${current.run_attempt}`,
    run_attempt: current.run_attempt, head_sha: head, head_branch: current.head_branch,
    event: current.event, status: current.status, conclusion: current.conclusion,
    required_jobs: requiredJobs,
  };
  writeResult(output, evidence, `### Full CI verified\n\nSource \`${head}\`, run ${evidence.run_url}`);
  console.log(`Trusted CI verified: ${evidence.run_url} at ${head}`);
}

try {
  const { values } = parseArgs({ options: {
    sha: { type: 'string' }, output: { type: 'string' }, 'override-reason': { type: 'string' },
    source: { type: 'string' },
  } });
  requireEvidence(/^[a-f0-9]{40}$/.test(values.sha ?? '') && values.output, 'Provide --sha COMMIT and --output PATH.');
  requireEvidence(process.env.GITHUB_REPOSITORY === repository, 'Unexpected release repository.');
  const reason = overrideReason(values['override-reason']);
  // The workflow runs this gate from the dispatched commit and passes the checkout it builds.
  const head = execFileSync('git', ['-C', values.source ?? root, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
  requireEvidence(head === values.sha, 'Checked-out source differs from the release SHA.');
  if (reason) recordOverride(head, reason, values.output);
  else verifyFullCI(head, values.output);
} catch (error) {
  console.error(`CI evidence rejected: ${error.message}\nRun full Toastty CI manually on this exact main commit, wait for it to complete with all required jobs passing, then retry TestFlight. No tests were dispatched.`);
  process.exitCode = 1;
}
