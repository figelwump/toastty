import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const mirrors = Object.values(JSON.parse(readFileSync(new URL('../../linux/shared-sources.json', import.meta.url))).targets);
const platforms = ['macos', 'linux', 'ios'];
const checks = [...platforms, 'scripts', 'web', 'worker'];
const under = (path, root) => path === root || path.startsWith(`${root}/`);

// Match paths, not files on disk, so deletions still trigger the build that
// used to consume them. A change to the manifest itself always runs Linux.
function mirroredOnLinux(path) {
  return mirrors.some(({ source, include, exclude = [], extraSources = [] }) => {
    if (extraSources.some((extra) => under(path, extra))) return true;
    if (!path.startsWith(`${source}/`)) return false;
    const relative = path.slice(source.length + 1);
    return (include ? include.includes(relative) : relative.endsWith('.swift'))
      && !exclude.some((entry) => under(relative, entry.replace(/\/$/, '')));
  });
}

function checksFor(path) {
  const inAny = (...roots) => roots.some((root) => under(path, root));
  if (inAny('Tests/CI', 'scripts/ci/pr-plan.mjs')) return [];
  if (inAny('.github/workflows/mobile-ios.yml', '.node-version')) return checks;
  if (inAny('.tool-versions', '.github/ios-xcode-version')) return ['macos', 'ios', 'scripts'];
  if (inAny('.github/workflows/ios-testflight.yml', '.github/ios-release-ci-jobs.json', 'ios/scripts',
    'ios/Tests/ScriptTests', 'ios/Tests/ReleaseScriptTests')) return ['ios', 'scripts'];
  if (inAny('ios')) return ['ios'];
  if (inAny('workers/push', 'workers/diagnostics', '.github/workflows/push-worker.yml')) return ['worker'];
  if (inAny('linux', 'scripts/linux', 'scripts/ci/setup-linux.sh')) return ['linux'];
  if (inAny('Project.swift', 'Workspace.swift', 'Tuist', 'scripts/dev', 'scripts/ghostty',
    'scripts/ci/build-macos-ghostty.sh', 'docs/ghostty-integration.md', 'Tests/BuildConfig')) return ['macos'];
  // Source-only changes run the web tests, which enforce bundle sync. The
  // checked-in bundle, not the sources that produced it, feeds the app graphs.
  if (inAny('WebPanels')) return ['web'];
  if (inAny('Sources/App/Resources/WebPanels')) return [...platforms, 'web'];
  if (inAny('Tests/RemoteProtocol')) return ['macos', 'ios'];
  if (inAny('Tests/RemoteScripts', 'scripts/remote', 'Tests/Scripts', 'scripts/ci/require-ios-ci.mjs')) return ['scripts'];
  if (inAny('Tests/RemoteWebClient')) return ['scripts'];
  if (inAny('Sources/App/Resources/RemoteWebClient')) return ['macos', 'linux', 'scripts'];
  if (inAny('plugins', '.agents/plugins', 'scripts/agents', 'scripts/automation')) return ['macos', 'linux', 'scripts'];
  if (inAny('scripts/ci/select-ios-xcode.sh')) return ['macos', 'ios', 'scripts'];
  if (inAny('scripts/ci/ios-testflight.sh')) return ['ios', 'scripts'];
  if (inAny('scripts/release')) return ['macos', 'linux', 'scripts'];
  if (inAny('docs/keyboard-shortcuts.md', 'Shared')) return ['macos', 'linux'];
  if (inAny('docs', 'website', 'examples', '.agents/skills', '.claude', '.codex', 'README.md', 'AGENTS.md', 'LICENSE', '.gitignore')) return [];
  if (inAny('Sources', 'Tests')) {
    const result = ['macos'];
    if (inAny('Sources/RemoteProtocol', 'Sources/ConversationUI', 'Tests/ConversationUI')) result.push('ios');
    // Non-Swift resources and test fixtures may be read at runtime without a mirror entry.
    if (!path.endsWith('.swift') || mirroredOnLinux(path)) result.push('linux');
    return result;
  }
  // Unknown inputs may be a new build or test dependency. Never silently
  // classify them as documentation or let an affected check skip.
  return checks;
}

export function plan(paths) {
  const result = Object.fromEntries([...checks, ...platforms.map((platform) => `${platform}_tests`)]
    .map((check) => [check, false]));
  const workerPackages = new Set();
  for (const path of paths) {
    const affected = checksFor(path);
    for (const check of affected) result[check] = true;
    if (affected.includes('macos') && under(path, 'Tests')) result.macos_tests = true;
    if (affected.includes('linux') && (under(path, 'Tests') || under(path, 'linux/Tests'))) result.linux_tests = true;
    if (affected.includes('ios') && (under(path, 'Tests') || under(path, 'ios/Tests'))
      && !under(path, 'ios/Tests/ScriptTests') && !under(path, 'ios/Tests/ReleaseScriptTests')) result.ios_tests = true;
    if (affected.includes('worker')) {
      if (!under(path, 'workers/diagnostics')) workerPackages.add('push');
      if (!under(path, 'workers/push') && path !== '.github/workflows/push-worker.yml') workerPackages.add('diagnostics');
    }
  }
  return { ...result, worker_packages: [...workerPackages].sort() };
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const input = readFileSync(0, 'utf8');
  if (input && !input.endsWith('\0')) throw new Error('Expected NUL-terminated git diff paths');
  const result = plan(input.split('\0').slice(0, -1));
  for (const [key, value] of Object.entries(result)) console.log(`${key}=${JSON.stringify(value)}`);
}
