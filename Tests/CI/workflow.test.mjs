import assert from 'node:assert/strict';
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import picomatch from 'picomatch';
import { parse } from 'yaml';

const root = new URL('../../', import.meta.url);
const read = (path) => readFileSync(new URL(path, root), 'utf8');
const workflow = parse(read('.github/workflows/mobile-ios.yml'));
const iosJobIDs = ['ios', 'ios_fixture', 'ios_release'];
test('only PR runs cancel superseded runs', () => {
  assert.equal(workflow.concurrency['cancel-in-progress'], "${{ github.event_name == 'pull_request' }}");
  // run_id rather than sha: two runs of one commit must not replace each other while pending.
  assert.ok(workflow.concurrency.group.includes("github.event_name == 'pull_request' && github.ref || github.run_id"));
});

const jobResults = {
  ios: 'IOS_RESULT', ios_fixture: 'IOS_FIXTURE_RESULT', ios_release: 'IOS_RELEASE_RESULT',
  macos: 'MACOS_RESULT', scripts: 'SCRIPTS_RESULT', web: 'WEB_RESULT',
};

test('pull requests run only the workflow tests and the gate; test jobs run by hand', () => {
  assert.deepEqual(Object.keys(workflow.on).sort(), ['pull_request', 'workflow_dispatch']);
  assert.equal(workflow.on.pull_request, null);
  for (const path of ['.github/workflows/push-worker.yml', '.github/workflows/ios-testflight.yml']) {
    assert.deepEqual(Object.keys(parse(read(path)).on), ['workflow_dispatch'], path);
  }
  // Branch protection on main requires this exact check name.
  assert.equal(workflow.jobs.gate.name, 'CI gate');
  assert.equal(workflow.jobs.gate.if, 'always()');
  assert.equal(workflow.jobs.workflow.if, undefined);
  assert.equal(workflow.jobs.workflow['runs-on'], 'ubuntu-latest');
  assert.equal(workflow.jobs.workflow.outputs, undefined);
  for (const name of [...Object.keys(jobResults), 'linux']) {
    assert.equal(workflow.jobs[name].if, "github.event_name == 'workflow_dispatch'", name);
    assert.equal(workflow.jobs[name].needs, 'workflow', name);
  }
  for (const id of iosJobIDs) assert.equal(workflow.jobs[id].permissions.contents, 'read');
  for (const name of ['macos', 'linux']) {
    assert.deepEqual(workflow.jobs[name].permissions, { contents: 'read' });
    assert.equal(workflow.jobs[name].steps[0].with['persist-credentials'], false);
  }
  // Linux runs in a full manual run, but it neither holds nor fails the gate
  // that TestFlight's release evidence reads.
  assert.deepEqual([...workflow.jobs.gate.needs].sort(), [...Object.keys(jobResults), 'workflow'].sort());
  assert.equal(workflow.jobs.worker, undefined);
});

const gateStep = workflow.jobs.gate.steps[0];
function gate(overrides = {}) {
  const fullRun = overrides.FULL_RUN === 'true';
  const results = Object.fromEntries(Object.values(jobResults).map((key) => [key, fullRun ? 'success' : 'skipped']));
  return bash(gateStep.run, { WORKFLOW_RESULT: 'success', FULL_RUN: 'false', ...results, ...overrides });
}

function bash(command, env, options = {}) {
  return spawnSync('bash', ['-e', '-o', 'pipefail', '-c', command], {
    env: { ...process.env, ...env }, encoding: 'utf8', ...options,
  });
}

test('PR gate requires the workflow tests and rejects any test job that ran', () => {
  assert.equal(gate().status, 0);
  for (const state of ['failure', 'cancelled', 'skipped', '']) {
    assert.notEqual(gate({ WORKFLOW_RESULT: state }).status, 0);
  }
  for (const name of Object.values(jobResults)) {
    for (const state of ['success', 'failure', 'cancelled', '']) {
      assert.notEqual(gate({ [name]: state }).status, 0);
    }
  }
});

test('release evidence job names match the full manual workflow without Linux', () => {
  const names = Object.entries(workflow.jobs).filter(([id]) => !['workflow', 'linux'].includes(id)).map(([, job]) => job.name);
  assert.deepEqual(JSON.parse(read('.github/ios-release-ci-jobs.json')).sort(), names.sort());
});

test('manual full validation requires every job but Linux to pass', () => {
  assert.equal(gate({ FULL_RUN: 'true' }).status, 0);
  assert.equal(gate({ FULL_RUN: 'true', LINUX_RESULT: 'failure' }).status, 0);
  assert.notEqual(gate({ FULL_RUN: 'true', WORKFLOW_RESULT: 'failure' }).status, 0);
  assert.equal(gateStep.env.FULL_RUN, "${{ github.event_name == 'workflow_dispatch' }}");
  for (const [id, variable] of Object.entries(jobResults)) {
    assert.equal(gateStep.env[variable], `\${{ needs.${id}.result }}`);
  }
  assert.equal(gateStep.env.LINUX_RESULT, undefined);
});

test('manual native validation retains both configurations, full UI, and performance budgets', () => {
  const fixture = 'ToasttyMobileUITests/ToasttyMobileFixtureUITests';
  const testJobs = [
    ['ios', 'Debug', 'Debug', 150, [`-skip-testing:${fixture}`]],
    ['ios_fixture', 'Debug Fixture UI', 'Debug', 150, [`-only-testing:${fixture}`]],
    ['ios_release', 'Release', 'Release', 45, [
      '-only-testing:ToasttyMobileAppTests', '-only-testing:ToasttyMobileDomainTests',
    ]],
  ];
  const artifactVariants = [];
  for (const [id, variant, configuration, timeout, selectors] of testJobs) {
    const job = workflow.jobs[id];
    assert.equal(job.name, `iOS tests (${variant})`);
    assert.equal(job['timeout-minutes'], timeout);
    const step = job.steps.find((step) => step.name === 'Test native client');
    assert.equal(step.if, undefined);
    const result = spawnSync('bash', ['-e', '-c', `${step.run.trimEnd()} --dry-run`], {
      cwd: root, env: { ...process.env, ...job.env }, encoding: 'utf8',
    });
    assert.equal(result.status, 0, result.stderr);
    const args = JSON.parse(result.stdout).steps.at(-1).args;
    assert.equal(args[args.indexOf('-configuration') + 1], configuration);
    assert.equal(args[args.indexOf('-parallel-testing-enabled') + 1], 'NO');
    assert.deepEqual(args.filter((arg) => /^-(?:only|skip)-testing:/.test(arg)), selectors);
    assert.deepEqual(args.slice(-4), ['-retry-tests-on-failure', '-test-iterations', '2', 'test']);
    const upload = job.steps.find((step) => step.name === 'Upload iOS test artifacts');
    assert.match(upload.with.name, /\$\{\{ env\.IOS_TEST_ARTIFACT_VARIANT \}\}/);
    artifactVariants.push(job.env.IOS_TEST_ARTIFACT_VARIANT);
  }
  assert.deepEqual(artifactVariants, ['Debug', 'Debug-Fixture-UI', 'Release']);
});

test('script fixtures run on Linux or manual Mac without losing test files', () => {
  const job = workflow.jobs.scripts;
  assert.equal(job['runs-on'], 'ubuntu-latest');
  const command = job.steps.find((step) => step.run).run;
  for (const directory of ['ios/Tests/ScriptTests', 'ios/Tests/ReleaseScriptTests', 'Tests/RemoteScripts']) {
    assert.ok(command.includes(`${directory}/`));
  }
  assert.ok(!job.steps.some((step) => /tuist|xcodebuild/.test(step.run ?? '')));
  assert.ok(!command.includes('ios-testflight.test.mjs'));
  assert.ok(!command.includes('validate-device-build.test.mjs'));
  const macCommand = workflow.jobs.macos.steps.find((step) => step.name === 'Test Mac release and device scripts').run;
  const globs = `${command} ${macCommand}`.split(/\s+/).filter((part) => part.endsWith('.mjs'));
  for (const directory of ['ios/Tests/ScriptTests', 'ios/Tests/ReleaseScriptTests', 'Tests/RemoteScripts']) {
    for (const entry of readdirSync(new URL(`${directory}/`, root), { withFileTypes: true })) {
      if (entry.isFile() && entry.name.endsWith('.mjs')) {
        assert.ok(picomatch(globs)(`${directory}/${entry.name}`), `Uncovered fixture: ${directory}/${entry.name}`);
      }
    }
  }
});

test('every web-panel package is covered by the web test command', () => {
  const command = workflow.jobs.web.steps.find((step) => step.run).run;
  for (const entry of readdirSync(new URL('WebPanels/', root), { withFileTypes: true })) {
    const path = `WebPanels/${entry.name}`;
    if (entry.isDirectory() && existsSync(new URL(`${path}/package.json`, root))) {
      assert.ok(command.includes(path), `Add ${path} to the web-panel CI command`);
    }
  }
});

test('hosted Mac runs Ghostty-backed Debug tests, a Release build, and GUI smoke', () => {
  const job = workflow.jobs.macos;
  assert.equal(job['runs-on'], 'macos-26');
  assert.equal(job.env.TUIST_DISABLE_GHOSTTY, undefined);
  assert.equal(job.env.TUIST_TOASTTY_DISABLE_PUSH, 1);
  assert.ok(job.steps.some((step) => step.run?.includes('build-macos-ghostty.sh')));
  assert.ok(job.steps.some((step) => step.run?.includes('grep -q TOASTTY_HAS_GHOSTTY_KIT')));
  assert.match(job.steps.find((step) => step.id === 'debug-build').run, /-configuration Debug[\s\S]+build-for-testing$/m);
  const tests = job.steps.find((step) => step.name === 'Run macOS XCTest');
  assert.match(tests.run, /-parallel-testing-enabled NO[\s\S]+test-without-building 2>&1 \| tee artifacts\/ci-macos\/xctest\.log$/m);
  assert.match(tests.run, /set -o pipefail/);
  assert.ok(job.steps.some((step) => step.name === 'Report failed Mac test attempts'));
  assert.match(tests.run, /-retry-tests-on-failure -test-iterations 2/);
  assert.doesNotMatch(tests.run, /-only-testing/);
  assert.equal(tests.env, undefined);
  const release = job.steps.find((step) => step.name.includes('Release app'));
  assert.equal(release.if, "${{ !cancelled() && steps.debug-build.outcome == 'success' }}");
  assert.match(release.run, /-configuration Release[\s\S]+build$/m);
  const smoke = job.steps.find((step) => step.name === 'Smoke test the macOS GUI');
  assert.match(smoke.if, /steps\.debug-build\.outcome == 'success'/);
  assert.ok(job.steps.indexOf(job.steps.find((step) => step.id === 'debug-build')) < job.steps.indexOf(smoke));
  assert.ok(job.steps.indexOf(smoke) < job.steps.indexOf(tests));
  assert.equal(smoke.env.TOASTTY_MACOS_SMOKE_PREBUILT, 1);
  assert.match(smoke.env.GHOSTTY_RESOURCES_DIR, /ghostty-share\/ghostty$/);
  assert.match(smoke.run, /if \[\[ "\$smoke" == smoke-ui \]\]; then[\s\S]+SHELL=\/bin\/zsh TOASTTY_SMOKE_RESTORE_FRONT_APP=0/);
  for (const action of ['restore', 'save']) {
    const cache = job.steps.find((step) => step.uses?.startsWith(`actions/cache/${action}@`));
    assert.ok(cache.with.path.trim().split('\n').includes('artifacts/ci-macos/ghostty-share'));
  }
  for (const script of ['smoke-ui', 'workspace-tabs-smoke', 'workspace-scope-smoke', 'shortcut-hints-smoke']) {
    assert.ok(smoke.run.includes(script));
  }
  const smokeUpload = job.steps.find((step) => step.name === 'Upload macOS smoke artifacts');
  assert.ok(job.steps.indexOf(smoke) < job.steps.indexOf(smokeUpload));
  assert.ok(job.steps.indexOf(smokeUpload) < job.steps.indexOf(tests));
  assert.match(smokeUpload.if, /steps\.debug-build\.outcome == 'success'/);
  assert.equal(smokeUpload.with.path, 'artifacts/dev-runs/ci-*/artifacts/');
  const upload = job.steps.find((step) => step.name === 'Upload macOS build and test results');
  assert.equal(upload.if, 'always()');
  assert.equal(upload.with.path, 'artifacts/ci-macos/*.xcresult');
});

test('Linux runs the full check on Ubuntu 24.04 and 26.04 by hand', () => {
  const job = workflow.jobs.linux;
  assert.equal(job['runs-on'], '${{ matrix.runner }}');
  assert.deepEqual(job.strategy.matrix.runner, ['ubuntu-24.04', 'ubuntu-26.04']);
  assert.equal(job.strategy['fail-fast'], false);
  assert.ok(job.steps.some((step) => step.run === 'linux/ghostty/build-libghostty.sh'));
  const setup = job.steps.find((step) => step.id === 'linux-setup');
  const restore = job.steps.find((step) => step.id === 'linux-ghostty-cache');
  assert.equal(setup.run, 'bash scripts/ci/setup-linux.sh');
  assert.ok(job.steps.indexOf(setup) < job.steps.indexOf(restore));
  assert.match(restore.with.key, /^\$\{\{ steps\.linux-setup\.outputs\.image \}\}-x64-ghostty-/);
  assert.match(read('scripts/ci/setup-linux.sh'), /image=ubuntu-%s.*\$VERSION_ID.*GITHUB_OUTPUT/);
  const desktopGate = job.steps.find((step) => step.run?.includes('dbus-run-session -- scripts/linux/check.sh'));
  assert.equal(desktopGate.env.APPIMAGE_EXTRACT_AND_RUN, 1);
  assert.equal(desktopGate.env.QUICK, undefined);
  assert.match(desktopGate.run, /^dbus-run-session -- scripts\/linux\/check\.sh$/m);
  assert.equal(job.steps.find((step) => step.uses?.startsWith('actions/upload-artifact@')).if, 'always()');
});

test('a Linux Ghostty rebuild takes Zig packages from their own cache, not the package hosts', () => {
  const job = workflow.jobs.linux;
  const buildMissed = "steps.linux-ghostty-cache.outputs.cache-hit != 'true'";
  const restore = job.steps.find((step) => step.id === 'linux-zig-packages');
  const build = job.steps.find((step) => step.run === 'linux/ghostty/build-libghostty.sh');
  const save = job.steps.find((step) => step.uses?.startsWith('actions/cache/save@') && step.with.path === restore.with.path);
  assert.ok(restore.uses.startsWith('actions/cache/restore@'));
  assert.ok(job.steps.indexOf(restore) < job.steps.indexOf(build) && job.steps.indexOf(build) < job.steps.indexOf(save));
  // Every run reads the entry, so it does not expire while the build output keeps hitting;
  // only a build downloads it.
  assert.equal(restore.if, undefined);
  assert.equal(restore.with['lookup-only'], "${{ steps.linux-ghostty-cache.outputs.cache-hit == 'true' }}");
  // Only the package folder: the rest of Zig's global cache is build output.
  assert.equal(restore.with.path, `${build.env.ZIG_GLOBAL_CACHE_DIR}/p`);
  // The script holds the Ghostty pin and the Zig version; a new pin starts from the last entry.
  assert.equal(restore.with.key, "zig-packages-${{ hashFiles('linux/ghostty/build-libghostty.sh', 'linux/ghostty/patches/**') }}");
  assert.equal(restore.with['restore-keys'], 'zig-packages-');
  assert.equal(save.if, `${buildMissed} && steps.linux-zig-packages.outputs.cache-hit != 'true'`);
  assert.equal(save.with.key, '${{ steps.linux-zig-packages.outputs.cache-primary-key }}');
});

test('Ghostty installer works in a fresh checkout without Dependencies', (t) => {
  const checkout = mkdtempSync(join(tmpdir(), 'toastty-ghostty-install-'));
  t.after(() => rmSync(checkout, { recursive: true, force: true }));
  const script = join(checkout, 'scripts/ghostty/install-local-xcframework.sh');
  const framework = join(checkout, 'fixture/GhosttyKit.xcframework');
  mkdirSync(join(checkout, 'scripts/ghostty'), { recursive: true });
  mkdirSync(framework, { recursive: true });
  copyFileSync(new URL('scripts/ghostty/install-local-xcframework.sh', root), script);
  writeFileSync(join(framework, 'Info.plist'), 'framework fixture\n');

  const result = spawnSync('bash', [script], {
    env: {
      ...process.env,
      GHOSTTY_XCFRAMEWORK_SOURCE: framework,
      GHOSTTY_XCFRAMEWORK_VARIANT: 'debug',
      GHOSTTY_COMMIT: '0123456789012345678901234567890123456789',
      GHOSTTY_SOURCE_DIRTY: '0',
      GHOSTTY_BUILD_FLAGS: '-Demit-xcframework=true',
    },
    encoding: 'utf8',
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(readFileSync(join(checkout, 'Dependencies/GhosttyKit.Debug.xcframework/Info.plist'), 'utf8'), 'framework fixture\n');
  assert.match(readFileSync(join(checkout, 'Dependencies/GhosttyKit.Debug.metadata.env'), 'utf8'), /GHOSTTY_COMMIT=0123456789012345678901234567890123456789/);
});

const releaseWorkflow = parse(read('.github/workflows/ios-testflight.yml'));
test('TestFlight builds a main commit with exact-source CI or a recorded override', () => {
  const job = releaseWorkflow.jobs.testflight;
  assert.deepEqual(Object.keys(releaseWorkflow.jobs), ['testflight']);
  const inputs = releaseWorkflow.on.workflow_dispatch.inputs;
  assert.deepEqual(Object.keys(inputs), ['upload', 'source_sha', 'ci_override_reason']);
  for (const name of ['source_sha', 'ci_override_reason']) {
    assert.equal(inputs[name].required, false);
    assert.equal(inputs[name].default, '');
  }
  assert.deepEqual(job.permissions, { contents: 'read', actions: 'read' });
  assert.deepEqual(Object.keys(releaseWorkflow.on), ['workflow_dispatch']);
  assert.equal(job.if, undefined);
  const index = (predicate) => job.steps.findIndex(predicate);
  const sourceIndex = index((step) => step.id === 'source');
  const checkoutIndex = index((step) => step.uses?.startsWith('actions/checkout@'));
  const onMainIndex = index((step) => step.name === 'Require release source on main');
  const gateIndex = index((step) => step.id === 'ci');
  const archiveIndex = index((step) => step.name === 'Archive and validate TestFlight build');
  assert.ok(sourceIndex === 0 && checkoutIndex > sourceIndex && onMainIndex > checkoutIndex
    && gateIndex > onMainIndex && archiveIndex > gateIndex);
  const source = job.steps[sourceIndex];
  assert.deepEqual(source.env, { REQUESTED_SHA: '${{ inputs.source_sha }}', EVENT_SHA: '${{ github.sha }}' });
  const checkout = job.steps[checkoutIndex];
  assert.equal(checkout.with.ref, '${{ steps.source.outputs.sha }}');
  assert.equal(checkout.with['fetch-depth'], 0);
  const onMain = job.steps[onMainIndex];
  assert.equal(onMain.if, undefined);
  assert.match(onMain.run, /git merge-base --is-ancestor "\$SOURCE_SHA" refs\/remotes\/origin\/main/);
  const gate = job.steps[gateIndex];
  assert.equal(gate.if, undefined);
  assert.equal(gate['continue-on-error'], undefined);
  assert.equal(gate.env.GH_TOKEN, '${{ github.token }}');
  assert.equal(gate.env.GATE_SHA, '${{ github.sha }}');
  assert.equal(gate.env.RELEASE_SHA, '${{ steps.source.outputs.sha }}');
  assert.equal(gate.env.CI_OVERRIDE_REASON, '${{ inputs.ci_override_reason }}');
  // The gate script and its job list come from the dispatched commit, not the checked-out source.
  assert.match(gate.run, /git show "\$GATE_SHA:scripts\/ci\/require-ios-ci\.mjs" > "\$gate\/scripts\/ci\/require-ios-ci\.mjs"/);
  assert.match(gate.run, /git show "\$GATE_SHA:\.github\/ios-release-ci-jobs\.json" > "\$gate\/\.github\/ios-release-ci-jobs\.json"/);
  assert.match(gate.run, /node "\$gate\/scripts\/ci\/require-ios-ci\.mjs" --source "\$GITHUB_WORKSPACE" --sha "\$RELEASE_SHA" \\\n\s+--override-reason="\$CI_OVERRIDE_REASON" --output artifacts\/ios-release\/ci-evidence\.json/);
  // Inputs reach shell steps only through env, never through expression text in a script.
  for (const step of job.steps) assert.ok(!step.run?.includes('${{'), `${step.name} interpolates into its script`);
  const archive = job.steps[archiveIndex];
  assert.equal(archive.env.TOASTTY_IOS_VERIFIED_SHA, '${{ steps.ci.outputs.verified_sha }}');
  assert.equal(archive.env.TOASTTY_IOS_SOURCE_SHA, '${{ steps.source.outputs.sha }}');
  assert.equal(archive.env.TOASTTY_IOS_CI_GATE, '${{ steps.ci.outputs.gate }}');
  assert.equal(archive.env.TOASTTY_IOS_UPLOAD,
    "${{ github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && inputs.upload == true && '1' || '0' }}");
  assert.equal(archive.if, undefined);
  assert.ok(!job.steps.some((step) => step.run?.includes('toastty-ios.mjs test')));
  const upload = job.steps.find((step) => step.uses?.startsWith('actions/upload-artifact@'));
  assert.ok(upload.with.path.split('\n').includes('artifacts/ios-release/ci-evidence.json'));
  assert.equal(upload.with['retention-days'], 90);
});

test('iOS CI and archiving select the same pinned Xcode before generation', () => {
  for (const job of [...iosJobIDs.map((id) => workflow.jobs[id]), releaseWorkflow.jobs.testflight]) {
    assert.equal(job['runs-on'], 'macos-26');
    const pin = job.steps.findIndex((step) => step.run === 'bash scripts/ci/select-ios-xcode.sh');
    const install = job.steps.findIndex((step) => step.name === 'Install pinned Tuist');
    assert.ok(pin >= 0 && install > pin);
  }
});

test('full CI gate blocks every non-success graph result, including abandoned runners', () => {
  for (const name of Object.values(jobResults)) {
    for (const result of ['skipped', 'failure', 'cancelled', 'abandoned', '', 'pending']) {
      assert.notEqual(gate({ FULL_RUN: 'true', [name]: result }).status, 0, `${name} ${result}`);
    }
  }
});

test('Linux quick gate never builds or launches packages and preserves the full default', (t) => {
  const checkout = mkdtempSync(join(tmpdir(), 'toastty-linux-gate-'));
  t.after(() => rmSync(checkout, { recursive: true, force: true }));
  const script = 'scripts/linux/check.sh';
  mkdirSync(join(checkout, 'scripts/linux'), { recursive: true });
  copyFileSync(new URL(script, root), join(checkout, script));
  const fixturePaths = [
    'bin/jq', 'bin/node', 'bin/npm', 'bin/python3', 'bin/nc', 'bin/uuidgen', 'bin/gtk4-broadwayd',
    'scripts/automation/runtime-ownership-self-test.sh', 'scripts/automation/cleanup-artifacts-self-test.sh',
    'scripts/automation/tailscale-serve-auth-probe-self-test.sh', 'scripts/agents/toastty-plugin-self-test.sh',
    'linux/ghostty/test/run-tests.sh', 'scripts/linux/build.sh', 'scripts/automation/workspace-tabs-smoke.sh',
    'scripts/automation/smoke-ui.sh', 'scripts/linux/e2e-tasks.sh', 'scripts/linux/e2e-accessibility.sh', 'scripts/linux/e2e-install.sh',
    'scripts/linux/fetch-appimagetool.sh', 'scripts/linux/package.sh', 'scripts/linux/test-package.sh', 'scripts/linux/test.sh',
  ];
  for (const path of fixturePaths) {
    const fullPath = join(checkout, path);
    mkdirSync(join(fullPath, '..'), { recursive: true });
    writeFileSync(fullPath, '#!/bin/bash\nprintf "%s %s\\n" "${0##*/}" "$*" >> "$COMMANDS"\n');
    chmodSync(fullPath, 0o755);
  }
  for (const dir of ['linux/.deps/ghostty/lib', 'WebPanels/LocalDocumentApp', 'WebPanels/ScratchpadApp']) {
    mkdirSync(join(checkout, dir), { recursive: true });
  }
  const invoke = (...args) => {
    const commands = join(checkout, 'commands');
    writeFileSync(commands, '');
    const result = spawnSync('bash', [script, ...args], {
      cwd: checkout, env: { ...process.env, COMMANDS: commands, PATH: `${join(checkout, 'bin')}:${process.env.PATH}` }, encoding: 'utf8',
    });
    return { status: result.status, proof: readFileSync(commands, 'utf8'), error: result.stderr };
  };
  for (const args of [[], ['--quick'], ['--quick', '--swift-tests']]) {
    const { status, proof, error } = invoke(...args);
    assert.equal(status, 0, error);
    for (const command of ['build.sh --product', 'run-tests.sh --no-build', 'smoke-ui.sh', 'workspace-tabs-smoke.sh', 'e2e-tasks.sh', 'e2e-accessibility.sh']) {
      assert.ok(proof.includes(command), command);
    }
    for (const command of ['build.sh --release', 'e2e-install.sh --release', 'fetch-appimagetool.sh', 'package.sh --version', 'test-package.sh']) {
      assert.equal(proof.includes(command), args.length === 0, command);
    }
    assert.equal(/^test\.sh /m.test(proof), args.length !== 1);
  }
  assert.equal(invoke('--swift-tests').status, 64);
});
